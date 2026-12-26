# frozen_string_literal: true

require_relative "../config"
require_relative "../log"
require_relative "openai_compatible"
require_relative "../secret_store"
require_relative "../config_reader"
require_relative "ollama"
require_relative "openai"
require_relative "anthropic"
require_relative "openai_responses"
require_relative "circuit_breaker"
require_relative "failover_provider"
require_relative "profiles"
require_relative "provider_key"
require_relative "registry/catalog_capabilities"
require_relative "registry/failover_resolver"

module Rubik
  module LLM
    class Registry
      # A type-less provider spec for a builtin name must not replace that
      # builtin with a generic localhost:8000 OpenAI-compatible provider
      # (issue #675). Only the names with a canonical endpoint are listed.
      # Issue #886: the per-vendor context/output limit tables that used
      # to live here moved into the Profiles data (llm/profiles.rb);
      # context_limit_for / max_output_tokens_for resolve through
      # capabilities_for now.
      DEFAULT_ENDPOINT_BY_PROVIDER_NAME = {
        "openai" => "https://api.openai.com/v1/chat/completions",
        "ollama" => "http://localhost:11434"
      }.freeze

      # Builtin provider keys (issue #919): reloads never evict these. A
      # builtin a previous config declared but the new one no longer does
      # reverts to its canonical default instance instead of keeping the
      # custom endpoint/credentials the removed spec built it with.
      BUILTIN_PROVIDER_KEYS = ["ollama", "openai", "anthropic"].freeze

      attr_reader :providers, :models_catalog, :provider_specs, :config

      # Issue #890: one breaker per registry, built lazily from the
      # current config so load_from_config-first flows pick up llm.breaker.*.
      def circuit_breaker
        @circuit_breaker ||= build_circuit_breaker(@config)
      end

      def initialize(config = nil)
        @config = config
        @catalog_capabilities = CatalogCapabilities.new(self)
        @failover_resolver = FailoverResolver.new(self)
        global_headers = extract_global_headers(config)
        @providers = {
          "ollama" => OllamaProvider.new(model: Profiles::DEFAULT_MODELS["ollama"], headers: global_headers),
          "openai" => OpenAIProvider.new(model: Profiles::DEFAULT_MODELS["openai"], headers: global_headers),
          "anthropic" => AnthropicProvider.new(model: Profiles::DEFAULT_MODELS["anthropic"], headers: global_headers)
        }
        @models_catalog = {}
        @provider_specs = {}
        # Issue #919: keys registered through #register (plugins/tests)
        # are dynamically owned and survive config reloads; config
        # declaration takes ownership back (see register_provider_spec).
        @dynamic_provider_keys = Set.new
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
        # Issue #890 review: a reload must not keep serving the breaker
        # memoized from the previous config (stale threshold/cooldown
        # and failure counts keyed to the old setup).
        @circuit_breaker = nil
        # Issue #919: snapshot the previously declared spec keys before
        # clearing, so providers the new config no longer declares can
        # be evicted below instead of staying routable on stale
        # instances. The clear runs even for a nil reload — returning
        # early used to leave the previous catalog/specs serving.
        previous_spec_keys = @provider_specs.keys
        # Issue #912: a reload must not keep serving catalog entries or
        # stored specs for providers/models the new config no longer
        # declares; catalog_map_for prefers the catalog map over the
        # instance map, so a stale entry would win over a live instance.
        @models_catalog = {}
        @provider_specs = {}
        unless config
          evict_removed_providers(previous_spec_keys, [])
          return
        end

        global_headers = extract_global_headers(config)
        # Issue #895: the ollama/openai recreations must forward identity,
        # endpoint, and credentials exactly like the anthropic branch
        # below — a dynamically registered builtin (no providers.<name>
        # spec to rebuild it from) must not silently lose them on the
        # first unrelated providers.* reload. Resolved capabilities and
        # their inputs ride along so the profile survives too (#886).
        if @providers["ollama"].instance_of?(OllamaProvider)
          old = @providers["ollama"]
          @providers["ollama"] = OllamaProvider.new(
            name: old.name,
            endpoint: old.endpoint,
            model: Profiles.normalize_model_name(old.model) || Profiles::DEFAULT_MODELS["ollama"],
            num_ctx: old.num_ctx,
            headers: global_headers,
            dialect: old.dialect,
            capabilities: old.capabilities,
            capability_overrides: old.capability_overrides,
            catalog_capability_overrides: preserved_catalog_map("ollama", old)
          )
        end
        if @providers["openai"].instance_of?(OpenAIProvider)
          old = @providers["openai"]
          @providers["openai"] = OpenAIProvider.new(
            name: old.name.to_s.empty? ? "openai" : old.name,
            model: Profiles.normalize_model_name(old.model) || Profiles::DEFAULT_MODELS["openai"],
            endpoint: old.endpoint.to_s.empty? ? DEFAULT_ENDPOINT_BY_PROVIDER_NAME["openai"] : old.endpoint,
            api_key: old.api_key,
            api_key_env: old.api_key_env,
            headers: global_headers,
            dialect: old.dialect,
            capabilities: old.capabilities,
            capability_overrides: old.capability_overrides,
            catalog_capability_overrides: preserved_catalog_map("openai", old)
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
            model: Profiles.normalize_model_name(@providers["anthropic"]&.model) || Profiles::DEFAULT_MODELS["anthropic"],
            endpoint: @providers["anthropic"]&.endpoint,
            formatter: @providers["anthropic"]&.formatter,
            api_key: @providers["anthropic"]&.api_key,
            api_key_env: @providers["anthropic"]&.api_key_env,
            headers: global_headers,
            dialect: @providers["anthropic"]&.dialect,
            capabilities: @providers["anthropic"]&.capabilities,
            capability_overrides: @providers["anthropic"]&.capability_overrides,
            catalog_capability_overrides: preserved_catalog_map("anthropic", @providers["anthropic"])
          )
        end

        custom_providers = Rubik::Config.get(config, "providers", {})
        unless custom_providers.is_a?(Hash)
          evict_removed_providers(previous_spec_keys, [])
          return
        end

        custom_providers.each do |p_name, p_spec|
          next unless p_spec.is_a?(Hash)

          register_provider_spec(normalize_provider_name(p_name), p_spec)
        end
        evict_removed_providers(previous_spec_keys, @provider_specs.keys)
      end

      def register_provider_spec(p_name, p_spec)
        p_name = normalize_provider_name(p_name)
        endpoint = p_spec["endpoint"] || p_spec["host"] || p_spec["url"]
        global_headers = extract_global_headers(@config)
        spec_headers = p_spec["headers"] || {}
        headers = global_headers.merge(spec_headers)
        models = p_spec["models"] || []
        # Issue #951: normalize once at the registration boundary so the
        # built provider never carries a padded model name. A blank
        # default_model counts as missing and falls through to the first
        # catalog entry, then to the branch default in
        # build_provider_instance.
        first_model_name = nil
        if models.is_a?(Array)
          first_entry = models.find do |entry|
            candidate = entry.is_a?(Hash) ? entry["name"] : entry
            Profiles.normalize_model_name(candidate)
          end
          first_model_name = first_entry.is_a?(Hash) ? first_entry["name"] : first_entry if first_entry
        end
        default_model = Profiles.normalize_model_name(p_spec["default_model"]) || Profiles.normalize_model_name(first_model_name)

        # Issue #886: remember the dialect + capability inputs and the
        # per-model catalog BEFORE building, so capabilities_for can
        # resolve the provider's own set (precedence levels 1-2) during
        # construction.
        @provider_specs[p_name] = {
          dialect: p_spec["dialect"],
          endpoint: endpoint,
          capability_overrides: provider_capability_overrides(p_spec)
        }
        register_models_catalog(p_name, models, endpoint)
        @providers[p_name] = build_provider_instance(p_name, p_spec, headers, default_model, endpoint)
        # Issue #919: config declaration takes ownership of the key; a
        # later reload without the declaration evicts/restores it even
        # if it was dynamically registered before being declared.
        @dynamic_provider_keys.delete(normalize_provider_name(p_name))
      end

      def register(provider_name, provider_instance)
        key = normalize_provider_name(provider_name)
        @providers[key] = provider_instance
        @dynamic_provider_keys << key
      end

      # Issue #919: a builtin recreation forwards the previous instance's
      # per-model catalog overrides only when that instance is dynamically
      # owned. A config-declared builtin is either re-declared (the
      # registration loop rebuilds it with the fresh catalog map) or was
      # removed (the stale map must not survive on the restored default).
      def preserved_catalog_map(p_str, instance)
        return nil unless instance && @dynamic_provider_keys.include?(p_str)

        instance.catalog_capability_overrides if instance.respond_to?(:catalog_capability_overrides)
      end

      # Issue #919: providers a previous config declared that the new one
      # no longer does must stop routing. Config-declared instances are
      # evicted from the registry; dynamically registered ones survive
      # (tested contract); builtins revert to their canonical default
      # instance so list/get_for invariants for builtin keys hold.
      def evict_removed_providers(previous_spec_keys, current_spec_keys)
        removed = previous_spec_keys - current_spec_keys - @dynamic_provider_keys.to_a
        removed.each do |key|
          if BUILTIN_PROVIDER_KEYS.include?(key)
            @providers[key] = default_builtin_instance(key)
            Rubik::Log.warn(:llm, "registry: provider '#{key}' removed from config; restored the default builtin instance")
          elsif @providers.delete(key)
            Rubik::Log.warn(:llm, "registry: provider '#{key}' removed from config; evicted its registered instance")
          end
        end
      end

      def default_builtin_instance(key)
        global_headers = extract_global_headers(@config)
        case key
        when "ollama" then OllamaProvider.new(model: Profiles::DEFAULT_MODELS["ollama"], headers: global_headers)
        when "openai" then OpenAIProvider.new(model: Profiles::DEFAULT_MODELS["openai"], headers: global_headers)
        else AnthropicProvider.new(model: Profiles::DEFAULT_MODELS["anthropic"], headers: global_headers)
        end
      end

      def get(provider_name)
        @providers[normalize_provider_name(provider_name)]
      end

      # Issue #957: one canonical provider-key spelling — Unicode-trimmed
      # (NBSP included, unlike ASCII String#strip) and downcased, blank
      # counts as "". Direct Registry API calls and llm.fallback entries
      # bypass the Config-layer strip, so every lookup boundary routes
      # through here instead of a bare downcase. Issue #966: the spelling
      # itself lives in ProviderKey.normalize (the SSOT every other name
      # derivation shares); this delegating seam keeps the Registry API.
      def normalize_provider_name(value)
        ProviderKey.normalize(value)
      end

      def spec_limit(p_spec, kind)
        @catalog_capabilities.spec_limit(p_spec, kind)
      end

      def provider_capability_overrides(p_spec)
        @catalog_capabilities.provider_capability_overrides(p_spec)
      end

      def capabilities_for(provider_name, model_name = nil)
        @catalog_capabilities.capabilities_for(provider_name, model_name)
      end

      def configured_default_max_output_tokens
        @catalog_capabilities.configured_default_max_output_tokens
      end

      def get_for(spec)
        @failover_resolver.resolve(spec)
      end

      # Parsed llm.fallback entries: [[provider_key, model_or_nil, breaker_key], ...]
      # Malformed entries are logged and dropped instead of vanishing.
      def fallback_entries
        @failover_resolver.fallback_entries
      end

      def build_circuit_breaker(config)
        @failover_resolver.build_circuit_breaker(config)
      end

      def get_for_unwrapped(spec)
        return nil unless spec.is_a?(Hash)

        provider_name = normalize_provider_name(spec["provider"])
        # Issue #951: whitespace-only names normalize to nil so the
        # existing routed fallbacks (custom.model / branch defaults)
        # apply instead of constructing a provider with a blank model.
        model_name = Profiles.normalize_model_name(spec["name"])
        endpoint = spec["endpoint"] || spec["host"] || spec["url"]

        global_headers = extract_global_headers(@config)

        # Issue #887: dialect-selected Responses providers rebuild as
        # Responses (never as Chat Completions), routed model included.
        custom = get(provider_name)
        if Profiles.normalize_identifier(stored_dialect_for(provider_name)) == "openai_responses" || custom.is_a?(OpenAIResponsesProvider)
          routed_model = model_name || Profiles.normalize_model_name(custom.respond_to?(:model) ? custom.model : nil) || Profiles::DEFAULT_MODELS["openai"]
          return OpenAIResponsesProvider.new(
            name: custom.respond_to?(:name) && custom.name && !custom.name.to_s.empty? ? custom.name : provider_name,
            endpoint: (custom.respond_to?(:endpoint) ? custom.endpoint : nil) || endpoint,
            api_key: custom.respond_to?(:api_key) ? custom.api_key : nil,
            api_key_env: custom.respond_to?(:api_key_env) ? custom.api_key_env : nil,
            headers: global_headers.merge(custom.respond_to?(:headers) ? (custom.headers || {}) : {}),
            model: routed_model,
            dialect: "openai_responses",
            capabilities: capabilities_for(provider_name, routed_model),
            capability_overrides: stored_capability_overrides_for(provider_name),
            catalog_capability_overrides: catalog_map_for(provider_name, custom)
          )
        end

        # Check for registered custom provider
        if custom && custom.class != OllamaProvider && custom.class != OpenAIProvider && custom.class != AnthropicProvider
          return custom unless custom.instance_of?(OpenAICompatibleProvider)

          merged_headers = global_headers.merge(custom.headers || {})
          registered_endpoint = custom.endpoint
          registered_endpoint = nil if registered_endpoint.nil? || registered_endpoint.to_s.empty?
          routed_model = model_name || Profiles.normalize_model_name(custom.model)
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
            model: routed_model,
            default_context_limit: custom.default_context_limit,
            default_max_output_tokens: custom.default_max_output_tokens,
            dialect: stored_dialect_for(provider_name),
            capabilities: capabilities_for(provider_name, routed_model),
            capability_overrides: stored_capability_overrides_for(provider_name),
            catalog_capability_overrides: catalog_map_for(provider_name, custom)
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
          routed_model = model_name || "llama3"
          OllamaProvider.new(
            endpoint: ollama_endpoint,
            model: routed_model,
            num_ctx: spec["num_ctx"] || (custom.is_a?(OllamaProvider) ? custom.num_ctx : nil),
            headers: ollama_headers,
            dialect: stored_dialect_for(provider_name),
            capabilities: capabilities_for(provider_name, routed_model),
            capability_overrides: stored_capability_overrides_for(provider_name),
            catalog_capability_overrides: catalog_map_for(provider_name, custom)
          )
        when "openai"
          openai_headers = (custom.respond_to?(:headers) ? custom.headers : nil) || global_headers
          # Rebuilding a routed provider must not drop the registered
          # credentials or its configured endpoint (issue #556). Only forward
          # keys the registered instance actually has, so an absent provider
          # still gets the constructor defaults.
          routed_model = model_name || Profiles::DEFAULT_MODELS["openai"]
          openai_kwargs = {
            model: routed_model,
            endpoint: (custom.respond_to?(:endpoint) ? custom.endpoint : nil) || endpoint || "https://api.openai.com/v1/chat/completions",
            headers: openai_headers
          }
          openai_kwargs[:api_key] = custom.api_key if custom.respond_to?(:api_key)
          openai_kwargs[:api_key_env] = custom.api_key_env if custom.respond_to?(:api_key_env)
          openai_kwargs[:dialect] = stored_dialect_for(provider_name)
          openai_kwargs[:capabilities] = capabilities_for(provider_name, routed_model)
          openai_kwargs[:capability_overrides] = stored_capability_overrides_for(provider_name)
          openai_kwargs[:catalog_capability_overrides] = catalog_map_for(provider_name, custom)
          OpenAIProvider.new(**openai_kwargs)
        when "anthropic"
          anthropic_headers = (custom.respond_to?(:headers) ? custom.headers : nil) || global_headers
          # Same precedence as the openai branch (#556/#675): the registered
          # provider's endpoint wins over a possibly stale role-spec copy so
          # the provider's key is never carried to a different host.
          routed_model = model_name || Profiles::DEFAULT_MODELS["anthropic"]
          AnthropicProvider.new(
            model: routed_model,
            endpoint: (custom.respond_to?(:endpoint) ? custom.endpoint : nil) || endpoint,
            headers: anthropic_headers,
            api_key: custom.respond_to?(:api_key) ? custom.api_key : nil,
            api_key_env: custom.respond_to?(:api_key_env) ? custom.api_key_env : nil,
            dialect: stored_dialect_for(provider_name),
            capabilities: capabilities_for(provider_name, routed_model),
            capability_overrides: stored_capability_overrides_for(provider_name),
            catalog_capability_overrides: catalog_map_for(provider_name, custom)
          )
        else
          custom
        end
      end

      def context_limit_for(provider_name, model_name)
        @catalog_capabilities.context_limit_for(provider_name, model_name)
      end

      def max_output_tokens_for(provider_name, model_name = nil)
        @catalog_capabilities.max_output_tokens_for(provider_name, model_name)
      end

      def effective_input_limit_for(provider_name, model_name = nil, safety_margin: 1024)
        @catalog_capabilities.effective_input_limit_for(provider_name, model_name, safety_margin: safety_margin)
      end

      def list
        @providers.keys
      end

      def catalog
        @catalog_capabilities.catalog
      end

      def catalog_providers_for(model_name)
        @catalog_capabilities.catalog_providers_for(model_name)
      end

      private

      def build_provider_instance(p_name, p_spec, headers, default_model, endpoint)
        # Issue #974: normalize through ProviderKey so a padded/invalid
        # YAML type hits its branch (or falls to default) instead of
        # raising ArgumentError on downcase or silently missing.
        type = ProviderKey.normalize(p_spec["type"])
        api_key_env = p_spec["api_key_env"]
        # Config holds at most a "rubik-secret:" pointer at this point
        # (SecretPolicy routed the plaintext into SecretStore on write);
        # resolve it lazily per build so keyring updates apply on refresh.
        api_key = Rubik::SecretStore.resolve(p_spec["api_key"])
        if api_key.nil? && Rubik::SecretStore.reference?(p_spec["api_key"].to_s)
          Rubik::Log.warn(:llm, "stored secret '#{p_spec['api_key'].delete_prefix(Rubik::SecretStore::REFERENCE_PREFIX)}' " \
                                "could not be retrieved via #{Rubik::SecretStore.backend_name}")
        end

        # Issue #886: every branch carries the dialect + resolved
        # capabilities (the legacy tool_native key is merged into the
        # resolved set by provider_capability_overrides). Resolve for the
        # model the branch actually constructs with: a nil default_model
        # falls back to the branch default, whose profile patterns (e.g.
        # anthropic thinking) must apply instead of the bare profile.
        effective_model = case type
                          when "ollama" then default_model || Profiles::DEFAULT_MODELS["ollama"]
                          when "anthropic" then default_model || Profiles::DEFAULT_MODELS["anthropic"]
                          when "openai_compatible", "openai" then default_model || Profiles::DEFAULT_MODELS["openai"]
                          else default_model || "default"
                          end
        capability_kwargs = {
          dialect: p_spec["dialect"],
          capabilities: capabilities_for(p_name, effective_model),
          capability_overrides: @provider_specs.dig(p_name, :capability_overrides),
          catalog_capability_overrides: catalog_capability_overrides_map(p_name)
        }
        # Issue #887: explicit dialect wins over the type switch.
        if Profiles.normalize_identifier(p_spec["dialect"]) == "openai_responses"
          return OpenAIResponsesProvider.new(
            name: p_name,
            endpoint: endpoint || OpenAIResponsesProvider::DEFAULT_ENDPOINT,
            api_key: api_key,
            api_key_env: api_key_env,
            headers: headers,
            model: default_model || Profiles::DEFAULT_MODELS["openai"],
            **capability_kwargs
          )
        end

        case type
        when "openai_compatible", "openai"
          OpenAICompatibleProvider.new(
            name: p_name,
            endpoint: endpoint || "https://api.openai.com/v1/chat/completions",
            api_key: api_key,
            api_key_env: api_key_env,
            headers: headers,
            model: default_model || Profiles::DEFAULT_MODELS["openai"],
            default_context_limit: spec_limit(p_spec, :context),
            default_max_output_tokens: spec_limit(p_spec, :output),
            **capability_kwargs
          )
        when "ollama"
          OllamaProvider.new(
            name: p_name,
            endpoint: endpoint || "http://localhost:11434",
            model: default_model || Profiles::DEFAULT_MODELS["ollama"],
            num_ctx: p_spec["num_ctx"],
            headers: headers,
            **capability_kwargs
          )
        when "anthropic"
          AnthropicProvider.new(
            name: p_name,
            model: default_model || Profiles::DEFAULT_MODELS["anthropic"],
            endpoint: endpoint,
            # Honor the same api_key / api_key_env that
            # openai-compatible specs already forward;
            # otherwise Anthropic auth fails silently.
            api_key: api_key,
            api_key_env: api_key_env,
            headers: headers,
            **capability_kwargs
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
            **capability_kwargs
          )
        end
      end

      def register_models_catalog(p_name, models, endpoint)
        @catalog_capabilities.register_models_catalog(p_name, models, endpoint)
      end

      def stored_dialect_for(p_str)
        @catalog_capabilities.stored_dialect_for(p_str)
      end

      def stored_capability_overrides_for(p_str)
        @catalog_capabilities.stored_capability_overrides_for(p_str)
      end

      def catalog_capability_overrides_map(p_str)
        @catalog_capabilities.catalog_capability_overrides_map(p_str)
      end

      def catalog_map_for(p_str, instance)
        @catalog_capabilities.catalog_map_for(p_str, instance)
      end
    end
  end
end
