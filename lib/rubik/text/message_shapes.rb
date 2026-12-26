# frozen_string_literal: true

require_relative "../log"
require_relative "../tool_call_id"

module Rubik
  module Text
    # Pure message-shape helpers shared by the formatters, the message
    # sanitizer, the provider base, and conversation-row restoration
    # (issue #950): history-row unwrapping, tool-call/tool-definition
    # filtering, and reasoning-block replay validity. Kept free of the
    # monolithic formatter so light consumers need not load every dialect.
    module MessageShapes
      module_function

      # Canonical replay-validity rule for Anthropic reasoning blocks
      # (issue #888): a block is replayable iff it is a Hash typed
      # "thinking" with a non-empty signature, or "redacted_thinking"
      # with non-empty data (string or symbol keys). The Anthropic
      # replay gate and formatter extraction share this rule so a
      # malformed row cannot pass one layer and earn a permanent
      # provider 400 at the next; session-restore sanitizing uses the
      # wider restorable_reasoning_blocks union below (issue #919).
      def valid_reasoning_blocks(blocks)
        return [] unless blocks.is_a?(Array)

        blocks.select { |block| valid_reasoning_block?(block) }
      end

      def valid_reasoning_block?(block)
        return false unless block.is_a?(Hash)

        key = case (block["type"] || block[:type]).to_s
              when "thinking" then "signature"
              when "redacted_thinking" then "data"
              else return false
              end
        [block[key], block[key.to_sym]].any? { |value| !value.nil? && !value.to_s.empty? }
      end

      # History rows may arrive as nil, one Hash row, an Array, or any other
      # Enumerable (issue #938): a non-Array top-level history must not crash
      # the formatters (`NoMethodError: undefined method 'each'`), a bare Hash
      # row is a one-row history rather than a Hash swept into key/value
      # pairs, and an Enumerator/Set history still works as it did before.
      def history_rows(messages)
        return [] if messages.nil?
        return [messages] if messages.is_a?(Hash)
        return messages if messages.is_a?(Array)

        messages.is_a?(Enumerable) ? messages.to_a : []
      end

      # Only Hash entries are valid tool calls (issue #938): a junk entry
      # (String, nil) crashes the tool/args lookups with TypeError, and a
      # non-Array tool_calls value is likewise junk. Dropping both here
      # lets every dialect degrade to content-only instead of emitting an
      # empty `tool_calls: []` shell.
      def valid_tool_calls(tool_calls)
        tool_calls.is_a?(Array) ? tool_calls.grep(Hash) : []
      end

      # Post-parse/history validity (issue #969): a Hash entry counts as a
      # call only when it carries a non-blank identity or name (either key
      # spelling). Malformed-inside shells ([{}], args-only Hashes) drop
      # here instead of rendering empty bullets, charging tokens, gluing
      # atomic units, or emitting nil-name wire calls. This predicate is
      # deliberately NOT folded into valid_tool_calls: that funnel also
      # serves wire parsing, where legitimate shapes carry no top-level
      # identity/name yet — Ollama batch entries nest the name under
      # function.name, and OpenAI stream continuations may carry only an
      # index/arguments fragment the assembler completes later. History
      # and Response-boundary consumers narrow locally through here;
      # wire sites keep valid_tool_calls.
      #
      # Issue #975 decision: the identity spellings probed here mirror
      # extract_call_id (formatter + sanitizer dedupe + seeded-seen), so
      # a tool_call_id/call_id-only entry counts as tool-bearing exactly
      # like an id-only entry. Dropping it instead manufactured orphan
      # tool results (the following role:"tool" row survived pairing
      # with a call that was never emitted). The any-of predicate is
      # deliberately kept for id-only entries too (issue #965
      # exemplars): narrowing to name-required would widen orphan
      # generation to every id-only restored entry. Nameless identified
      # entries therefore still emit a nil-name wire call at the
      # formatters — the pre-existing id-only behavior, unchanged in
      # kind by this widening.
      def history_tool_calls(tool_calls)
        valid_tool_calls(tool_calls).select { |tc| history_call?(tc) }
      end

      def history_call?(call)
        return false unless call.is_a?(Hash)

        ["id", "tool_call_id", "call_id", "tool", "name"].any? do |key|
          !ToolCallId.present(call[key]).nil? || !ToolCallId.present(call[key.to_sym]).nil?
        end
      end

      # Tool definitions may be nil, a single Hash tool, or an Array with
      # junk entries (issue #938 follow-up): non-Hash entries crash the
      # per-dialect `tool.key?` probes, so drop them with a warn.
      def tool_definitions(tools)
        list = tools.is_a?(Hash) ? [tools] : Array(tools)
        list.select do |tool|
          next true if tool.is_a?(Hash)

          Rubik::Log.warn(:llm, "dropping non-hash tool definition (class=#{tool.class})")
          false
        end
      end

      # Restore-validity union (issue #909): Responses reasoning items
      # survive dialogue/session sanitizing alongside Anthropic thinking
      # blocks. Each formatter still narrows to its own dialect on replay
      # (ResponsesFormatter whitelists type "reasoning"; Anthropic
      # extraction uses valid_reasoning_blocks), so accepting the union
      # here cannot leak one dialect's item into the other's request.
      def restorable_reasoning_blocks(blocks)
        return [] unless blocks.is_a?(Array)

        blocks.select { |block| valid_reasoning_block?(block) || valid_responses_reasoning_block?(block) }
      end

      def valid_responses_reasoning_block?(block)
        return false unless block.is_a?(Hash)
        return false unless (block["type"] || block[:type]).to_s == "reasoning"

        ["id", "encrypted_content", "summary"].any? do |key|
          value = block[key] || block[key.to_sym]
          !value.nil? && !(value.respond_to?(:empty?) && value.empty?)
        end
      end
    end
  end
end
