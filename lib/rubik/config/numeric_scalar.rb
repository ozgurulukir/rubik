# frozen_string_literal: true

module Rubik
  class Config
    # Issue #1011: one strict numeric grammar shared by the scalar parser
    # (Config#parse_scalar_value) and Schema.coerce. Sign, decimal point and
    # exponent are optional; at least one digit is required in both the
    # significand and the exponent ("1e" / "1e+" stay Strings). Anchored with
    # \A/\z — never ^/$, which would accept an embedded newline.
    NUMERIC_SCALAR_RE = /\A[+-]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][+-]?\d+)?\z/

    module NumericScalar
      module_function

      # Exponent/decimal spellings are Floats; plain signed integers stay
      # Integers (so budgets/max-steps never become 1000.0).
      # Issue #1011: one strict grammar for all common numeric spellings —
      # signed integers ("+7"), decimals (".5", "2."), scientific notation
      # ("1e3", "-2.5E-4"). Non-numeric input returns nil so the caller keeps
      # the ORIGINAL String (typed keys still fail loudly in validation).
      def parse_numeric(trimmed)
        return nil unless NUMERIC_SCALAR_RE.match?(trimmed)
        return trimmed.to_f if trimmed.match?(/[eE]/) || trimmed.include?(".")

        trimmed.to_i
      end

      # Bracket/brace-shaped scalars are parsed by the YAML collection leaf;
      # malformed collections return nil and the caller keeps the raw String.
      def parse_collection(trimmed)
        return nil unless (trimmed.start_with?("[") && trimmed.end_with?("]")) ||
                          (trimmed.start_with?("{") && trimmed.end_with?("}"))

        Rubik::Config::YamlScalar.parse_collection(trimmed)
      end
    end
  end
end
