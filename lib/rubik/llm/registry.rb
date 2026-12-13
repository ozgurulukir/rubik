# frozen_string_literal: true

require_relative "../config"
require_relative "../log"
require_relative "openai_compatible"
require_relative "../security/secret_store"
require_relative "../storage/layout"
require_relative "ollama"
require_relative "openai"
require_relative "anthropic"
require_relative "../prompt/context_compactor"

module Rubik
  module LLM
    class Registry
      DEFAULT_CONTEXT_LIMITS = {
        "anthropic" => 200_000,
        "openai" => 128_000,
        "deepseek" => 64_000,
        "openrouter" => 128_000,
        "cline" => 64_000,
        "groq" => 128_000,
        "gemini" => 1_000_000,
        "ollama" => 32_768,
        "default" => 32_768
      }.freeze

      # A type-less provider spec for a builtin name must not replace that
      # builtin with a generic localhost:8000 OpenAI-compatible provider
      # (issue #675). Only the names with a canonical endpoint are listed.
      DEFAULT_ENDPOINT_BY_PROVIDER_NAME = {
        "openai" => "https://api.openai.com/v1/chat/completions",
        "ollama" => "http://localhost:11434"
      }.freeze

      DEFAULT_MAX_OUTPUT_TOKENS = {
        "anthropic" => 16_384,
        "openai" => 16_384,
        "deepseek" => 16_384,
        "gemini" => 16_384,
        "ollama" => 8_192,
        "default" => 8_192
      }.freeze

      attr_reader :providers, :models_catalog, :config

      def initialize(config = nil)
        @config = config
        global_headers = extract_global_headers(config)
        @providers = {
          "ollama" => OllamaProvider.new(model: "qwen2.5-coder:7b", headers: global_headers),
          "openai" => OpenAIProvider.new(model: "gpt-4o", headers: global_headers),
          "anthropic" => AnthropicProvider.new(model: "claude-sonnet-5-5", headers: global_headers)
        }
        @models_catalog = {}
        load_from_config(config) if config
      end

      def extract_global_headers(cfg)
        return {} unless cfg

        if cfg.respond_to?(:fetch)
          begin
            h = cfg.fetch("llm.headers", nil)
            return h if h.is_a?(Hash)
          rescue KeyError, TypeError, NoMethodError
            nil
          end
        end
        if cfg.respond_to?(:[])
          llm_conf = cfg["llm"]
          return llm_conf["headers"] if llm_conf.is_a?(Hash) && llm_conf["headers"].is_a?(Hash)
        end
        {}
      end

      def load_from_config(config)
        @config = config
        return unless config

        global_headers = extract_global_headers(config)
        if @providers["ollama"].instance_of?(OllamaProvider)
          @providers["ollama"] = OllamaProvider.new(
            model: @providers["ollama"]&.model || "qwen2.5-coder:7b",
            num_ctx: @providers["ollama"]&.num_ctx,
            headers: global_headers
          )
        end
        if @providers["openai"].instance_of?(OpenAIProvider)
          @providers["openai"] = OpenAIProvider.new(
            model: @providers["openai"]&.model || "gpt-4o",
            headers: global_headers
          )
        end
        if @providers["anthropic"].instance_of?(AnthropicProvider)
          # Forward every credential/identity field the recreation would
          # otherwise drop: refresh_llm_registry! reloads on any
          # providers.* change, and a dynamically registered anthropic
          # provider (no config spec to rebuild it from) must keep its
          # name, key source, and formatter across the reload.
          @providers["anthropic"] = AnthropicProvider.new(
            name: @providers["anthropic"]&.name,
            model: @providers["anthropic"]&.model || "claude-sonnet-5-5",
            endpoint: @providers["anthropic"]&.endpoint,
            formatter: @providers["anthropic"]&.formatter,
            api_key: @providers["anthropic"]&.api_key,
            api_key_env: @providers["anthropic"]&.api_key_env,
            headers: global_headers
          )
        end

        custom_providers = Rubik::Storage::Layout.config_get(config, "providers", {})
        return unless custom_providers.is_a?(Hash)

        custom_providers.each do |p_name, p_spec|
          next unless p_spec.is_a?(Hash)

          register_provider_spec(p_name.to_s.downcase, p_spec)
        end
      end

      def register_provider_spec(p_name, p_spec)
        endpoint = p_spec["endpoint"] || p_spec["host"] || p_spec["url"]
        global_headers = extract_global_headers(@config)
        spec_headers = p_spec["headers"] || {}
        headers = global_headers.merge(spec_headers)
        models = p_spec["models"] || []
        default_model = p_spec["default_model"] || (models.is_a?(Array) && models.first.is_a?(Hash) ? models.first["name"] : models.first)

        @providers[p_name] = build_provider_instance(p_name, p_spec, headers, default_model, endpoint)
        register_models_catalog(p_name, models, endpoint)
      end

      def register(provider_name, provider_instance)
        @providers[provider_name.to_s.downcase] = provider_instance
      end

      def get(provider_name)
        @providers[provider_name.to_s.downcase]
      end

      # Plan 61 D-5: role specs may carry per-role limits (context_limit /
      # max_output_tokens / num_ctx); provider-level spec values are the
      # fallback so custom providers no longer silently run with the 32k
      # constructor default.
      def spec_limit(p_spec, kind)
        key = kind == :context ? "context_limit" : "max_output_tokens"
        alt_key = kind == :context ? "context_window" : nil
        value = p_spec[key] || (alt_key && p_spec[alt_key])
        value&.to_i
      end

      def configured_default_max_output_tokens
        return nil unless @config

        # Config.get_int resolves every config shape (Config instance, flat or
        # nested Hash) and falls back cleanly on nil/false through one dotted-key read.
        val = Rubik::Config.get_int(@config, "llm.default_max_output_tokens", 0)
        val if val.positive?
      end

      def get_for(spec)
        return nil unless spec.is_a?(Hash)

        provider_name = spec["provider"].to_s.downcase
        model_name = spec["name"]
        endpoint = spec["endpoint"] || spec["host"] || spec["url"]

        global_headers = extract_global_headers(@config)

        # Check for registered custom provider
        custom = get(provider_name)
        if custom && custom.class != OllamaProvider && custom.class != OpenAIProvider && custom.class != AnthropicProvider
          return custom unless custom.instance_of?(OpenAICompatibleProvider)

          merged_headers = global_headers.merge(custom.headers || {})
          registered_endpoint = custom.endpoint
          registered_endpoint = nil if registered_endpoint.nil? || registered_endpoint.to_s.empty?
          return OpenAICompatibleProvider.new(
            name: custom.name,
            # The role spec's endpoint is often a stale copy of the provider's
            # old base URL (the connect wizard writes it into models.<role>).
            # Prefer the registered endpoint so the provider's key is never
            # carried to a different host (issue #675).
            endpoint: registered_endpoint || endpoint,
            api_key: custom.api_key,
            api_key_env: custom.api_key_env,
            headers: merged_headers,
            model: model_name || custom.model,
            default_context_limit: custom.default_context_limit,
            default_max_output_tokens: custom.default_max_output_tokens,
            tool_native: custom.formatter.respond_to?(:tool_native) ? custom.formatter.tool_native : true
          )
        end

        case provider_name
        when "ollama"
          ollama_headers = (custom.respond_to?(:headers) ? custom.headers : nil) || global_headers
          # The model spec always carries an endpoint (config defaults it to
          # localhost), so prefer the registered provider's endpoint first —
          # otherwise a configured providers.ollama.endpoint is silently
          # overwritten by that default on every routed request (issue #556).
          ollama_endpoint = (custom.is_a?(OllamaProvider) ? custom.endpoint : nil) || endpoint || "http://localhost:11434"
          OllamaProvider.new(
            endpoint: ollama_endpoint,
            model: model_name || "llama3",
            num_ctx: spec["num_ctx"] || (custom.is_a?(OllamaProvider) ? custom.num_ctx : nil),
            headers: ollama_headers
          )
        when "openai"
          openai_headers = (custom.respond_to?(:headers) ? custom.headers : nil) || global_headers
          # Rebuilding a routed provider must not drop the registered
          # credentials or its configured endpoint (issue #556). Only forward
          # keys the registered instance actually has, so an absent provider
          # still gets the constructor defaults.
          openai_kwargs = {
            model: model_name || "gpt-4o",
            endpoint: (custom.respond_to?(:endpoint) ? custom.endpoint : nil) || endpoint || "https://api.openai.com/v1/chat/completions",
            headers: openai_headers
          }
          openai_kwargs[:api_key] = custom.api_key if custom.respond_to?(:api_key)
          openai_kwargs[:api_key_env] = custom.api_key_env if custom.respond_to?(:api_key_env)
          OpenAIProvider.new(**openai_kwargs)
        when "anthropic"
          anthropic_headers = (custom.respond_to?(:headers) ? custom.headers : nil) || global_headers
          # Same precedence as the openai branch (#556/#675): the registered
          # provider's endpoint wins over a possibly stale role-spec copy so
          # the provider's key is never carried to a different host.
          AnthropicProvider.new(
            model: model_name || "claude-sonnet-5-5",
            endpoint: (custom.respond_to?(:endpoint) ? custom.endpoint : nil) || endpoint,
            headers: anthropic_headers,
            api_key: custom.respond_to?(:api_key) ? custom.api_key : nil,
            api_key_env: custom.respond_to?(:api_key_env) ? custom.api_key_env : nil
          )
        else
          custom
        end
      end

      def context_limit_for(provider_name, model_name)
        p_str = provider_name.to_s.downcase
        m_str = model_name.to_s

        catalog_entry = @models_catalog["#{p_str}/#{m_str}"]
        return catalog_entry[:context_limit] if catalog_entry && catalog_entry[:context_limit]&.positive?

        provider = get(p_str)
        return provider.default_context_limit if provider.is_a?(OpenAICompatibleProvider) && provider.default_context_limit&.positive?

        DEFAULT_CONTEXT_LIMITS[p_str] || DEFAULT_CONTEXT_LIMITS["default"]
      end

      def max_output_tokens_for(provider_name, model_name = nil)
        p_str = provider_name.to_s.downcase
        m_str = model_name.to_s

        catalog_entry = @models_catalog["#{p_str}/#{m_str}"]
        return catalog_entry[:max_output_tokens] if catalog_entry && catalog_entry[:max_output_tokens]&.positive?

        provider = get(p_str)
        return provider.default_max_output_tokens if provider.is_a?(OpenAICompatibleProvider) && provider.default_max_output_tokens&.positive?

        cfg_val = configured_default_max_output_tokens
        default_for_p = DEFAULT_MAX_OUTPUT_TOKENS[p_str] || DEFAULT_MAX_OUTPUT_TOKENS["default"]
        if cfg_val
          return [cfg_val, default_for_p].max if ["anthropic", "openai", "deepseek", "gemini"].include?(p_str)

          return cfg_val
        end

        default_for_p
      end

      def effective_input_limit_for(provider_name, model_name = nil, safety_margin: 1024)
        c_limit = context_limit_for(provider_name, model_name)
        max_out = max_output_tokens_for(provider_name, model_name)
        Rubik::Prompt::ContextCompactor.effective_input_ceiling(
          context_limit: c_limit,
          max_output_tokens: max_out,
          safety_margin: safety_margin
        )
      end

      def list
        @providers.keys
      end

      def catalog
        result = {}
        @providers.each do |p_name, instance|
          models_for_p = @models_catalog.values.select { |m| m[:provider] == p_name }
          result[p_name] = {
            type: instance.class.name.split("::").last,
            endpoint: if instance.respond_to?(:endpoint)
                        instance.endpoint
                      else
                        (instance.respond_to?(:host) ? instance.host : "cloud")
                      end,
            models: models_for_p.map { |m| { name: m[:name], context_limit: m[:context_limit], max_output_tokens: m[:max_output_tokens] } }
          }
        end
        result
      end

      private

      def build_provider_instance(p_name, p_spec, headers, default_model, endpoint)
        type = p_spec["type"].to_s.downcase
        api_key_env = p_spec["api_key_env"]
        # Config holds at most a "rubik-secret:" pointer at this point
        # (SecretPolicy routed the plaintext into SecretStore on write);
        # resolve it lazily per build so keyring updates apply on refresh.
        api_key = Rubik::Security::SecretStore.resolve(p_spec["api_key"])
        if api_key.nil? && Rubik::Security::SecretStore.reference?(p_spec["api_key"].to_s)
          Rubik::Log.warn(:llm, "stored secret '#{p_spec['api_key'].delete_prefix(Rubik::Security::SecretStore::REFERENCE_PREFIX)}' " \
                                "could not be retrieved via #{Rubik::Security::SecretStore.backend_name}")
        end

        case type
        when "openai_compatible", "openai"
          OpenAICompatibleProvider.new(
            name: p_name,
            endpoint: endpoint || "https://api.openai.com/v1/chat/completions",
            api_key: api_key,
            api_key_env: api_key_env,
            headers: headers,
            model: default_model || "gpt-4o",
            default_context_limit: spec_limit(p_spec, :context),
            default_max_output_tokens: spec_limit(p_spec, :output),
            tool_native: p_spec.fetch("tool_native", true)
          )
        when "ollama"
          OllamaProvider.new(
            name: p_name,
            endpoint: endpoint || "http://localhost:11434",
            model: default_model || "qwen2.5-coder:7b",
            num_ctx: p_spec["num_ctx"],
            headers: headers
          )
        when "anthropic"
          AnthropicProvider.new(
            name: p_name,
            model: default_model || "claude-sonnet-5-5",
            endpoint: endpoint,
            # Honor the same api_key / api_key_env that
            # openai-compatible specs already forward;
            # otherwise Anthropic auth fails silently.
            api_key: api_key,
            api_key_env: api_key_env,
            headers: headers
          )
        else
          # Default fallback to openai_compatible. A type-less spec for a
          # builtin name keeps that builtin's endpoint; unknown names keep the
          # conventional local OpenAI-compatible default (issue #675).
          fallback_endpoint = endpoint || DEFAULT_ENDPOINT_BY_PROVIDER_NAME[p_name] || "http://localhost:8000/v1/chat/completions"
          OpenAICompatibleProvider.new(
            name: p_name,
            endpoint: fallback_endpoint,
            api_key: api_key,
            api_key_env: api_key_env,
            headers: headers,
            model: default_model || "default",
            default_context_limit: spec_limit(p_spec, :context),
            default_max_output_tokens: spec_limit(p_spec, :output),
            tool_native: p_spec.fetch("tool_native", true)
          )
        end
      end

      def register_models_catalog(p_name, models, endpoint)
        return unless models.is_a?(Array)

        models.each do |m_entry|
          if m_entry.is_a?(Hash)
            m_name = m_entry["name"]
            # Keep missing limits nil so context_limit_for can fall through
            # to the provider-level limit instead of pinning the generic
            # 32,768 default (issue #745).
            c_limit = m_entry["context_limit"] || m_entry["context_window"]
            @models_catalog["#{p_name}/#{m_name}"] = {
              provider: p_name,
              name: m_name,
              context_limit: c_limit&.to_i,
              max_output_tokens: m_entry["max_output_tokens"]&.to_i,
              endpoint: endpoint
            }
          elsif m_entry.is_a?(String)
            @models_catalog["#{p_name}/#{m_entry}"] = {
              provider: p_name,
              name: m_entry,
              context_limit: nil,
              max_output_tokens: nil,
              endpoint: endpoint
            }
          end
        end
      end
    end
  end
end
