# frozen_string_literal: true

require "json"
require_relative "../formatter"
require_relative "../../text/content_blocks"

module Rubik
  module LLM
    class ResponsesFormatter < BaseFormatter
      # History and tool-definition formatting seam for OpenAI Responses API
      # requests (issue #1245). Stateless — inherits BaseFormatter to reuse
      # CollisionIds and MessageShapes helpers without duplicating wire-id
      # collision guards.
      class InputFormatter < BaseFormatter
        # History rows -> [instructions_string_or_nil, input_items].
        def format_input(messages, capabilities: nil)
          instructions = []
          items = []
          pending_call_ids = []
          seen_call_ids = seeded_seen_call_ids(messages)
          history_rows(messages).each_with_index do |m, idx|
            next unless m.is_a?(Hash)

            role = (m[:role] || m["role"]).to_s
            content = m[:content] || m["content"]
            tcs = history_tool_calls(m[:tool_calls] || m["tool_calls"])
            case role
            when "system"
              text = Text::ContentBlocks.text_of(content)
              instructions << text unless text.empty?
            when "tool"
              call_id = resolve_tool_result_id(m, pending_call_ids, idx, seen_call_ids)
              items << { "type" => "function_call_output", "call_id" => call_id,
                         "output" => Text::ContentBlocks.text_of(content) }
            when "assistant"
              append_assistant_items(items, m, content, tcs, idx, capabilities, pending_call_ids, seen_call_ids)
            else
              items << message_item("user", content) unless Text::ContentBlocks.empty?(content)
            end
          end
          [instructions.empty? ? nil : instructions.join("\n\n"), items]
        end

        def format_tools(tools)
          tool_definitions(tools).map do |tool|
            fn = tool[:function] || tool["function"]
            src = fn.is_a?(Hash) ? fn : tool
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

        private

        def append_assistant_items(items, message, content, tool_calls, idx, capabilities, pending_call_ids, seen_call_ids)
          blocks = replay_blocks(message, capabilities)
          items.concat(blocks)
          if tool_calls.empty?
            items << message_item("assistant", content) unless Text::ContentBlocks.empty?(content)
            return
          end

          unless Text::ContentBlocks.empty?(content)
            item = message_item("assistant", content)
            items << item unless item["content"].empty?
          end
          tool_calls.each_with_index do |tc, call_index|
            # Id-less legacy rows get a positional id (issue #885):
            # deterministic across requests, unique within one history
            # (#929: suffixed past any real id it would collide with).
            # Empty-string ids count as missing via extract_call_id.
            call_id = wire_call_id(tc, "call_fmt_#{idx}_#{call_index}", seen_call_ids)
            pending_call_ids << call_id
            items << {
              "type" => "function_call",
              "call_id" => call_id,
              "name" => (tc["tool"] || tc[:tool] || tc["name"] || tc[:name]).to_s,
              "arguments" => arguments_string(tc["args"] || tc[:args])
            }
          end
        end

        def replay_blocks(message, capabilities)
          # Issue #909 decision: the resolved profile's replay_reasoning cap is
          # the single gate. Stored blocks are never stripped from history when
          # a mid-session profile switch turns the cap off — they stay inert
          # and become replayable again if the profile switches back, while a
          # non-replaying endpoint never receives another dialect's items.
          return [] unless capabilities&.replay_reasoning

          blocks = message[:reasoning_blocks] || message["reasoning_blocks"]
          return [] unless blocks.is_a?(Array)

          # Cross-dialect guard: only Responses reasoning items may replay
          # into a Responses request (Anthropic thinking blocks would 400).
          # Whitelist the wire keys instead of copying the stored item,
          # which may carry status and other non-wire fields.
          blocks.grep(Hash).filter_map do |b|
            item = b.each_with_object({}) { |(k, v), h| h[k.to_s] = v }
            item.slice("type", "id", "summary", "encrypted_content") if item["type"] == "reasoning"
          end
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
            document_part(b, role)
          end
        end

        def document_part(block, role)
          if Text::ContentBlocks.present?(block["data"])
            { "type" => "input_file", "file_data" => Text::ContentBlocks.data_uri(block["data"], block["media_type"], "application/pdf") }
          elsif Text::ContentBlocks.present?(block["text"])
            { "type" => role == "assistant" ? "output_text" : "input_text", "text" => block["text"].to_s }
          end
        end

        def arguments_string(args)
          return args if args.is_a?(String)

          JSON.generate(args || {})
        end
      end
    end
  end
end
