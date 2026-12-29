# frozen_string_literal: true

require_relative "token_estimator"
require_relative "conversation_rows"
require_relative "message_shapes"

module Rubik
  module Text
    # Plan 61 D-12: token-aware rolling window for the long-lived REPL
    # conversation history. Shared by Session::Manager and Prompt::ContextCompactor.
    module HistoryWindow
      # Single source of truth for the live conversation window cap
      # (TurnRecorder and Session::Manager both use it).
      DEFAULT_MAX_CONVERSATION_ENTRIES = 40
      TOOL_ROLES = ["tool", "tool_result"].freeze

      module_function

      # Drops the oldest whole atomic units until the estimate fits the ceiling;
      # max_entries is an absolute cap; the most recent min_entries messages
      # always survive when unit boundaries allow. The window opens with a user
      # turn whenever possible and never leaves an orphan tool row at the head.
      def trim_history_to_budget(history, ceiling:, max_entries: nil, min_entries: 4)
        return history if history.nil? || history.empty?

        limit = ceiling&.positive? ? ceiling : nil
        over_cap = max_entries&.positive? && history.size > max_entries
        over_budget = limit && history.size > min_entries && TokenEstimator.estimate_history(history) > limit
        starts_non_user = ConversationRows.role_of(history.first) != "user"
        return history unless over_cap || over_budget || starts_non_user

        units = group_atomic_units(history)
        msg_count = history.size

        msg_count -= units.shift.size while max_entries&.positive? && msg_count > max_entries && units.size > 1

        while limit && msg_count > min_entries && units.size > 1 && TokenEstimator.estimate_history(units.flatten(1)) > limit
          break if msg_count - units.first.size < min_entries

          msg_count -= units.shift.size
        end

        until units.empty?
          first_role = ConversationRows.role_of(units.first.first)
          break if first_role == "user"
          break if units.size == 1 && !TOOL_ROLES.include?(first_role)

          msg_count -= units.shift.size
        end

        units.flatten(1)
      end

      # Groups each assistant(tool_calls) message together with its immediately
      # following tool/tool_result rows into one atomic unit so truncation and
      # compaction never leave orphaned tool outputs behind.
      def group_atomic_units(history)
        units = []
        i = 0
        while i < history.size
          msg = history[i]
          unless ConversationRows.row?(msg)
            units << [msg]
            i += 1
            next
          end

          role = ConversationRows.role_of(msg)
          tool_calls = MessageShapes.history_tool_calls(msg[:tool_calls] || msg["tool_calls"])

          if role == "assistant" && !tool_calls.empty?
            unit = [msg]
            j = i + 1
            while j < history.size
              next_role = ConversationRows.role_of(history[j])
              break unless TOOL_ROLES.include?(next_role)

              unit << history[j]
              j += 1
            end
            units << unit
            i = j
          else
            units << [msg]
            i += 1
          end
        end
        units
      end
    end
  end
end
