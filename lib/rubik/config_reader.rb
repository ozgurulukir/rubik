# frozen_string_literal: true

# Core low-level dotted-key read seam (not part of the config component):
# no dependencies on storage, platform, or security, so every layer can
# consume it without creating a require cycle or a component edge.
module Rubik
  class Config
    # The read seam for dotted configuration keys. Config values arrive in
    # three coexisting shapes across the codebase — a Config instance, a
    # plain Hash (flat dotted key or nested), and nil (unset) — and this
    # resolver handles all of them: flat/dig for Hash, #fetch for other
    # objects, default for nil.
    #
    # Coercion note: values are validated and coerced at the WRITE boundary
    # (schema validation + the env loader). The read-side helpers only apply
    # the lenient legacy conversion — nil falls back to the default and
    # integers go through #to_i — so Config instances and Hash configs (the
    # shape tests hand-roll) behave identically.
    def self.get(config, key, default = nil)
      return default if config.nil?

      val = if config.is_a?(Hash)
              if config.key?(key)
                config[key]
              elsif config.key?(key.to_s)
                config[key.to_s]
              else
                begin
                  config.dig(*key.to_s.split("."))
                rescue TypeError
                  nil
                end
              end
            elsif config.respond_to?(:fetch)
              config.fetch(key, nil)
            end
      val.nil? ? default : val
    end

    # Like get, but coerces to Integer with the lenient legacy semantics:
    # nil or non-numeric values (like booleans, which do not implement #to_i
    # and the old `|| default` chains dropped for false) fall back to the
    # default; anything else goes through #to_i ("12" -> 12, 3.7 -> 3, "abc" -> 0).
    def self.get_int(config, key, default = nil)
      raw = get(config, key, default)
      raw = default if raw.nil? || !raw.respond_to?(:to_i)
      raw.to_i
    end
  end
end
