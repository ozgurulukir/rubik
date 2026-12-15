# frozen_string_literal: true

module Rubik
  class Config
    # Single home for the typed-value pipeline shared by dotted-key writes and
    # scoped overrides: parse scalars, coerce, validate, then handle whole
    # sections. Included into Config so Scoped inherits the same interface.
    module Coercion
      private

      def normalize_value(key, value)
        key_str = key.to_s
        typed = deep_stringify_keys(Schema.coerce(key_str, parse_scalar_for_key(key_str, value)))
        Schema.validate_value!(key_str, typed, strict: true)
        # Resolve the section from the full dotted path: a nested Hash default
        # (`tools.circuit_breaker`) is a section too, so a scalar written to it
        # would nil out every leaf under it just like `set("buffer", 5)`.
        # Empty-default sections stay open on purpose: the shell must tolerate
        # a malformed layer (`plugins.aliases` set to a scalar) instead of
        # refusing it at the write boundary.
        section = EnvLoader.deep_fetch(DEFAULT_CONFIG, key_str)
        if section.is_a?(Hash) && !section.empty? && !typed.is_a?(Hash)
          # Issue #759: a scalar replacing a whole section (set("buffer", 5))
          # silently reset every protected leaf under it to its permissive
          # default. A Hash section must stay a Hash.
          raise ArgumentError,
                "#{key_str} is a configuration section and must be written as a Hash " \
                "(set '#{key_str}.<key>' instead), got #{typed.inspect}"
        end

        return typed unless typed.is_a?(Hash)

        # Issue #997: nested keys of a whole-section write never passed
        # KeyPath (only the top dotted key did), so a padded nested key
        # planted an inert shadow. Validate every nested key by its
        # joined path before coercion/mutation — for open sections too.
        KeyPath.validate_nested_keys!(typed, key_str)
        typed = deep_dup(typed)
        Schema.coerce_nested!(typed, key_str)
        # Only spec'd sections validate their leaves — open sections
        # (providers, adapter) accept arbitrary child keys silently.
        validate_schema(typed, section, key_str) if section.is_a?(Hash) && !section.empty?
        typed
      end

      # Issue #774: scalar parsing must look up the key's type first. A
      # string-typed key (schema spec, or inferred from its default) keeps the
      # raw String — set("project.test_command", "0.5") stored a Float and a
      # "{a} {b}" statusline template was parsed into a Hash and silently
      # replaced by the default. Every other type parses as before.
      def parse_scalar_for_key(key_str, value)
        spec = EnvLoader.inferred_spec(key_str, DEFAULT_CONFIG)
        return value if spec.is_a?(Hash) && spec[:type] == :string && value.is_a?(String)

        parse_scalar_value(value)
      end
    end
  end
end
