# frozen_string_literal: true

require_relative "../text/token_estimator"
require_relative "../text/conversation_rows"

module Rubik
  module LLM
    # Plan 61 D-12: token-aware rolling window for the long-lived REPL
    # conversation history. Shared by Session::Manager and Prompt::ContextCompactor.
    module HistoryWindow
      # Single source of truth for the live conversation window cap
      # (TurnRecorder and Session::Manager both use it).
      DEFAULT_MAX_CONVERSATION_ENTRIES = 40

      module_function

      # Drops the oldest entries until the estimate fits the ceiling;
      # max_entries is an absolute cap; the most recent min_entries messages
      # always survive. The window is guaranteed to open with a user turn —
      # strict providers (Anthropic) require it.
      def trim_history_to_budget(history, ceiling:, max_entries: nil, min_entries: 4)
        return history if history.nil? || history.empty?

        trimmed = history
        trimmed = trimmed.last(max_entries) if max_entries&.positive? && trimmed.size > max_entries

        limit = ceiling&.positive? ? ceiling : nil
        trimmed = trimmed.last(trimmed.size - 1) while limit && trimmed.size > min_entries && Rubik::Text::TokenEstimator.estimate_history(trimmed) > limit

        trimmed = trimmed.last(trimmed.size - 1) while trimmed.size > 1 && Text::ConversationRows.role_of(trimmed.first) != "user"
        trimmed
      end
    end
  end
end
