# frozen_string_literal: true

module Rubik
  class Config
    # One-save write of several dotted keys. Used when two storage shapes
    # must agree on disk (a default model spec and its legacy "model" alias),
    # so a single failed save cannot leave half the pair persisted.
    module MultiSet
      private

      # All keys are validated before any mutation, so a blocked or invalid
      # later key cannot leave a partial in-memory update.
      def set_many(pairs, persist: nil)
        changes = []
        res = @monitor.synchronize do
          entries = pairs.map do |key, value|
            KeyPath.valid_config_key_path!(key, @data)
            return untrusted_project_write_rejection(key) if untrusted_project_write_blocked?(key, persist)

            typed_val = normalize_value(key, value)
            policy = guard_secret_write(key, typed_val, persist)
            return { ok: false, error: policy[:block], reason: :policy_blocked } if policy&.key?(:block)

            typed_val = policy[:typed_val] if policy&.key?(:typed_val)
            [key, typed_val]
          end

          layer = if persisting?(persist)
                    persist.to_s.downcase.to_sym == :project ? (@project_layer ||= {}) : (@global_layer ||= {})
                  else
                    @session_layer ||= {}
                  end

          entries.each do |key, typed_val|
            old_val = fetch(key)
            deep_set_key(@data, key, typed_val)
            deep_set_key(layer, key, typed_val)
            changes << [key, typed_val, old_val]
          end

          result = persisting?(persist) ? persist_result(save!(persist)) : { ok: true }
          result[:reason] = :persist_failed unless result[:ok]
          result
        end
        changes.each { |key, new_val, old_val| notify_change(key, new_val, old_val) if old_val != new_val }
        res
      end
    end
  end
end
