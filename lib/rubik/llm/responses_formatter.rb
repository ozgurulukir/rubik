# frozen_string_literal: true

require_relative "formatter"
require_relative "responses_formatter/input_formatter"
require_relative "responses_formatter/response_parser"
require_relative "responses_formatter/stream_parser"

module Rubik
  module LLM
    # OpenAI Responses API dialect (issue #887): stateless input items,
    # typed output items, and the typed SSE event stream. History stays
    # Rubik-owned — every request sends the full history with store: false
    # and never uses previous_response_id. Reasoning items replay through
    # the #888 mechanism (reasoning_blocks on the assistant row).
    class ResponsesFormatter < BaseFormatter
      def initialize
        super
        @input_formatter = InputFormatter.new
        @stream_parser = StreamParser.new
      end

      # History rows -> [instructions_string_or_nil, input_items].
      def format_input(messages, capabilities: nil)
        @input_formatter.format_input(messages, capabilities: capabilities)
      end

      def format_tools(tools)
        @input_formatter.format_tools(tools)
      end

      # Batch response object -> Response parts.
      def parse_response(res_json)
        ResponseParser.parse_response(res_json)
      end

      # SSE event ({type:, data:}) -> Chunk or nil. Unknown events yield a
      # raw-only chunk so usage/finish state still flows to the assembler.
      def parse_stream_event(event)
        @stream_parser.parse_stream_event(event)
      end
    end
  end
end
