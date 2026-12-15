# frozen_string_literal: true

require "json"
require_relative "../platform"
require_relative "content_blocks"
require_relative "formatter/collision_ids"
require_relative "in_band_error"
require_relative "tool_call_id"

module Rubik
  module LLM
    class BaseFormatter
      include CollisionIds

      def self.format_messages(messages)
        new.format_messages(messages)
      end

      def self.format_tools(tools)
        new.format_tools(tools)
      end

      # Parse one streaming event into a `Chunk`. The `event` argument is the
      # `{ type:, data: }` Hash produced by `SSEParser` (SSE providers) or
      # `{ raw: <json-string> }` (NDJSON providers). Returns nil to indicate
      # the event should be skipped (e.g. ping, malformed JSON, comment).
      def self.parse_stream_event(event)
        new.parse_stream_event(event)
      end

      # +capabilities+ is the per-request resolved LLM::Capabilities
      # (issue #886); dialects that need no capability input ignore it.
      def format_messages(messages, capabilities: nil) # rubocop:disable Lint/UnusedMethodArgument -- shared formatter interface
        messages
      end

      def format_tools(tools)
        tools
      end

      # Default: no streaming. Subclasses override.
      def parse_stream_event(_event)
        nil
      end

      # Extract the provider's message from an in-band error payload. Some
      # gateways report failures inside an HTTP 200 body as
      # {"error": "<string>"} or {"error": {"message": "..."}}; both the
      # streaming formatters and the batch providers share this extraction
      # so the two paths surface the same text (issue #744).
      def self.in_band_error_message(error, fallback:)
        message = if error.is_a?(Hash)
                    error["message"] || error[:message] || error.to_s
                  else
                    error.to_s
                  end
        message.to_s.empty? ? fallback : message.to_s
      end

      # In-band errors carry their own severity in status/code/type fields
      # (#910). Shared so every dialect's raise site decides transient vs
      # permanent the same way and failover can switch on a 200-body outage.
      def self.in_band_error_transient?(error)
        Rubik::LLM::InBandError.transient?(error)
      end

      # Canonical replay-validity rule for Anthropic reasoning blocks
      # (issue #888): a block is replayable iff it is a Hash typed
      # "thinking" with a non-empty signature, or "redacted_thinking"
      # with non-empty data (string or symbol keys). The Anthropic
      # replay gate and formatter extraction share this rule so a
      # malformed row cannot pass one layer and earn a permanent
      # provider 400 at the next; session-restore sanitizing uses the
      # wider restorable_reasoning_blocks union below (issue #919).
      def self.valid_reasoning_blocks(blocks)
        return [] unless blocks.is_a?(Array)

        blocks.select { |block| valid_reasoning_block?(block) }
      end

      def self.valid_reasoning_block?(block)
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
      def self.history_rows(messages)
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
      def self.valid_tool_calls(tool_calls)
        tool_calls.is_a?(Array) ? tool_calls.grep(Hash) : []
      end

      # Tool definitions may be nil, a single Hash tool, or an Array with
      # junk entries (issue #938 follow-up): non-Hash entries crash the
      # per-dialect `tool.key?` probes, so drop them with a warn.
      def self.tool_definitions(tools)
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
      def self.restorable_reasoning_blocks(blocks)
        return [] unless blocks.is_a?(Array)

        blocks.select { |block| valid_reasoning_block?(block) || valid_responses_reasoning_block?(block) }
      end

      def self.valid_responses_reasoning_block?(block)
        return false unless block.is_a?(Hash)
        return false unless (block["type"] || block[:type]).to_s == "reasoning"

        ["id", "encrypted_content", "summary"].any? do |key|
          value = block[key] || block[key.to_sym]
          !value.nil? && !(value.respond_to?(:empty?) && value.empty?)
        end
      end

      protected

      def extract_role(message)
        (message[:role] || message["role"]).to_s
      end

      def extract_content(message)
        message[:content] || message["content"] || ""
      end

      def extract_tool_calls(message)
        message[:tool_calls] || message["tool_calls"]
      end

      def history_rows(messages)
        BaseFormatter.history_rows(messages)
      end

      def valid_tool_calls(tool_calls)
        BaseFormatter.valid_tool_calls(tool_calls)
      end

      def tool_definitions(tools)
        BaseFormatter.tool_definitions(tools)
      end

      # Verbatim reasoning blocks for replay (issue #888), string-keyed for
      # the wire. Only emitted when the resolved profile sets
      # replay_reasoning — the Anthropic formatter is the sole consumer.
      # Only blocks passing the canonical validity rule
      # (BaseFormatter.valid_reasoning_blocks) are emitted; a streamed
      # thinking block whose signature never arrived is dropped here.
      def extract_reasoning_blocks(message, capabilities)
        return [] unless capabilities&.replay_reasoning

        blocks = message[:reasoning_blocks] || message["reasoning_blocks"]
        BaseFormatter.valid_reasoning_blocks(blocks).map do |b|
          b.each_with_object({}) { |(k, v), h| h[k.to_s] = v }
        end
      end

      # First non-empty id spelling on +item+, else +default+ (nil unless
      # the caller supplies a fallback). Empty and whitespace-only strings
      # count as missing (#923): "" is truthy in Ruby, so a plain || chain
      # would leak it to the wire.
      def extract_call_id(item, default = nil)
        return default unless item.is_a?(Hash)

        [:tool_call_id, :call_id, :id].each do |key|
          [key, key.to_s].each do |k|
            value = ToolCallId.present(item[k])
            return value if value
          end
        end
        default
      end

      # Honor top-level strict:true on a pre-formatted passthrough tool by
      # copying it into its wire location: OpenAI nests it under
      # function.strict, Anthropic carries it top-level. Caller hashes are
      # dup'd, never mutated. Key spelling follows the existing key style.
      def passthrough_strict(tool, nested_key)
        strict = tool.key?(:strict) ? tool[:strict] : tool["strict"]
        return tool unless strict == true

        copy = tool.dup
        if nested_key
          fn_key = tool.key?(nested_key) ? nested_key : nested_key.to_s
          fn = tool[fn_key]
          return tool unless fn.is_a?(Hash)

          fn_copy = fn.dup
          fn_copy[fn_copy.keys.any?(String) ? "strict" : :strict] = true
          copy[fn_key] = fn_copy
        else
          copy[tool.keys.any?(String) ? "strict" : :strict] = true
        end
        copy
      end

      # [] is truthy in Ruby but must count as absent: strict providers
      # reject "tool_calls": [] / "content": [] shapes (issue #885).
      def tool_calls_present?(tcs)
        !tcs.nil? && !(tcs.respond_to?(:empty?) && tcs.empty?)
      end

      # An assistant row with neither content nor calls is an empty shell;
      # sending it earns a strict-provider 400, so formatters skip it.
      # Issue #889: an empty Array must count as empty (its to_s never is).
      def empty_assistant_shell?(role, content, tcs)
        role == "assistant" && !tool_calls_present?(valid_tool_calls(tcs)) && ContentBlocks.empty?(content)
      end
    end

    require_relative "formatter/openai"
    require_relative "formatter/anthropic"
    require_relative "formatter/ollama"
  end
end
