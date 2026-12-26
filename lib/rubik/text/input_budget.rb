# frozen_string_literal: true

module Rubik
  module Text
    module InputBudget
      DEFAULT_SAFETY_MARGIN_TOKENS = 1_024
      DEFAULT_MAX_OUTPUT_TOKENS = 4_096
      DEFAULT_RESERVED_TOKENS = 0
      MIN_INPUT_CEILING = 1_024

      module_function

      # Ceiling precedence is config > per-call > default; the hard context_limit is never configurable.
      # The MIN_INPUT_CEILING floor keeps the budget positive and may exceed a very small hard limit.
      def effective_input_ceiling(
        context_limit:, max_output_tokens: DEFAULT_MAX_OUTPUT_TOKENS,
        safety_margin: DEFAULT_SAFETY_MARGIN_TOKENS, reserved_tokens: DEFAULT_RESERVED_TOKENS
      )
        [MIN_INPUT_CEILING, context_limit.to_i - max_output_tokens.to_i - safety_margin.to_i - reserved_tokens.to_i].max
      end
    end
  end
end
