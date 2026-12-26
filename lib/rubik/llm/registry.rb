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
require_relative "registry/provider_factory"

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
        @provider_factory = ProviderFactory.new(self, @catalog_capabilities)
        global_headers = extract_global_headers(config)
        @providers = {
          "ollama" => @provider_factory.default_builtin_instance("ollama", global_headers),
          "openai" => @provider_factory.default_builtin_instance("openai", global_headers),
          "anthropic" => @provider_factory.default_builtin_instance("anthropic", global_headers)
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
        @provider_factory.recreate_builtins(@providers, global_headers)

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
        @provider_factory.default_builtin_instance(key)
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
        @provider_factory.get_for_unwrapped(spec)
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
        @provider_factory.build_provider_instance(p_name, p_spec, headers, default_model, endpoint)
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
