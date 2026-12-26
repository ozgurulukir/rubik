# frozen_string_literal: true

require_relative "../../config"
require_relative "../openai_compatible"
require_relative "../profiles"
require_relative "../provider_key"
require_relative "../../text/input_budget"
require "uri"

module Rubik
  module LLM
    class Registry
      # Owns model catalog population/views, stored provider metadata and
      # capability overrides, and capability/limit resolution for a Registry.
      # Reads canonical state (@models_catalog, @provider_specs, @providers,
      # @config) directly from the owning Registry so load_from_config resets
      # remain atomic at the Registry boundary.
      class CatalogCapabilities
        def initialize(registry)
          @registry = registry
        end

        # Plan 61 D-5: role specs may carry per-role limits (context_limit /
        # max_output_tokens / num_ctx); provider-level spec values are the
        # fallback so custom providers no longer silently run with the 32k
        # constructor default.
        def spec_limit(p_spec, kind)
          key = kind == :context ? "context_limit" : "max_output_tokens"
          alt_key = kind == :context ? "context_window" : nil
          value = p_spec[key] || (alt_key && p_spec[alt_key])
          # Non-numeric junk (or a stray Hash) reads as "unset" instead of
          # detonating on #to_i (issue #895 hardening).
          Capabilities.positive_int(value)
        end

        # Provider-level capability overrides (precedence level 2, issue
        # #886): the legacy top-level keys (context_limit / context_window,
        # max_output_tokens, tool_native) merged under the explicit
        # `capabilities` hash, which wins on conflict.
        def provider_capability_overrides(p_spec)
          overrides = {}
          context = spec_limit(p_spec, :context)
          overrides["context_limit"] = context if context
          output = spec_limit(p_spec, :output)
          overrides["max_output_tokens"] = output if output
          overrides["tool_native"] = p_spec["tool_native"] if p_spec.key?("tool_native")
          caps = p_spec["capabilities"]
          overrides.merge!(caps) if caps.is_a?(Hash)
          overrides
        end

        # Fully resolved Capabilities for one (provider, model) pair
        # (issue #886). Providers registered from config resolve through
        # their stored spec + catalog; dynamically registered instances
        # fall back to their own constructor defaults as level-2 inputs.
        def capabilities_for(provider_name, model_name = nil)
          p_str = @registry.normalize_provider_name(provider_name)
          # Issue #951: one normalized spelling drives both the catalog
          # lookup and profile resolution, so padded configured names hit
          # the same entry (and patterns) as their clean twins.
          normalized_model = Profiles.normalize_model_name(model_name)
          entry = normalized_model ? @registry.models_catalog["#{p_str}/#{normalized_model}"] : nil
          Profiles.resolve(
            model_name: normalized_model,
            dialect: stored_dialect_for(p_str),
            endpoint: stored_endpoint_for(p_str),
            provider_name: p_str,
            provider_overrides: stored_capability_overrides_for(p_str),
            model_overrides: catalog_capability_overrides(entry)
          )
        end

        def configured_default_max_output_tokens
          return nil unless @registry.config

          # Config.get_int resolves every config shape (Config instance, flat or
          # nested Hash) and falls back cleanly on nil/false through one dotted-key read.
          val = Rubik::Config.get_int(@registry.config, "llm.default_max_output_tokens", 0)
          val if val.positive?
        end

        def context_limit_for(provider_name, model_name)
          p_str = @registry.normalize_provider_name(provider_name)
          # Issue #951: "" preserves the historical catalog miss for
          # nil/blank names while padded names hit their clean entry.
          m_str = Profiles.normalize_model_name(model_name) || ""

          catalog_entry = @registry.models_catalog["#{p_str}/#{m_str}"]
          catalog_limit = Capabilities.positive_int(catalog_entry && catalog_entry[:context_limit])
          return catalog_limit if catalog_limit

          # Issue #886: the resolved profile carries the per-vendor limit
          # (catalog capabilities > provider spec > profile > generic);
          # the instance default remains a safety net for providers whose
          # capabilities resolved without a stored spec.
          caps_limit = capabilities_for(p_str, m_str).context_limit
          return caps_limit if caps_limit

          provider = @registry.get(p_str)
          return provider.default_context_limit if provider.is_a?(OpenAICompatibleProvider) && provider.default_context_limit&.positive?

          Profiles.generic_capabilities.context_limit
        end

        def max_output_tokens_for(provider_name, model_name = nil)
          p_str = @registry.normalize_provider_name(provider_name)
          m_str = Profiles.normalize_model_name(model_name) || ""

          catalog_entry = @registry.models_catalog["#{p_str}/#{m_str}"]
          catalog_output = Capabilities.positive_int(catalog_entry && catalog_entry[:max_output_tokens])
          return catalog_output if catalog_output

          explicit = explicit_max_output_tokens_for(p_str, catalog_entry)
          return explicit if explicit

          caps = capabilities_for(p_str, m_str)
          default_for_p = caps.max_output_tokens || Profiles.generic_capabilities.max_output_tokens

          cfg_val = configured_default_max_output_tokens
          if cfg_val
            # The pre-#886 name list (anthropic/openai/deepseek/gemini) is
            # now the resolved profile's ceiling: profiles topping out at
            # 16,384 keep their floor over the global llm.* default.
            return [cfg_val, default_for_p].max if default_for_p >= 16_384

            return cfg_val
          end

          default_for_p
        end

        def effective_input_limit_for(provider_name, model_name = nil, safety_margin: 1024)
          c_limit = context_limit_for(provider_name, model_name)
          max_out = max_output_tokens_for(provider_name, model_name)
          Rubik::Text::InputBudget.effective_input_ceiling(
            context_limit: c_limit,
            max_output_tokens: max_out,
            safety_margin: safety_margin
          )
        end

        def catalog
          result = {}
          @registry.providers.each do |p_name, instance|
            models_for_p = @registry.models_catalog.values.select { |m| m[:provider] == p_name }
            raw_endpoint = if instance.respond_to?(:endpoint)
                             instance.endpoint
                           else
                             (instance.respond_to?(:host) ? instance.host : "cloud")
                           end
            result[p_name] = {
              type: instance.class.name.split("::").last,
              # Issue #895 hardening: never render embedded credentials.
              endpoint: strip_endpoint_userinfo(raw_endpoint),
              models: models_for_p.map { |m| { name: m[:name], context_limit: m[:context_limit], max_output_tokens: m[:max_output_tokens] } }
            }
          end
          result
        end

        # Ordered providers listing this exact normalized name. Catalog entries
        # carry provider/name, so keys never have to be re-derived.
        def catalog_providers_for(model_name)
          name = Profiles.normalize_model_name(model_name)
          return [] if name.nil?

          @registry.models_catalog.filter_map do |_key, entry|
            next unless entry.is_a?(Hash) && entry[:name] == name

            provider = ProviderKey.normalize(entry[:provider])
            provider unless provider.empty?
          end.uniq
        end

        def register_models_catalog(p_name, models, endpoint)
          return unless models.is_a?(Array)

          models.each do |m_entry|
            if m_entry.is_a?(Hash)
              # Issue #951: catalog keys and stored names share the one
              # normalized spelling lookups use; blank junk is skipped
              # instead of registering a "provider/" entry nobody hits.
              m_name = Profiles.normalize_model_name(m_entry["name"])
              next if m_name.nil?

              # Keep missing limits nil so context_limit_for can fall through
              # to the provider-level limit instead of pinning the generic
              # 32,768 default (issue #745). Non-numeric junk also reads as
              # unset (issue #895 hardening); the per-model `capabilities`
              # hash is precedence level 1 for capabilities_for (#886).
              c_limit = m_entry["context_limit"] || m_entry["context_window"]
              @registry.models_catalog["#{p_name}/#{m_name}"] = {
                provider: p_name,
                name: m_name,
                context_limit: Capabilities.positive_int(c_limit),
                max_output_tokens: Capabilities.positive_int(m_entry["max_output_tokens"]),
                capabilities: m_entry["capabilities"].is_a?(Hash) ? m_entry["capabilities"] : nil,
                endpoint: endpoint
              }
            elsif m_entry.is_a?(String)
              m_name = Profiles.normalize_model_name(m_entry)
              next if m_name.nil?

              @registry.models_catalog["#{p_name}/#{m_name}"] = {
                provider: p_name,
                name: m_name,
                context_limit: nil,
                max_output_tokens: nil,
                capabilities: nil,
                endpoint: endpoint
              }
            end
          end
        end

        # Stored-spec dialect, else the registered instance's dialect.
        def stored_dialect_for(p_str)
          spec = @registry.provider_specs[p_str]
          return spec[:dialect] if spec && spec[:dialect]

          instance = @registry.get(p_str)
          instance.dialect if instance.respond_to?(:dialect)
        end

        def stored_endpoint_for(p_str)
          spec = @registry.provider_specs[p_str]
          return spec[:endpoint] if spec && spec[:endpoint]

          instance = @registry.get(p_str)
          instance.endpoint if instance.respond_to?(:endpoint)
        end

        # Stored level-2 overrides; for dynamically registered instances
        # (no spec) their constructor defaults act as level 2, preserving
        # the pre-#886 instance-default precedence.
        def stored_capability_overrides_for(p_str)
          spec = @registry.provider_specs[p_str]
          return spec[:capability_overrides] if spec

          instance_capability_overrides(@registry.get(p_str))
        end

        def instance_capability_overrides(instance)
          return nil unless instance.is_a?(OpenAICompatibleProvider)

          # The instance's own level-2 inputs win; its resolved capabilities
          # supply the limits/tool_native an explicit capabilities: build
          # encoded without overrides. The constructor defaults
          # (default_context_limit & friends) are NOT re-injected: they are
          # already merged into capability_overrides when explicitly given,
          # and re-deriving them would let the generic 32k default shadow
          # the profile limit (e.g. deepseek's 64k) the instance resolved.
          overrides = {}
          overrides.merge!(instance.capability_overrides.transform_keys(&:to_s)) if instance.capability_overrides.is_a?(Hash)
          overrides["tool_native"] = instance.formatter.tool_native if instance.formatter.respond_to?(:tool_native) && !overrides.key?("tool_native")
          if instance.capabilities
            overrides["context_limit"] = instance.capabilities.context_limit if instance.capabilities.context_limit && !overrides.key?("context_limit")
            overrides["max_output_tokens"] = instance.capabilities.max_output_tokens if instance.capabilities.max_output_tokens && !overrides.key?("max_output_tokens")
            overrides["tool_native"] = instance.capabilities.tool_native unless overrides.key?("tool_native")
            # Issue #880: a registry alias rebuild resolves capabilities by the
            # alias key, losing a profile-derived split flag the instance's own
            # name selected — forward it like the limits above.
            if instance.capabilities.respond_to?(:split_stream_index) && !overrides.key?("split_stream_index")
              overrides["split_stream_index"] = instance.capabilities.split_stream_index
            end
          end
          overrides.empty? ? nil : overrides
        end

        # Issue #900: per-model catalog overrides map for one provider,
        # { "model" => overrides }, injected into built instances so direct
        # calls with a different opts[:model] resolve that model's catalog
        # entry. Empty entries are dropped; nil when the provider has none.
        def catalog_capability_overrides_map(p_str)
          map = {}
          @registry.models_catalog.each_value do |entry|
            next unless entry[:provider] == p_str

            overrides = catalog_capability_overrides(entry)
            map[entry[:name].to_s] = overrides if overrides && !overrides.empty?
          end
          map.empty? ? nil : map
        end

        # Registry catalog wins; a dynamically registered instance's own
        # injected map is the fallback (routed rebuilds must not drop it).
        def catalog_map_for(p_str, instance)
          catalog_capability_overrides_map(p_str) ||
            (instance.catalog_capability_overrides if instance.respond_to?(:catalog_capability_overrides))
        end

        # Level-1 overrides from a catalog entry: legacy top-level limits
        # merged under the entry's explicit `capabilities` hash.
        def catalog_capability_overrides(entry)
          return nil unless entry

          overrides = {}
          overrides["context_limit"] = entry[:context_limit] if entry[:context_limit]
          overrides["max_output_tokens"] = entry[:max_output_tokens] if entry[:max_output_tokens]
          caps = entry[:capabilities]
          overrides.merge!(caps) if caps.is_a?(Hash)
          overrides
        end

        private

        # An explicitly configured output ceiling (model capabilities >
        # provider spec > instance default) beats the global llm.* default
        # in max_output_tokens_for — the pre-#886 instance check, now
        # aware of the level-1 capabilities hash.
        def explicit_max_output_tokens_for(p_str, catalog_entry)
          caps = catalog_entry && catalog_entry[:capabilities]
          if caps.is_a?(Hash)
            value = Capabilities.positive_int(caps["max_output_tokens"] || caps[:max_output_tokens])
            return value if value
          end

          spec = @registry.provider_specs[p_str]
          if spec && spec[:capability_overrides]
            value = Capabilities.positive_int(
              spec[:capability_overrides]["max_output_tokens"] || spec[:capability_overrides][:max_output_tokens]
            )
            return value if value
          end

          provider = @registry.get(p_str)
          return provider.default_max_output_tokens if provider.is_a?(OpenAICompatibleProvider) && provider.default_max_output_tokens&.positive?

          nil
        end

        def strip_endpoint_userinfo(endpoint)
          str = endpoint.to_s
          uri = URI.parse(str)
          return str unless uri.is_a?(URI::HTTP) && uri.userinfo

          # userinfo= alone does not clear @user/@password in Ruby's URI.
          uri.user = nil
          uri.password = nil
          uri.to_s
        rescue URI::Error
          str
        end
      end
    end
  end
end
