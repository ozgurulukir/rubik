# frozen_string_literal: true

require "json"
require_relative "../provider"
require_relative "../chunk_assembler"
require_relative "../tool_call_id"
require_relative "../../platform"
require_relative "../../text/content_blocks"
require_relative "../../text/message_shapes"

module Rubik
  module LLM
    class OpenAICompatibleProvider < BaseProvider
      # Response decoding, SSE fallback assembly, tool-call parsing, and usage
      # calculation seam extracted from OpenAICompatibleProvider (issue #1242).
      class ResponseParser
        def initialize(formatter:, estimate_tokens:, history_text:)
          @formatter = formatter
          @estimate_tokens = estimate_tokens
          @history_text = history_text
        end

        # Issue #1107: reconstruct an OpenAI completion payload hash from SSE
        # events when a gateway ignores stream: false on an HTTP 200 response.
        # Returns nil if no event yielded a valid chunk so HTTPClient treats the
        # malformed SSE body as a transient ClientError.
        def assemble_sse_response(events)
          assembler = Chunk::Assembler.new
          any_chunk = false
          events.each do |event|
            chunk = @formatter.parse_stream_event(event)
            next if chunk.nil?

            assembler.push(chunk)
            any_chunk = true
          end
          return nil unless any_chunk

          response = assembler.finish(streamed: false)
          message = { "content" => response.text }
          message["reasoning_content"] = response.thought if response.thought && !response.thought.empty?
          unless response.tool_calls.empty?
            message["tool_calls"] = response.tool_calls.map do |tc|
              args = tc["malformed_args"] || Rubik::Platform.safe_json_generate(tc["args"] || {})
              {
                "id" => tc["id"],
                "type" => "function",
                "function" => { "name" => tc["tool"], "arguments" => args }
              }
            end
          end
          usage = {}
          if response.usage.is_a?(Hash)
            usage["prompt_tokens"] = response.usage[:input_tokens] if response.usage.key?(:input_tokens)
            usage["completion_tokens"] = response.usage[:output_tokens] if response.usage.key?(:output_tokens)
          end
          { "choices" => [{ "message" => message }], "usage" => usage }
        end

        # Some gateways return an HTTP 200 with an in-band error object instead
        # of failing the request. The stream path raises for that shape; the
        # batch path must not degrade it into an empty response (issue #744).
        def in_band_error(res_json)
          return nil unless res_json.is_a?(Hash)

          error = res_json["error"] || (res_json["data"].is_a?(Hash) ? res_json["data"]["error"] : nil)
          # An empty body (""/{}/[]) is not an error signal; only raise when
          # the provider actually attached a message (#744).
          error = nil if error.respond_to?(:empty?) && error.empty?
          error
        end

        def build_response(res_json, messages)
          # Issue #968: a non-Hash top level, scalar choices/choice/message,
          # or scalar usage from the wire degrades to an empty response
          # instead of crashing on dig/Integer#[]. Parsing reads from the
          # safe root; #raw keeps the original payload verbatim.
          root = res_json.is_a?(Hash) ? res_json : {}
          root_json = root["data"].is_a?(Hash) && root["data"]["choices"] ? root["data"] : root
          choices = root_json["choices"].is_a?(Array) ? root_json["choices"] : []
          choice = choices[0].is_a?(Hash) ? choices[0] : {}
          msg = choice["message"].is_a?(Hash) ? choice["message"] : {}
          text = Text::ContentBlocks.text_of(msg["content"])
          thought = msg["reasoning_content"] || msg["reasoning"] || msg["thought"]
          thought = nil if thought.to_s.empty?
          usage = root_json["usage"]
          usage = root["usage"] unless usage.is_a?(Hash)
          usage = {} unless usage.is_a?(Hash)

          parsed_tool_calls = parse_tool_calls(msg["tool_calls"] || [])
          in_tokens, out_tokens = calculate_usage(usage, messages, text)

          Response.new(
            text: text,
            usage: {
              input_tokens: in_tokens,
              output_tokens: out_tokens
            },
            raw: res_json,
            tool_calls: parsed_tool_calls,
            thought: thought
          )
        end

        def parse_tool_calls(raw_tool_calls)
          # Issue #960: scalar/junk-entry tool_calls from the wire degrade
          # to no calls instead of crashing the batch turn.
          Text::MessageShapes.valid_tool_calls(raw_tool_calls).map do |tc|
            fn = tc["function"].is_a?(Hash) ? tc["function"] : {}
            args, malformed = parse_tool_args(fn["arguments"])
            row = {
              # No provider id → nil (issue #885); orchestrator mints ids.
              "id" => ToolCallId.present(tc["id"]),
              "tool" => fn["name"],
              "args" => args || {}
            }
            row["malformed_args"] = malformed if malformed
            row
          end
        end

        def parse_tool_args(args)
          malformed = nil
          if args.is_a?(String)
            begin
              parsed = JSON.parse(args)
              if parsed.is_a?(Hash)
                args = parsed
              else
                malformed = args
                args = {}
              end
            rescue JSON::ParserError
              # Issue #55 3.4: the degrade carries the rejected payload so
              # the executor can echo it back to the model in the error row.
              malformed = args
              args = {}
            end
          elsif !args.is_a?(Hash) && !args.nil?
            malformed = args.to_s
            args = {}
          end
          [args, malformed]
        end

        def calculate_usage(usage, messages, text)
          in_tokens = usage["prompt_tokens"] || usage["input_tokens"] || @estimate_tokens.call(@history_text.call(messages))
          out_tokens = usage["completion_tokens"] || usage["output_tokens"] || @estimate_tokens.call(text)
          [in_tokens, out_tokens]
        end
      end
    end
  end
end
