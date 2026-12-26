# frozen_string_literal: true

require "json"
require_relative "../provider"
require_relative "../formatter"
require_relative "../in_band_error"
require_relative "../tool_call_id"
require_relative "../../log"

module Rubik
  module LLM
    class ResponsesFormatter < BaseFormatter
      # Batch response parsing and shared read-only text extraction seam for
      # OpenAI Responses API payloads (issue #1245).
      module ResponseParser
        module_function

        # Batch response object -> Response parts.
        def parse_response(res_json)
          unless res_json.is_a?(Hash)
            raise ClientError, "Cannot parse OpenAI Responses body because it must be a JSON object, " \
                               "got #{res_json.class}. To fix, check the provider endpoint returns a Responses object."
          end

          error = res_json["error"]
          raise ClientError.new(in_band_message(error), transient: InBandError.transient?(error)) if error_present?(error)
          raise ClientError.new("OpenAI Responses error: #{res_json['status']}", transient: InBandError.transient?(res_json)) if res_json["status"] == "failed"

          # Issue #913: an incomplete response is a legitimate partial result
          # (usually max_output_tokens), but it must not pass silently.
          log_incomplete(res_json) if res_json["status"] == "incomplete"

          text_parts = []
          tool_calls = []
          reasoning_blocks = []
          thought_parts = []
          Array(res_json["output"]).each do |item|
            next unless item.is_a?(Hash)

            case item["type"]
            when "message"
              Array(item["content"]).each do |part|
                text_parts << part["text"].to_s if part.is_a?(Hash) && ["output_text", "text"].include?(part["type"])
              end
            when "function_call"
              args, malformed = parse_arguments(item["arguments"])
              row = {
                "id" => ToolCallId.present(item["call_id"]) || ToolCallId.present(item["id"]),
                "tool" => item["name"],
                "args" => args
              }
              row["malformed_args"] = malformed if malformed
              tool_calls << row
            when "reasoning"
              reasoning_blocks << item.each_with_object({}) { |(k, v), h| h[k.to_s] = v }
              summary = reasoning_summary_text(item)
              thought_parts << summary unless summary.empty?
            end
          end
          usage = res_json["usage"].is_a?(Hash) ? res_json["usage"] : {}
          {
            text: text_parts.join,
            tool_calls: tool_calls,
            thought: thought_parts.empty? ? nil : thought_parts.join("\n"),
            reasoning_blocks: reasoning_blocks,
            usage: {
              input_tokens: usage["input_tokens"] || 0,
              output_tokens: usage["output_tokens"] || 0
            }
          }
        end

        # -> [args_hash, malformed_fragment_or_nil], mirroring
        # OpenAICompatibleProvider#parse_tool_args: a truncated payload
        # degrades to {} but carries the raw fragment on the row so the
        # executor can echo it back instead of losing it silently.
        def parse_arguments(raw)
          return [raw, nil] if raw.is_a?(Hash)
          return [{}, nil] if raw.nil? || raw.to_s.empty?

          parsed = JSON.parse(raw.to_s)
          parsed.is_a?(Hash) ? [parsed, nil] : [{}, raw.to_s]
        rescue JSON::ParserError
          [{}, raw.to_s]
        end

        def error_present?(error)
          !error.nil? && error != false && !(error.respond_to?(:empty?) && error.empty?)
        end

        def in_band_message(error)
          detail = error.is_a?(Hash) ? (error["message"] || error["code"] || error.inspect) : error.to_s
          "OpenAI Responses error: #{detail}"
        end

        def log_incomplete(response)
          Rubik::Log.warn(:llm, "OpenAI Responses returned incomplete output " \
                                "(reason=#{incomplete_reason(response)}); partial output kept")
        end

        def incomplete_reason(response)
          details = response["incomplete_details"]
          reason = details.is_a?(Hash) ? (details["reason"] || details[:reason]) : nil
          reason || response["status"] || "incomplete"
        end

        def reasoning_summary_text(item)
          Array(item["summary"]).filter_map do |part|
            part["text"].to_s if part.is_a?(Hash) && part["text"]
          end.join("\n")
        end

        def message_item_text(item)
          Array(item["content"]).filter_map do |part|
            part["text"].to_s if part.is_a?(Hash) && ["output_text", "text"].include?(part["type"])
          end.join
        end
      end
    end
  end
end
