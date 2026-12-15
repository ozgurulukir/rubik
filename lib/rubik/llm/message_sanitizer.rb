# frozen_string_literal: true

require_relative "../prompt/conversation_rows"
require_relative "../security/redactor"
require_relative "content_blocks"
require_relative "formatter"
require_relative "tool_call_id"

module Rubik
  module LLM
    # Normalizes internal message histories into provider-safe shapes
    # (Plan 61 D-6). Strict endpoints (Anthropic Messages API, some
    # OpenAI-compatible gateways) reject histories with consecutive
    # same-role turns — which this runtime can produce through compaction
    # summaries, notification messages and restored sessions.
    #
    # Rules:
    # * Consecutive plain same-role messages are folded together with a
    #   blank-line join (user+user, assistant+assistant, system+system).
    # * An assistant message carrying tool_calls always starts a new unit
    #   (it pairs with the following role:"tool" results).
    # * role:"tool" messages are never merged — each carries its own
    #   tool_call_id; formatters emit them 1:1 (OpenAI/Anthropic alike).
    # * Duplicate pairing repair: a tool_call_id that already produced a
    #   role:"tool" row (or already sits in an assistant tool_calls list)
    #   is dropped on the second sighting — strict Responses-style gateways
    #   reject "Duplicate function_call_output for call_id ..." otherwise.
    #   First occurrence wins; repair runs on every normalize pass until the
    #   persisted history is rewritten clean.
    module MessageSanitizer
      # Issue #634: a rejected message used to be logged with msg.inspect,
      # dumping full prompts and tool arguments into debug logs. Only a short
      # bounded preview is emitted now.
      REJECTED_PREVIEW_CHARS = 80

      module_function

      def normalize(messages)
        merged = []
        seen_output_ids = {}
        seen_call_ids = {}
        BaseFormatter.history_rows(messages).each do |msg|
          unless Prompt::ConversationRows.row?(msg)
            Rubik::Platform.debug_warn(rejection_detail(msg))
            next
          end

          role = Prompt::ConversationRows.role_of(msg)
          # Duplicate pairing repair (see module docs): a second tool row
          # for an already-answered call_id would reach the wire as a
          # duplicate function_call_output and 400 the whole request.
          if role == "tool"
            # Per-spelling fallthrough in formatter order (tool_call_id ->
            # call_id -> id): dual-twin rows (blank symbol spelling shadowing
            # a real string twin) and id-only rows must dedupe on the id the
            # formatters resolve downstream.
            output_id = ToolCallId.present(msg[:tool_call_id]) || ToolCallId.present(msg["tool_call_id"]) ||
                        ToolCallId.present(msg[:call_id]) || ToolCallId.present(msg["call_id"]) ||
                        ToolCallId.present(msg[:id]) || ToolCallId.present(msg["id"])
            next if seen_output?(seen_output_ids, output_id)
          end

          # A repeated tool_calls entry (same id twice in one list, or the
          # same id claimed by a later assistant row) would pair with two
          # outputs downstream — keep only the first claim. Junk shapes
          # (issue #938: a non-Array value or non-Hash entries) are dropped
          # here too so formatters never see them.
          unless extract_tool_calls(msg).nil?
            msg = dedupe_tool_calls(msg, seen_call_ids)
            next if msg.nil?
          end

          prev = merged.last
          if mergeable?(prev, role, msg)
            merge_into!(prev, msg)
          else
            merged << msg.dup
          end
        end
        merged
      end

      # Records + reports whether +id+ already produced a tool row. Nil/empty
      # ids never dedupe: a result without an id cannot be a duplicate of
      # another, and dropping it would silently lose a tool outcome.
      def seen_output?(seen, id)
        key = ToolCallId.present(id)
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
        tcs = BaseFormatter.valid_tool_calls(raw)
        kept = tcs.each_with_object([]) do |tc, out|
          id = extract_call_id(tc)
          next if id && !id.empty? && seen.key?(id)

          seen[id] = true if id && !id.empty?
          out << tc
        end
        return msg if raw.is_a?(Array) && kept.size == raw.size

        copy = msg.dup
        tc_key = Prompt::ConversationRows.resolve_key(copy, :tool_calls)
        if kept.empty?
          content = Prompt::ConversationRows.content_of(copy)
          if ContentBlocks.empty?(content) || (content.is_a?(String) && content.strip.empty?)
            reasoning = BaseFormatter.restorable_reasoning_blocks(copy[:reasoning_blocks] || copy["reasoning_blocks"])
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

        ToolCallId.present(item[:tool_call_id]) || ToolCallId.present(item["tool_call_id"]) ||
          ToolCallId.present(item[:call_id]) || ToolCallId.present(item["call_id"]) ||
          ToolCallId.present(item[:id]) || ToolCallId.present(item["id"])
      end

      def mergeable?(prev, role, msg)
        return false if prev.nil? || prev.empty?
        return false if Prompt::ConversationRows.role_of(prev) != role
        return false if role == "tool" || role.empty?

        # An assistant message carrying tool_calls always opens a fresh
        # atomic unit — folding it into the previous turn would break the
        # tool_calls → tool results pairing.
        current_tcs = msg[:tool_calls] || msg["tool_calls"]
        return false if role == "assistant" && current_tcs.is_a?(Array) && !current_tcs.empty?

        true
      end

      def merge_into!(prev, msg)
        content_key = Prompt::ConversationRows.content_key_of(prev)
        prev[content_key] = join_content(prev[content_key], Prompt::ConversationRows.content_of(msg))

        tcs = msg[:tool_calls] || msg["tool_calls"]
        return if tcs.nil? || (tcs.is_a?(Array) && tcs.empty?)

        tc_key = Prompt::ConversationRows.resolve_key(prev, :tool_calls)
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

      def rejection_detail(msg)
        preview = begin
          text = Rubik::Security::Redactor.redact(msg.inspect)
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
