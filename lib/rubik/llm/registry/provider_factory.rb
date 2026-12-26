# frozen_string_literal: true

require_relative "../../log"
require_relative "../../secret_store"
require_relative "../anthropic"
require_relative "../ollama"
require_relative "../openai"
require_relative "../openai_compatible"
require_relative "../openai_responses"
require_relative "../profiles"
require_relative "../provider_key"

module Rubik
  module LLM
    class Registry
      # Constructs and reconstructs provider instances for Registry:
      # config-declared specs, canonical builtin defaults, reload-safe
      # builtin recreations, and per-request routed provider clones.
      class ProviderFactory
        def initialize(registry, catalog_capabilities)
          @registry = registry
          @catalog_capabilities = catalog_capabilities
        end

        def default_builtin_instance(key, global_headers = nil)
          headers = global_headers || @registry.extract_global_headers(@registry.config)
          case key
          when "ollama" then OllamaProvider.new(model: Profiles::DEFAULT_MODELS["ollama"], headers: headers)
          when "openai" then OpenAIProvider.new(model: Profiles::DEFAULT_MODELS["openai"], headers: headers)
          else AnthropicProvider.new(model: Profiles::DEFAULT_MODELS["anthropic"], headers: headers)
          end
        end

        # Issue #895: the ollama/openai recreations must forward identity,
        # endpoint, and credentials exactly like the anthropic branch
        # below — a dynamically registered builtin (no providers.<name>
        # spec to rebuild it from) must not silently lose them on the
        # first unrelated providers.* reload. Resolved capabilities and
        # their inputs ride along so the profile survives too (#886).
        def recreate_builtins(providers, global_headers)
          if providers["ollama"].instance_of?(OllamaProvider)
            old = providers["ollama"]
            providers["ollama"] = OllamaProvider.new(
              name: old.name,
              endpoint: old.endpoint,
              model: Profiles.normalize_model_name(old.model) || Profiles::DEFAULT_MODELS["ollama"],
              num_ctx: old.num_ctx,
              headers: global_headers,
              dialect: old.dialect,
              capabilities: old.capabilities,
              capability_overrides: old.capability_overrides,
              catalog_capability_overrides: @registry.preserved_catalog_map("ollama", old)
            )
          end
          if providers["openai"].instance_of?(OpenAIProvider)
            old = providers["openai"]
            providers["openai"] = OpenAIProvider.new(
              name: old.name.to_s.empty? ? "openai" : old.name,
              model: Profiles.normalize_model_name(old.model) || Profiles::DEFAULT_MODELS["openai"],
              endpoint: old.endpoint.to_s.empty? ? Registry::DEFAULT_ENDPOINT_BY_PROVIDER_NAME["openai"] : old.endpoint,
              api_key: old.api_key,
              api_key_env: old.api_key_env,
              headers: global_headers,
              dialect: old.dialect,
              capabilities: old.capabilities,
              capability_overrides: old.capability_overrides,
              catalog_capability_overrides: @registry.preserved_catalog_map("openai", old)
            )
          end
          return unless providers["anthropic"].instance_of?(AnthropicProvider)

          # Forward every credential/identity field the recreation would
          # otherwise drop: refresh_llm_registry! reloads on any
          # providers.* change, and a dynamically registered anthropic
          # provider (no config spec to rebuild it from) must keep its
          # name, key source, and formatter across the reload.
          old = providers["anthropic"]
          providers["anthropic"] = AnthropicProvider.new(
            name: old&.name,
            model: Profiles.normalize_model_name(old&.model) || Profiles::DEFAULT_MODELS["anthropic"],
            endpoint: old&.endpoint,
            formatter: old&.formatter,
            api_key: old&.api_key,
            api_key_env: old&.api_key_env,
            headers: global_headers,
            dialect: old&.dialect,
            capabilities: old&.capabilities,
            capability_overrides: old&.capability_overrides,
            catalog_capability_overrides: @registry.preserved_catalog_map("anthropic", old)
          )
        end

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
            capabilities: @catalog_capabilities.capabilities_for(p_name, effective_model),
            capability_overrides: @registry.provider_specs.dig(p_name, :capability_overrides),
            catalog_capability_overrides: @catalog_capabilities.catalog_capability_overrides_map(p_name)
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
              default_context_limit: @catalog_capabilities.spec_limit(p_spec, :context),
              default_max_output_tokens: @catalog_capabilities.spec_limit(p_spec, :output),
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
            fallback_endpoint = endpoint || Registry::DEFAULT_ENDPOINT_BY_PROVIDER_NAME[p_name] || "http://localhost:8000/v1/chat/completions"
            OpenAICompatibleProvider.new(
              name: p_name,
              endpoint: fallback_endpoint,
              api_key: api_key,
              api_key_env: api_key_env,
              headers: headers,
              model: default_model || "default",
              default_context_limit: @catalog_capabilities.spec_limit(p_spec, :context),
              default_max_output_tokens: @catalog_capabilities.spec_limit(p_spec, :output),
              **capability_kwargs
            )
          end
        end

        def get_for_unwrapped(spec)
          return nil unless spec.is_a?(Hash)

          provider_name = @registry.normalize_provider_name(spec["provider"])
          # Issue #951: whitespace-only names normalize to nil so the
          # existing routed fallbacks (custom.model / branch defaults)
          # apply instead of constructing a provider with a blank model.
          model_name = Profiles.normalize_model_name(spec["name"])
          endpoint = spec["endpoint"] || spec["host"] || spec["url"]

          global_headers = @registry.extract_global_headers(@registry.config)

          # Issue #887: dialect-selected Responses providers rebuild as
          # Responses (never as Chat Completions), routed model included.
          custom = @registry.get(provider_name)
          if Profiles.normalize_identifier(@catalog_capabilities.stored_dialect_for(provider_name)) == "openai_responses" || custom.is_a?(OpenAIResponsesProvider)
            routed_model = model_name || Profiles.normalize_model_name(custom.respond_to?(:model) ? custom.model : nil) || Profiles::DEFAULT_MODELS["openai"]
            return OpenAIResponsesProvider.new(
              name: custom.respond_to?(:name) && custom.name && !custom.name.to_s.empty? ? custom.name : provider_name,
              endpoint: (custom.respond_to?(:endpoint) ? custom.endpoint : nil) || endpoint,
              api_key: custom.respond_to?(:api_key) ? custom.api_key : nil,
              api_key_env: custom.respond_to?(:api_key_env) ? custom.api_key_env : nil,
              headers: global_headers.merge(custom.respond_to?(:headers) ? (custom.headers || {}) : {}),
              model: routed_model,
              dialect: "openai_responses",
              capabilities: @catalog_capabilities.capabilities_for(provider_name, routed_model),
              capability_overrides: @catalog_capabilities.stored_capability_overrides_for(provider_name),
              catalog_capability_overrides: @catalog_capabilities.catalog_map_for(provider_name, custom)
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
              dialect: @catalog_capabilities.stored_dialect_for(provider_name),
              capabilities: @catalog_capabilities.capabilities_for(provider_name, routed_model),
              capability_overrides: @catalog_capabilities.stored_capability_overrides_for(provider_name),
              catalog_capability_overrides: @catalog_capabilities.catalog_map_for(provider_name, custom)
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
              dialect: @catalog_capabilities.stored_dialect_for(provider_name),
              capabilities: @catalog_capabilities.capabilities_for(provider_name, routed_model),
              capability_overrides: @catalog_capabilities.stored_capability_overrides_for(provider_name),
              catalog_capability_overrides: @catalog_capabilities.catalog_map_for(provider_name, custom)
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
            openai_kwargs[:dialect] = @catalog_capabilities.stored_dialect_for(provider_name)
            openai_kwargs[:capabilities] = @catalog_capabilities.capabilities_for(provider_name, routed_model)
            openai_kwargs[:capability_overrides] = @catalog_capabilities.stored_capability_overrides_for(provider_name)
            openai_kwargs[:catalog_capability_overrides] = @catalog_capabilities.catalog_map_for(provider_name, custom)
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
              dialect: @catalog_capabilities.stored_dialect_for(provider_name),
              capabilities: @catalog_capabilities.capabilities_for(provider_name, routed_model),
              capability_overrides: @catalog_capabilities.stored_capability_overrides_for(provider_name),
              catalog_capability_overrides: @catalog_capabilities.catalog_map_for(provider_name, custom)
            )
          else
            custom
          end
        end
      end
    end
  end
end
