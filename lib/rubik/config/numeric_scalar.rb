# frozen_string_literal: true

module Rubik
  class Config
    # One strict grammar shared by the scalar parser and Schema.coerce:
    # anchored end-to-end so an embedded newline cannot slip through.
    NUMERIC_SCALAR_RE = /\A[+-]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][+-]?\d+)?\z/

    module NumericScalar
      module_function

      # A plain integer stays exact and a decimal stays a Float. An exponent
      # spelling becomes an Integer only when its exact value is one; a
      # non-finite value returns nil so the caller keeps the String.
      def parse_numeric(trimmed)
        return nil unless NUMERIC_SCALAR_RE.match?(trimmed)
        return trimmed.to_i unless trimmed.match?(/[eE.]/)

        value = trimmed.to_f
        return nil unless value.finite?
        return value unless trimmed.match?(/[eE]/)

        exact = exact_exponent_value(trimmed)
        exact&.denominator == 1 && exact.abs <= 2**53 ? exact.to_i : value
      end

      # "2.e3" lacks the fraction digit Rational expects, so the dot is completed.
      def exact_exponent_value(trimmed)
        Rational(trimmed.gsub(/\.([eE])/, ".0\\1"))
      rescue ArgumentError
        nil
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
