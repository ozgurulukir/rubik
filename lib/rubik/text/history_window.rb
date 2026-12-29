# frozen_string_literal: true

require_relative "../tool_call_id"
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
      INTERRUPTED_TOOL_RESULT_CONTENT = "Tool call was interrupted before completion; no result was recorded."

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

      # Canonical tool-call id extraction in formatter precedence order
      # (tool_call_id -> call_id -> id, symbol then string). Shared by
      # MessageSanitizer and tool-unit completion so every layer resolves
      # the exact same identity the formatters emit.
      def extract_call_id(item)
        return nil unless item.is_a?(Hash)

        Rubik::ToolCallId.present(item[:tool_call_id]) || Rubik::ToolCallId.present(item["tool_call_id"]) ||
          Rubik::ToolCallId.present(item[:call_id]) || Rubik::ToolCallId.present(item["call_id"]) ||
          Rubik::ToolCallId.present(item[:id]) || Rubik::ToolCallId.present(item["id"])
      end

      def tool_name_of(tool_call)
        return "" unless tool_call.is_a?(Hash)

        (tool_call["tool"] || tool_call[:tool] || tool_call["name"] || tool_call[:name]).to_s
      end

      # Builds ordered pairing slots for one assistant(tool_calls) message.
      # Explicit ids match by value; nil/blank ids stay nil so id-less rows
      # pair FIFO, mirroring BaseFormatter::CollisionIds#resolve_tool_result_id.
      def build_tool_slots(tool_calls, dedupe_ids: false)
        seen = {}
        Array(tool_calls).each_with_object([]) do |tc, slots|
          id = extract_call_id(tc)
          if dedupe_ids && id
            next if seen.key?(id)

            seen[id] = true
          end
          slots << { id: id, tool_name: tool_name_of(tc) }
        end
      end

      # Consumes and returns the matching slot for +output_id+, or nil when
      # the tool row is orphaned or duplicates an already-answered call.
      def consume_tool_slot!(slots, output_id)
        return nil if slots.nil? || slots.empty?
        return slots.shift if output_id.nil?

        idx = slots.index { |slot| slot[:id] == output_id }
        idx ? slots.delete_at(idx) : nil
      end

      def interrupted_tool_result(slot)
        row = {
          role: "tool",
          tool_name: slot[:tool_name].to_s,
          status: :error,
          content: INTERRUPTED_TOOL_RESULT_CONTENT
        }
        row[:tool_call_id] = slot[:id] if slot[:id]
        row
      end

      # Completes an atomic (assistant[tool_calls] + tool...) unit without
      # mutating its inputs: drops unmatched/duplicate tool rows and appends
      # deterministic interrupted tool results for any unanswered calls.
      def complete_tool_unit(unit)
        return unit if unit.nil? || unit.empty?

        head = unit.first
        return unit unless ConversationRows.row?(head) && ConversationRows.role_of(head) == "assistant"

        tcs = MessageShapes.history_tool_calls(head[:tool_calls] || head["tool_calls"])
        return unit if tcs.empty?

        slots = build_tool_slots(tcs, dedupe_ids: true)
        completed = [head]
        unit[1..].each do |row|
          next unless ConversationRows.row?(row) && TOOL_ROLES.include?(ConversationRows.role_of(row))
          next unless consume_tool_slot!(slots, extract_call_id(row))

          completed << row
        end
        slots.each { |slot| completed << interrupted_tool_result(slot) }
        completed
      end
    end
  end
end
