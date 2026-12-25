# frozen_string_literal: true

require_relative "tool_call_id"

module Rubik
  class Config
    # Issue #561: typed-value validation shared by explicit writes and the
    # boot-time env layer, plus the fail-soft env guard. Kept out of
    # defaults.rb so the schema/default tables stay inside the file-size
    # hygiene limit.
    module EnvGuard
      private

      # Explicit writes (Config#set / Scoped#set) keep strict validation;
      # boot-time env validation passes strict: false so a malformed RUBIK_*
      # variable is dropped with a warning instead of crashing Config.new.
      def validate_typed_value!(key, value, strict: true)
        return true unless Schema::DEFINITIONS.key?(key.to_s)

        Schema.validate_value!(key, value, strict: strict)
      end

      # Walk the env layer's typed leaves and remove any value that fails its
      # spec, recording a warning instead of raising. Keys without a
      # DEFINITIONS entry are validated against the type inferred from their
      # default (issue #774): RUBIK_CONTEXT_MAX_TOKENS=abc previously landed
      # as the raw String "abc" with no warning, although the fail-soft env
      # contract promises one. Mutates and returns the layer so the merged
      # config never sees the rejected value (and cannot resurrect it on a
      # later set).
      def validate_env_layer!(layer, warnings, prefix = "")
        return layer unless layer.is_a?(Hash)

        layer.each_key do |key|
          full = prefix.empty? ? key.to_s : "#{prefix}.#{key}"
          val = layer[key]
          if val.is_a?(Hash)
            validate_env_layer!(val, warnings, full)
            next
          end

          spec = EnvLoader.inferred_spec(full, DEFAULT_CONFIG)
          next if spec.nil? || Schema.validate_value!(full, val, strict: false, spec: spec)

          warnings << "[CONFIG] Ignoring invalid environment value '#{full}=#{val.inspect}'; " \
                      "using the configured default instead."
          layer.delete(key)
        end
        layer
      end

      # File-sourced layers are hand-edited, so a mistyped known key must
      # degrade to a warning (and the default) instead of aborting boot.
      # Mirrors validate_env_layer!'s fail-soft path, but also drops a
      # section whose value is not a Hash so its leaves cannot be nilled,
      # and a Hash planted at a schema-typed leaf (issue #772): the scalar
      # case was dropped here, but a Hash recursed with no schema and
      # survived sanitization, crashing boot in the strict validation.
      def sanitize_file_layer!(layer, warnings, schema = DEFAULT_CONFIG, prefix = "", root_schema = schema)
        return layer unless layer.is_a?(Hash)

        layer.each_key do |key|
          full = prefix.empty? ? key.to_s : "#{prefix}.#{key}"
          val = layer[key]
          section = schema.is_a?(Hash) ? schema[key.to_s] : nil
          spec = EnvLoader.inferred_spec(full, root_schema)
          explicit_spec = Schema.spec_for(full)

          if section.is_a?(Hash) && !section.empty? && !val.is_a?(Hash)
            warnings << "[CONFIG] Ignoring invalid '#{full}': expected a configuration section (Hash), got #{val.class}."
            layer.delete(key)
          elsif val.is_a?(Hash) && explicit_spec && explicit_spec[:type] != :hash
            # :hash-typed leaves (llm.headers) legitimately hold a Hash, and
            # default-inferred types (lsp.servers.*) are not schema authority:
            # the #772 Hash-plant guard applies only to explicitly spec'd
            # scalar/array leaves, while inferred specs still validate scalars.
            warnings << "[CONFIG] Ignoring invalid '#{full}': expected a #{explicit_spec[:type]} value, got a Hash; " \
                        "using the configured default instead."
            layer.delete(key)
          elsif val.is_a?(Hash)
            sanitize_file_layer!(val, warnings, section, full, root_schema)
          elsif spec && spec[:type] == :enum && val.is_a?(String) &&
                (normalized_enum = Rubik::Config::ToolCallId.trim_unicode_whitespace(val)&.downcase) &&
                spec[:allowed].include?(normalized_enum)
            # Issue #997: validate_value! accepts NBSP-padded enum values,
            # so a padded file-layer value would survive verbatim and
            # never match the canonical spelling downstream. Normalize
            # in place when the trimmed/downcased form is allowed; other
            # values fall through to the warning+delete branch below.
            layer[key] = normalized_enum
          elsif spec && !Schema.validate_value!(full, val, strict: false, spec: spec)
            warnings << "[CONFIG] Ignoring invalid value '#{full}=#{val.inspect}'; using the configured default instead."
            layer.delete(key)
          end
        end
        layer
      end
    end
  end
end
