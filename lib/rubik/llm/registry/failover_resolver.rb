# frozen_string_literal: true

require_relative "../../config"
require_relative "../../log"
require_relative "../circuit_breaker"
require_relative "../failover_provider"
require_relative "../profiles"
require_relative "../provider_key"

module Rubik
  module LLM
    class Registry
      # Resolves llm.fallback entries, builds the per-registry CircuitBreaker,
      # and wraps routed providers in FailoverProvider with per-attempt
      # "provider/model" deduplication.
      class FailoverResolver
        def initialize(registry)
          @registry = registry
        end

        # Issue #890: routed providers are wrapped in a failover decorator
        # when llm.fallback is configured — the shared seam for both the
        # Router and the main loop (which resolves via Router#route).
        # Breaker keys are per-attempt "provider/model" (not provider-only)
        # so a same-provider different-model fallback is not skipped when
        # the primary model's circuit opens; entries equal to the primary
        # attempt or duplicating an earlier fallback are deduped (a
        # self-fallback would otherwise double-count one logical call).
        def resolve(spec)
          provider = @registry.get_for_unwrapped(spec)
          return provider if provider.nil? || provider.is_a?(FailoverProvider)

          entries = fallback_entries
          return provider if entries.empty?

          primary_provider_key = ProviderKey.normalize(spec["provider"])
          primary_provider_key = ProviderKey.normalize(ProviderKey.derive(provider)) if primary_provider_key.empty?
          primary_key = attempt_key(primary_provider_key, Profiles.normalize_model_name(spec["name"]) || provider_model(provider))

          fallbacks = []
          seen = { primary_key => true }
          entries.each do |fb_provider, fb_model, _fb_key|
            resolved = @registry.get_for_unwrapped({ "provider" => fb_provider, "name" => fb_model })
            unless resolved
              Rubik::Log.warn(:llm, "failover: llm.fallback entry '#{fallback_label(fb_provider, fb_model)}' " \
                                    "could not be resolved (unknown provider or model); skipping")
              next
            end

            fb_key = attempt_key(fb_provider, fb_model || provider_model(resolved))
            next if seen.key?(fb_key)

            seen[fb_key] = true
            fallbacks << [fb_key, resolved]
          end
          return provider if fallbacks.empty?

          FailoverProvider.new(
            primary: provider, primary_key: primary_key,
            fallbacks: fallbacks, circuit_breaker: @registry.circuit_breaker
          )
        end

        # Parsed llm.fallback entries: [[provider_key, model_or_nil, breaker_key], ...]
        # Malformed entries are logged and dropped instead of vanishing.
        def fallback_entries
          raw = Rubik::Config.get(@registry.config, "llm.fallback", [])
          unless raw.is_a?(Array)
            Rubik::Log.warn(:llm, "failover: llm.fallback #{raw.inspect} is malformed (expected an array of \"provider/model\" strings); ignoring") if raw
            return []
          end

          raw.filter_map do |entry|
            unless entry.is_a?(String)
              Rubik::Log.warn(:llm, "failover: llm.fallback entry #{entry.inspect} is malformed " \
                                    "(expected a \"provider/model\" string); skipping")
              next
            end

            begin
              provider_key, model = entry.split("/", 2)
              provider_key = ProviderKey.normalize(provider_key)
              model = Profiles.normalize_model_name(model)
            rescue ArgumentError, EncodingError
              Rubik::Log.warn(:llm, "failover: llm.fallback entry #{entry.inspect} is malformed (invalid encoding); skipping")
              next
            end
            if provider_key.nil? || provider_key.empty?
              Rubik::Log.warn(:llm, "failover: llm.fallback entry #{entry.inspect} is malformed (missing provider); skipping")
              next
            end

            [provider_key, model, attempt_key(provider_key, model)]
          end
        end

        def build_circuit_breaker(config)
          threshold = Rubik::Config.get(config, "llm.breaker.threshold", nil)
          cooldown = Rubik::Config.get(config, "llm.breaker.cooldown_seconds", nil)
          CircuitBreaker.new(
            threshold: threshold.nil? ? CircuitBreaker::DEFAULT_THRESHOLD : threshold,
            cooldown_seconds: cooldown.nil? ? CircuitBreaker::DEFAULT_COOLDOWN_SECONDS : cooldown
          )
        end

        private

        # Per-attempt breaker key: "provider/model" when the model is
        # known, else the bare provider key.
        def attempt_key(provider_key, model)
          model_str = Profiles.normalize_model_name(model)
          key = ProviderKey.normalize(provider_key)
          model_str.nil? ? key : "#{key}/#{model_str}"
        end

        def provider_model(provider)
          provider.model if provider.respond_to?(:model)
        rescue StandardError
          nil
        end

        def fallback_label(fb_provider, fb_model)
          fb_model ? "#{fb_provider}/#{fb_model}" : fb_provider.to_s
        end
      end
    end
  end
end
