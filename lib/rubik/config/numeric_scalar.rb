# frozen_string_literal: true

module Rubik
  class Config
    # One strict grammar shared by the scalar parser and Schema.coerce:
    # anchored end-to-end so an embedded newline cannot slip through.
    NUMERIC_SCALAR_RE = /\A[+-]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][+-]?\d+)?\z/

    module NumericScalar
      module_function

      # Only exactly representable integral exponents normalize to Integer;
      # non-finite and non-numeric spellings return nil so callers keep the String.
      def parse_numeric(trimmed)
        return nil unless NUMERIC_SCALAR_RE.match?(trimmed)

        value = trimmed.to_f
        return nil unless value.finite?
        return value.to_i if trimmed.match?(/[eE]/) && value == value.to_i && value.abs <= 2**53
        return value if trimmed.match?(/[eE]/) || trimmed.include?(".")

        trimmed.to_i
      end

      # Collections delegate to the YAML leaf; malformed shapes keep the String.
      def parse_collection(trimmed)
        return nil unless (trimmed.start_with?("[") && trimmed.end_with?("]")) ||
                          (trimmed.start_with?("{") && trimmed.end_with?("}"))

        Rubik::Config::YamlScalar.parse_collection(trimmed)
      end
    end
  end
end
