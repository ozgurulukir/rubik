# frozen_string_literal: true

require "json"
require_relative "provider"
require_relative "content_blocks"

module Rubik
  module LLM
    # OpenAI Responses API dialect (issue #887): stateless input items,
    # typed output items, and the typed SSE event stream. History stays
    # Rubik-owned — every request sends the full history with store: false
    # and never uses previous_response_id. Reasoning items replay through
    # the #888 mechanism (reasoning_blocks on the assistant row).
    class ResponsesFormatter
      def initialize
        @call_meta = {}
      end

      # History rows -> [instructions_string_or_nil, input_items].
      def format_input(messages, capabilities: nil)
        instructions = []
        items = []
        Array(messages).each do |m|
          next unless m.is_a?(Hash)

          role = (m[:role] || m["role"]).to_s
          content = m[:content] || m["content"]
          tcs = m[:tool_calls] || m["tool_calls"]
          case role
          when "system"
            text = ContentBlocks.text_of(content)
            instructions << text unless text.empty?
          when "tool"
            call_id = m[:tool_call_id] || m["tool_call_id"] || m[:call_id] || m["call_id"]
            items << { "type" => "function_call_output", "call_id" => call_id.to_s,
                       "output" => ContentBlocks.text_of(content) }
          when "assistant"
            blocks = replay_blocks(m, capabilities)
            items.concat(blocks)
            if tcs.is_a?(Array) && !tcs.empty?
              text = ContentBlocks.text_of(content)
              items << message_item("assistant", text) unless text.empty?
              tcs.each do |tc|
                items << {
                  "type" => "function_call",
                  "call_id" => (tc["id"] || tc[:id]).to_s,
                  "name" => (tc["tool"] || tc[:tool]).to_s,
                  "arguments" => arguments_string(tc["args"] || tc[:args])
                }
              end
            else
              items << message_item("assistant", content) unless ContentBlocks.empty?(content)
            end
          else
            items << message_item("user", content) unless ContentBlocks.empty?(content)
          end
        end
        [instructions.empty? ? nil : instructions.join("\n\n"), items]
      end

      def format_tools(tools)
        return [] if tools.nil?

        tools.map do |tool|
          fn = tool[:function] || tool["function"]
          src = fn || tool
          entry = {
            "type" => "function",
            "name" => (src[:name] || src["name"]).to_s,
            "description" => (src[:description] || src["description"]).to_s,
            "parameters" => src[:parameters] || src["parameters"] || src[:params_schema] || src["params_schema"] || { "type" => "object", "properties" => {} }
          }
          strict = src.key?(:strict) ? src[:strict] : src["strict"]
          entry["strict"] = true if strict == true
          entry
        end
      end

      # Batch response object -> Response parts.
      def parse_response(res_json)
        error = res_json["error"]
        raise ClientError, in_band_message(error) if error.is_a?(Hash) && !error.empty?
        raise ClientError, "OpenAI Responses error: #{res_json['status']}" if res_json["status"] == "failed"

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
            tool_calls << {
              "id" => item["call_id"] || item["id"],
              "tool" => item["name"],
              "args" => parse_arguments(item["arguments"])
            }
          when "reasoning"
            reasoning_blocks << item.each_with_object({}) { |(k, v), h| h[k.to_s] = v }
            Array(item["summary"]).each do |part|
              thought_parts << part["text"].to_s if part.is_a?(Hash) && part["text"]
            end
          end
        end
        usage = res_json["usage"] || {}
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

      # SSE event ({type:, data:}) -> Chunk or nil. Unknown events yield a
      # raw-only chunk so usage/finish state still flows to the assembler.
      def parse_stream_event(event)
        type = event[:type].to_s
        data = event[:data].to_s
        parsed = JSON.parse(data)
        case type
        when "response.output_text.delta"
          Chunk.new(text_delta: parsed["delta"].to_s, raw: parsed)
        when "response.reasoning_summary_text.delta"
          Chunk.new(reasoning_delta: parsed["delta"].to_s, raw: parsed)
        when "response.output_item.added"
          item = parsed["item"] || {}
          if item["type"] == "function_call"
            @call_meta[item["id"].to_s] = { "call_id" => item["call_id"], "name" => item["name"] }
            idx = parsed["output_index"] || 0
            Chunk.new(
              tool_use_delta: { "index" => idx, "id" => item["call_id"], "name" => item["name"], "arguments_delta" => "" },
              raw: parsed
            )
          else
            Chunk.new(raw: parsed)
          end
        when "response.function_call_arguments.delta"
          meta = @call_meta[parsed["item_id"].to_s] || {}
          Chunk.new(
            tool_use_delta: {
              "index" => parsed["output_index"] || 0,
              "id" => meta["call_id"], "name" => meta["name"],
              "arguments_delta" => parsed["delta"].to_s
            },
            raw: parsed
          )
        when "response.completed"
          response = parsed["response"] || {}
          usage = response["usage"] || {}
          Chunk.new(usage: usage, raw: parsed, done: true)
        when "response.failed", "error"
          raise ClientError, in_band_message(parsed["error"] || parsed)
        else
          Chunk.new(raw: parsed)
        end
      rescue JSON::ParserError
        nil
      end

      private

      def replay_blocks(message, capabilities)
        return [] unless capabilities&.replay_reasoning

        blocks = message[:reasoning_blocks] || message["reasoning_blocks"]
        return [] unless blocks.is_a?(Array)

        blocks.grep(Hash).map { |b| b.each_with_object({}) { |(k, v), h| h[k.to_s] = v } }
      end

      def message_item(role, content)
        parts = if content.is_a?(Array)
                  content.grep(Hash).map { |b| input_part(b, role) }.compact
                else
                  [{ "type" => role == "assistant" ? "output_text" : "input_text", "text" => content.to_s }]
                end
        { "role" => role, "content" => parts }
      end

      def input_part(block, role)
        b = block.each_with_object({}) { |(k, v), h| h[k.to_s] = v }
        case b["type"]
        when "text"
          { "type" => role == "assistant" ? "output_text" : "input_text", "text" => b["text"].to_s }
        when "image"
          url = b["url"] || (b["data"] ? "data:#{b['media_type'] || 'image/png'};base64,#{b['data']}" : nil)
          { "type" => "input_image", "image_url" => url.to_s }
        when "document"
          { "type" => "input_text", "text" => (b["text"] || "").to_s }
        end
      end

      def arguments_string(args)
        return args if args.is_a?(String)

        JSON.generate(args || {})
      end

      def parse_arguments(raw)
        return raw if raw.is_a?(Hash)
        return {} if raw.nil? || raw.to_s.empty?

        parsed = JSON.parse(raw.to_s)
        parsed.is_a?(Hash) ? parsed : {}
      rescue JSON::ParserError
        {}
      end

      def in_band_message(error)
        detail = error.is_a?(Hash) ? (error["message"] || error["code"] || error.inspect) : error.to_s
        "OpenAI Responses error: #{detail}"
      end
    end
  end
end
