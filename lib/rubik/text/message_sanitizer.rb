# frozen_string_literal: true

require_relative "../log"
require_relative "../platform"
require_relative "../redactor"
require_relative "../tool_call_id"
require_relative "conversation_rows"
require_relative "content_blocks"
require_relative "message_shapes"

module Rubik
  module Text
    # Normalizes internal message histories into provider-safe shapes
    # (Plan 61 D-6): strict endpoints reject consecutive same-role turns
    # from compaction summaries, notifications, and restored sessions.
    # Rules: consecutive plain same-role messages fold together (blank-line
    # join); an assistant message carrying tool_calls always starts a new
    # unit (pairs with following role:"tool" results); role:"tool" messages
    # are never merged (each carries its own tool_call_id, emitted 1:1).
    # Duplicate pairing repair: a tool_call_id already producing a tool row
    # (or sitting in an assistant tool_calls list) is dropped on second
    # sighting — strict gateways reject duplicate function_call_outputs.
    # First occurrence wins; repair runs on every normalize pass.
    module MessageSanitizer
      # Issue #634: a rejected message used to be logged with msg.inspect,
      # dumping full prompts and tool arguments into debug logs. Only a short
      # bounded preview is emitted now.
      REJECTED_PREVIEW_CHARS = 80

      module_function

      def normalize(messages)
        merged = []
        run_acc = nil
        seen_output_ids = {}
        seen_call_ids = {}
        active_tool_block = nil
        MessageShapes.history_rows(messages).each do |msg|
          unless ConversationRows.row?(msg)
            Rubik::Platform.debug_warn(rejection_detail(msg))
            next
          end

          role = ConversationRows.role_of(msg)
          if role == "tool"
            # Per-spelling fallthrough in formatter order (tool_call_id ->
            # call_id -> id): dual-twin rows (blank symbol spelling shadowing
            # a real string twin) and id-only rows must dedupe on the id the
            # formatters resolve downstream.
            output_id = extract_call_id(msg)
            # Issue #1296: drop orphan tool results before updating seen_output_ids
            # so an orphan never shadows a valid later pair sharing the same id.
            next unless tool_result_matches_block?(active_tool_block, output_id)
            next if seen_output?(seen_output_ids, output_id)
          end

          # A repeated tool_calls entry (same id twice in one list, or the
          # same id claimed by a later assistant row) would pair with two
          # outputs downstream — keep only the first claim. Junk shapes
          # (issue #938: a non-Array value or non-Hash entries) are dropped
          # here too so formatters never see them.
          unless extract_tool_calls(msg).nil?
            msg = dedupe_tool_calls(msg, seen_call_ids)
            if msg.nil?
              active_tool_block = nil
              next
            end
          end

          kept_tcs = MessageShapes.history_tool_calls(extract_tool_calls(msg))
          if role == "assistant" && !kept_tcs.empty?
            active_tool_block = build_active_tool_block(kept_tcs)
          elsif role != "tool"
            active_tool_block = nil
          end

          prev = merged.last
          if mergeable?(prev, role, msg)
            run_acc ||= build_run_acc(prev)
            merge_into!(prev, msg, run_acc)
          else
            finalize_run!(prev, run_acc) if run_acc
            run_acc = nil
            merged << msg.dup
          end
        end
        finalize_run!(merged.last, run_acc) if run_acc
        merged
      end

      def build_active_tool_block(tool_calls)
        ids = {}
        has_idless = false
        tool_calls.each do |tc|
          id = extract_call_id(tc)
          if id
            ids[id] = true
          else
            has_idless = true
          end
        end
        { ids: ids, has_idless: has_idless }
      end

      def tool_result_matches_block?(active_block, output_id)
        return false if active_block.nil?
        return true if output_id.nil? || active_block[:has_idless]

        active_block[:ids].key?(output_id)
      end

      # Records + reports whether +id+ already produced a tool row. Nil/empty
      # ids never dedupe: a result without an id cannot be a duplicate of
      # another, and dropping it would silently lose a tool outcome.
      def seen_output?(seen, id)
        key = Rubik::ToolCallId.present(id)
        return false if key.nil?
        return true if seen.key?(key)

        seen[key] = true
        false
      end

      # Returns a shallow copy of +msg+ without tool_calls entries whose id
      # was already claimed by an earlier row (or an earlier entry in the
      # same list); the first claim wins. Junk entries (non-Hash) and
      # non-Array tool_calls values are dropped the same way (issue #938).
      # Returns nil when no call survives AND the row carries no other
      # content — an assistant row reduced to empty shells is dropped
      # entirely rather than sent. Rows that still carry content or
      # restorable reasoning blocks survive with only the junk tool_calls
      # removed.
      def dedupe_tool_calls(msg, seen)
        raw = extract_tool_calls(msg)
        tcs = MessageShapes.history_tool_calls(raw)
        kept = tcs.each_with_object([]) do |tc, out|
          id = extract_call_id(tc)
          next if id && !id.empty? && seen.key?(id)

          seen[id] = true if id && !id.empty?
          out << tc
        end
        return msg if raw.is_a?(Array) && kept.size == raw.size

        copy = msg.dup
        tc_key = ConversationRows.resolve_key(copy, :tool_calls)
        if kept.empty?
          content = ConversationRows.content_of(copy)
          if ContentBlocks.empty?(content) || (content.is_a?(String) && content.strip.empty?)
            reasoning = MessageShapes.restorable_reasoning_blocks(copy[:reasoning_blocks] || copy["reasoning_blocks"])
            return nil if reasoning.empty?
          end

          copy.delete(tc_key)
        else
          copy[tc_key] = kept
        end
        copy
      end

      def extract_tool_calls(msg)
        msg[:tool_calls] || msg["tool_calls"]
      end

      def extract_call_id(item)
        return nil unless item.is_a?(Hash)

        Rubik::ToolCallId.present(item[:tool_call_id]) || Rubik::ToolCallId.present(item["tool_call_id"]) ||
          Rubik::ToolCallId.present(item[:call_id]) || Rubik::ToolCallId.present(item["call_id"]) ||
          Rubik::ToolCallId.present(item[:id]) || Rubik::ToolCallId.present(item["id"])
      end

      def mergeable?(prev, role, msg)
        return false if prev.nil? || prev.empty?
        return false if ConversationRows.role_of(prev) != role
        return false if role == "tool" || role.empty?

        # An assistant message carrying tool_calls always opens a fresh
        # atomic unit — folding it into the previous turn would break the
        # tool_calls → tool results pairing.
        current_tcs = msg[:tool_calls] || msg["tool_calls"]
        return false if role == "assistant" && current_tcs.is_a?(Array) && !current_tcs.empty?

        true
      end

      def build_run_acc(prev)
        content_key = ConversationRows.content_key_of(prev)
        first = prev[content_key]
        if first.is_a?(Array)
          { content_key: content_key, mode: :blocks, buf: ContentBlocks.to_blocks(first), tc_key: nil, tc_buf: nil }
        else
          first_str = first.to_s
          buf = first_str.strip.empty? ? [] : [first_str]
          { content_key: content_key, mode: :string, buf: buf, tc_key: nil, tc_buf: nil }
        end
      end

      def finalize_run!(prev, acc)
        return unless prev && acc

        prev[acc[:content_key]] = acc[:mode] == :blocks ? acc[:buf] : acc[:buf].join("\n\n")
        prev[acc[:tc_key]] = acc[:tc_buf] if acc[:tc_buf]
      end

      def merge_into!(prev, msg, acc = nil)
        if acc
          append_content!(acc, ConversationRows.content_of(msg))
          tcs = msg[:tool_calls] || msg["tool_calls"]
          return if tcs.nil? || (tcs.is_a?(Array) && tcs.empty?)

          unless acc[:tc_buf]
            acc[:tc_key] = ConversationRows.resolve_key(prev, :tool_calls)
            acc[:tc_buf] = Array(prev[acc[:tc_key]] || []).dup
          end
          acc[:tc_buf].concat(Array(tcs))
          return
        end

        content_key = ConversationRows.content_key_of(prev)
        prev[content_key] = join_content(prev[content_key], ConversationRows.content_of(msg))

        tcs = msg[:tool_calls] || msg["tool_calls"]
        return if tcs.nil? || (tcs.is_a?(Array) && tcs.empty?)

        tc_key = ConversationRows.resolve_key(prev, :tool_calls)
        prev[tc_key] = Array(prev[tc_key] || []) + Array(tcs)
      rescue StandardError => e
        # Warn once per process: normalize runs on every provider call, so an
        # unguarded warn would spam one line per message for a poisoned history.
        unless @merge_failure_warned
          @merge_failure_warned = true
          Rubik::Log.warn(:llm, "message merge failed (#{e.class}: #{e.message}); tool_calls/content may be dropped")
        end
        nil
      end

      def append_content!(acc, second)
        if acc[:mode] == :blocks
          acc[:buf].concat(ContentBlocks.to_blocks(second))
        elsif second.is_a?(Array)
          acc[:mode] = :blocks
          acc[:buf] = ContentBlocks.to_blocks(acc[:buf].join("\n\n"))
          acc[:buf].concat(ContentBlocks.to_blocks(second))
        else
          second_str = second.to_s
          acc[:buf] << second_str unless second_str.strip.empty?
        end
      end

      def rejection_detail(msg)
        preview = begin
          text = Rubik::Redactor.redact(msg.inspect)
          # A custom inspect can embed newlines/ANSI; do not let it forge a
          # log line through the debug warning below.
          text = text.gsub(/[[:cntrl:]]/, "?")
          text.length > REJECTED_PREVIEW_CHARS ? "#{text[0, REJECTED_PREVIEW_CHARS]}…" : text
        rescue StandardError
          "<inspect failed>"
        end
        "MessageSanitizer: dropping non-hash message (class=#{msg.class}) #{preview}"
      end

      # Issue #889: block arrays concatenate and never take to_s (which
      # would corrupt them into a Ruby inspect string); String+String
      # keeps the historical blank-line join byte-identical.
      def join_content(first, second)
        return ContentBlocks.to_blocks(first) + ContentBlocks.to_blocks(second) if first.is_a?(Array) || second.is_a?(Array)

        first_str = first.to_s
        second_str = second.to_s
        return second_str if first_str.strip.empty?
        return first_str if second_str.strip.empty?

        "#{first_str}\n\n#{second_str}"
      end
    end
  end
end
