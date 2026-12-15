# frozen_string_literal: true

# Provider/model catalog CRUD (G21 extraction from config.rb): the mutating
# verbs over the `models.<role>` and `providers.<name>` storage shapes. The
# read-side `model_spec` stays typed access in config.rb (Plan 66 ruling).
# Public API is unchanged — these are Config instance methods via include;
# config never prints, outcome hashes (ok/error/reason) let callers report.
module Rubik
  class Config
    module ModelCatalog
      def set_model_spec(role, provider:, name:, endpoint: nil, host: nil, persist: nil)
        role_str = role.to_s.downcase
        # Issue #951: persist canonical specs so padded CLI/config
        # values never reach disk (or the next load) verbatim.
        spec_hash = {
          "provider" => ascii_strip(provider),
          "name" => ascii_strip(name)
        }
        target_endpoint = endpoint || host
        spec_hash["endpoint"] = target_endpoint if target_endpoint

        # Funnel through set so the write is monitor-synchronized, typed and
        # layered like every other config mutation; set also notifies.
        # A default role updates the legacy "model" alias too. Write both
        # keys in one transaction so one disk save cannot leave them
        # disagreeing, and a failed save is reported instead of swallowed.
        if role_str == "default"
          set_many({ "models.default" => spec_hash, "model" => spec_hash }, persist: persist)
        else
          set("models.#{role_str}", spec_hash, persist: persist)
        end
      end

      # ── Provider-model catalog (providers.<name> storage shape) ──────────
      # The spec hash and its "models" array (Hash entries with "name" /
      # "context_limit"; legacy bare String names tolerated) are storage
      # shape: commands ask intent here instead of re-encoding it per
      # !model/!provider branch.

      # Live spec hash for `provider`, or nil when unknown (absent or empty —
      # the historical !provider "not found" semantics).
      def provider_spec(provider)
        spec = fetch("providers.#{provider}")
        spec.is_a?(Hash) && !spec.empty? ? spec : nil
      end

      # Replace (or append) provider's catalog entry for `model` with the
      # given context limit. {ok: false, reason: :unknown_provider} when the
      # provider is unknown.
      def upsert_provider_model(provider, model, context_limit:, persist: nil)
        stripped_model = ascii_strip(model)
        mutate_provider_models(provider, persist: persist) do |models|
          models.reject! { |m| model_entry_name(m) == stripped_model }
          models << { "name" => stripped_model, "context_limit" => context_limit }
        end
      end

      # Drop provider's catalog entry for `model`. {ok: false,
      # reason: :unknown_provider} when the provider is unknown; removing an
      # absent model is a successful no-op (matches the historical
      # !provider remove-model report).
      def remove_provider_model(provider, model, persist: nil)
        stripped_model = ascii_strip(model)
        mutate_provider_models(provider, persist: persist) do |models|
          models.reject! { |m| model_entry_name(m) == stripped_model }
        end
      end

      # Drop a provider and its catalog entirely. Like the model verbs this
      # notifies no listener — callers refresh the runtime explicitly. Routed
      # through delete so the removal survives the disk merge.
      def remove_provider(provider, persist: nil)
        return { ok: false, error: "Provider '#{provider}' not found", reason: :unknown_provider } unless provider_spec(provider)

        delete("providers.#{provider}", persist: persist)
      end

      private

      # Issue #951: canonical dup of a complete model spec with
      # provider/name stripped, so padded configured specs never leak
      # verbatim into routing. ASCII strip only — Config stays
      # independent of the LLM layer, and the registry's Unicode trim
      # covers NBSP-padded names end to end. Merge returns a new hash
      # and strip returns new strings, so frozen values are safe and
      # the input is never mutated (Scoped#fetch hands out its live
      # overrides node, unlike Config#fetch which deep-dups).
      def stripped_model_spec(spec)
        spec.merge("provider" => ascii_strip(spec["provider"]), "name" => ascii_strip(spec["name"]))
      end

      # ASCII strip that counts invalid byte sequences as missing ("")
      # instead of raising ArgumentError/EncodingError mid-routing —
      # String#strip detonates on invalid UTF-8, mirroring
      # ToolCallId.trim_unicode_whitespace's invalid-encoding guard.
      def ascii_strip(value)
        value.to_s.strip
      rescue ArgumentError, EncodingError
        ""
      end

      # A complete spec replaces the merged one wholesale so a stale endpoint
      # from a lower-precedence layer is not inherited. Called per layer in
      # precedence order by Config#recompute_data!.
      def replace_complete_model_specs!(merged, cfg)
        if cfg["models"].is_a?(Hash)
          cfg["models"].each do |role, spec|
            next unless spec.is_a?(Hash) && spec["provider"] && spec["name"]

            merged["models"] ||= {}
            merged["models"][role.to_s] = deep_dup(spec)
          end
        end
        model = cfg["model"]
        merged["model"] = deep_dup(model) if model.is_a?(Hash) && model["provider"] && model["name"]
      end

      def mutate_provider_models(provider, persist:)
        p_spec = provider_spec(provider)
        return { ok: false, error: "Provider '#{provider}' not found", reason: :unknown_provider } unless p_spec

        models = Array(p_spec["models"]).dup
        yield models
        p_spec["models"] = models
        set("providers.#{provider}", p_spec, persist: persist)
      end

      # Catalog entries are Hash-shaped today; older configs stored bare model
      # name Strings. One predicate keeps the tolerance from drifting per verb.
      def model_entry_name(entry)
        ascii_strip(entry.is_a?(Hash) ? entry["name"] : entry)
      end
    end
  end
end
