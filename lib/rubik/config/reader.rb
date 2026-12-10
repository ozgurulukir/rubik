# frozen_string_literal: true

require_relative "../storage/layout"

module Rubik
  class Config
    # The read seam for dotted configuration keys. Config values arrive in
    # three coexisting shapes across the codebase — a Config instance, a
    # plain Hash (flat dotted key or nested), and nil (unset) — and
    # Storage::Layout.config_get is the battle-tested resolver for all of
    # them. get()/get_int() give that resolver a home on Config itself, so
    # callers stop re-implementing `config&.fetch(key, default) || default`
    # chains (with their per-key default bookkeeping) at every call site.
    #
    # Coercion note: values are validated and coerced at the WRITE boundary
    # (schema validation + the env loader). The read-side helpers only apply
    # the lenient legacy conversion — nil falls back to the default and
    # integers go through #to_i — so Config instances and Hash configs (the
    # shape tests hand-roll) behave identically.
    def self.get(config, key, default = nil)
      Storage::Layout.config_get(config, key, default)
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
