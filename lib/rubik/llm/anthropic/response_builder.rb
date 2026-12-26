# frozen_string_literal: true

require_relative "../provider"
require_relative "../client/errors"
require_relative "../formatter"
require_relative "../tool_call_id"

module Rubik
  module LLM
    class AnthropicProvider < BaseProvider
      # Pure batch response decoding seam extracted from AnthropicProvider
      # (issue #1246).
      class ResponseBuilder
        def initialize(estimate_tokens:, history_text:)
          @estimate_tokens = estimate_tokens
          @history_text = history_text
        end

        def build(res_json, messages)
          # Issue #968: post_json returns the parsed body verbatim — a
          # non-Hash top level (Array/scalar/null) degrades to an empty
          # response instead of crashing on res_json["error"]. Parsing
          # reads from the safe root; #raw keeps the original payload.
          root = res_json.is_a?(Hash) ? res_json : {}

          # Anthropic gateways can report failures inside an HTTP 200 body
          # ({"type":"error","error":{...}}); the stream path raises for the
          # same shape, so the batch path must not degrade it into an empty
          # response or failover never engages.
          error = root["error"]
          error = nil if error.respond_to?(:empty?) && error.empty?
          if error
            raise ClientError.new(
              BaseFormatter.in_band_error_message(error, fallback: "Anthropic response error"),
              transient: BaseFormatter.in_band_error_transient?(error)
            )
          end

          # Issue #960 (same family, found in validation): a scalar content
          # or junk content-block entries must degrade to no blocks instead
          # of crashing the batch turn on b["type"].
          raw_content = root["content"]
          content_blocks = raw_content.is_a?(Array) ? raw_content.grep(Hash) : []
          text = content_blocks.select { |b| b["type"] == "text" }.map { |b| b["text"] }.join("\n")

          thought_blocks = content_blocks.select { |b| b["type"] == "thinking" }.map { |b| b["thinking"] }
          thought = thought_blocks.empty? ? nil : thought_blocks.join("\n")
          # Issue #888: keep thinking (with signature) and redacted_thinking
          # blocks verbatim for replay on the next tool-bearing request.
          reasoning_blocks = content_blocks.select { |b| ["thinking", "redacted_thinking"].include?(b["type"]) }

          parsed_tool_calls = content_blocks.select { |b| b["type"] == "tool_use" }.map do |b|
            {
              # No provider id → nil (issue #885); orchestrator mints ids.
              "id" => ToolCallId.present(b["id"]),
              "tool" => b["name"],
              "args" => b["input"] || {}
            }
          end

          usage = root["usage"].is_a?(Hash) ? root["usage"] : {}
          # Issue #923: a missing usage field estimates from content like
          # the Ollama/OpenAI-compatible dialects instead of reporting 0,
          # which silently undercounts budget accounting.
          usage_tokens = {
            input_tokens: usage["input_tokens"] || @estimate_tokens.call(@history_text.call(messages)),
            output_tokens: usage["output_tokens"] || @estimate_tokens.call(text)
          }
          # Prompt caching reports cached prompt tokens separately; keep them so
          # budget accounting does not undercount a cached Anthropic response.
          usage_tokens[:cache_read_input_tokens] = usage["cache_read_input_tokens"] if usage["cache_read_input_tokens"]
          usage_tokens[:cache_creation_input_tokens] = usage["cache_creation_input_tokens"] if usage["cache_creation_input_tokens"]

          Response.new(
            text: text,
            usage: usage_tokens,
            raw: res_json,
            tool_calls: parsed_tool_calls,
            thought: thought,
            reasoning_blocks: reasoning_blocks
          )
        end
      end
    end
  end
end
