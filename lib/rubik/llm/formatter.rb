# frozen_string_literal: true

require "json"
require_relative "../platform"
require_relative "../text/content_blocks"
require_relative "formatter/collision_ids"
require_relative "../text/message_shapes"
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

      # Pure message-shape helpers live in MessageShapes (issue #950);
      # these class methods delegate so existing callers are unchanged.
      def self.valid_reasoning_blocks(blocks) = Text::MessageShapes.valid_reasoning_blocks(blocks)

      def self.valid_reasoning_block?(block) = Text::MessageShapes.valid_reasoning_block?(block)

      def self.history_rows(messages) = Text::MessageShapes.history_rows(messages)

      def self.valid_tool_calls(tool_calls) = Text::MessageShapes.valid_tool_calls(tool_calls)

      def self.history_tool_calls(tool_calls) = Text::MessageShapes.history_tool_calls(tool_calls)

      def self.tool_definitions(tools) = Text::MessageShapes.tool_definitions(tools)

      def self.restorable_reasoning_blocks(blocks) = Text::MessageShapes.restorable_reasoning_blocks(blocks)

      def self.valid_responses_reasoning_block?(block) = Text::MessageShapes.valid_responses_reasoning_block?(block)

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
        Text::MessageShapes.history_rows(messages)
      end

      def valid_tool_calls(tool_calls)
        Text::MessageShapes.valid_tool_calls(tool_calls)
      end

      def history_tool_calls(tool_calls)
        Text::MessageShapes.history_tool_calls(tool_calls)
      end

      def tool_definitions(tools)
        Text::MessageShapes.tool_definitions(tools)
      end

      # Verbatim reasoning blocks for replay (issue #888), string-keyed for
      # the wire. Only emitted when the resolved profile sets
      # replay_reasoning — the Anthropic formatter is the sole consumer.
      # Only blocks passing the canonical validity rule
      # (Text::MessageShapes.valid_reasoning_blocks) are emitted; a streamed
      # thinking block whose signature never arrived is dropped here.
      def extract_reasoning_blocks(message, capabilities)
        return [] unless capabilities&.replay_reasoning

        blocks = message[:reasoning_blocks] || message["reasoning_blocks"]
        Text::MessageShapes.valid_reasoning_blocks(blocks).map do |b|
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
        role == "assistant" && !tool_calls_present?(history_tool_calls(tcs)) && Text::ContentBlocks.empty?(content)
      end
    end

    require_relative "formatter/openai"
    require_relative "formatter/anthropic"
    require_relative "formatter/ollama"
  end
end
