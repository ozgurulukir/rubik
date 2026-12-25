# frozen_string_literal: true

module Rubik
  module LLM
    class AnthropicFormatter < BaseFormatter
      def format_messages(messages, capabilities: nil)
        formatted = []
        pending_call_ids = []
        seen_call_ids = seeded_seen_call_ids(messages)
        history_rows(messages).each_with_index do |m, idx|
          next unless m.is_a?(Hash)

          role = extract_role(m)
          content = extract_content(m)
          tcs = history_tool_calls(extract_tool_calls(m))
          # Issue #888: verbatim reasoning blocks replay only when the
          # resolved profile opts in (replay_reasoning); generic dialects
          # never reach this formatter, and rows without blocks emit none.
          rblocks = extract_reasoning_blocks(m, capabilities)

          if role == "assistant" && (tool_calls_present?(tcs) || !rblocks.empty?)
            content_blocks = []
            content_blocks.concat(rblocks)
            if content.is_a?(Array)
              content_blocks.concat(Text::ContentBlocks.translate(content, :anthropic))
            elsif content && !content.empty?
              content_blocks << { "type" => "text", "text" => content }
            end
            tcs.each_with_index do |tc, call_index|
              # Id-less legacy rows get a positional id (issue #885):
              # deterministic across requests, unique within one history
              # (#929: suffixed past any real id it would collide with).
              call_id = wire_call_id(tc, "call_fmt_#{idx}_#{call_index}", seen_call_ids)
              pending_call_ids << call_id
              content_blocks << {
                "type" => "tool_use",
                "id" => call_id,
                "name" => tc["tool"] || tc[:tool] || tc["name"] || tc[:name],
                "input" => tc["args"] || tc[:args] || {}
              }
            end
            formatted << { "role" => "assistant", "content" => content_blocks }
          elsif role == "tool"
            call_id = resolve_tool_result_id(m, pending_call_ids, idx, seen_call_ids)
            block = { "type" => "tool_result", "tool_use_id" => call_id, "content" => Text::ContentBlocks.translate(content, :anthropic) }
            prev = formatted.last
            # Plan 61 D-6: parallel tool results must land in ONE user
            # message — the API rejects consecutive user turns.
            if prev.is_a?(Hash) && prev["role"] == "user" && prev["content"].is_a?(Array) &&
               !prev["content"].empty? && prev["content"].first.is_a?(Hash) &&
               prev["content"].first["type"] == "tool_result"
              prev["content"] << block
            else
              formatted << { "role" => "user", "content" => [block] }
            end
          else
            next if empty_assistant_shell?(role, content, tcs)

            wire = Text::ContentBlocks.translate(content, :anthropic)
            prev = formatted.last
            # Consecutive plain same-role turns (compaction summaries,
            # restored histories) are merged to keep strict role alternation.
            if prev.is_a?(Hash) && prev["role"] == role && !role.to_s.empty? && role != "system"
              if prev["content"].is_a?(String) && wire.is_a?(String)
                prev["content"] = "#{prev['content']}\n\n#{wire}"
              elsif prev["content"].is_a?(String) && wire.is_a?(Array)
                prev["content"] = [{ "type" => "text", "text" => prev["content"] }] + wire
              elsif prev["content"].is_a?(Array) && wire.is_a?(String)
                # A tool_result block array must never be stringified —
                # fold the plain text in as an extra content block.
                prev["content"] << { "type" => "text", "text" => wire } unless wire.empty?
              elsif prev["content"].is_a?(Array) && wire.is_a?(Array)
                prev["content"].concat(wire)
              end
            else
              formatted << { "role" => role, "content" => wire }
            end
          end
        end
        formatted
      end

      def format_tools(tools)
        tool_definitions(tools).map do |tool|
          if tool.key?(:input_schema) || tool.key?("input_schema")
            passthrough_strict(tool, nil)
          else
            fn = tool[:function] || tool["function"]
            name = fn ? (fn[:name] || fn["name"]) : (tool[:name] || tool["name"])
            desc = fn ? (fn[:description] || fn["description"]) : (tool[:description] || tool["description"])
            schema = if fn
                       fn[:parameters] || fn["parameters"]
                     else
                       tool[:params_schema] || tool["params_schema"] || tool[:parameters] || tool["parameters"] || {}
                     end
            formatted_tool = {
              name: name,
              description: desc,
              input_schema: schema
            }
            strict = tool.key?(:strict) ? tool[:strict] : tool["strict"]
            formatted_tool[:strict] = true if strict == true
            formatted_tool
          end
        end
      end

      # Anthropic SSE streaming event → Chunk.
      # Event types: message_start, content_block_start, content_block_delta,
      # content_block_stop, message_delta, message_stop, ping, error
      def parse_stream_event(event)
        type = event[:type].to_s
        data = event[:data].to_s
        return nil if type == "ping"

        if type == "error"
          parsed_err = begin
            JSON.parse(data)
          rescue JSON::ParserError
            { "error" => { "message" => data } }
          end
          raise_stream_error!(parsed_err)
        end

        parsed = JSON.parse(data)
        # Issue #968: a non-Hash event payload skips like malformed JSON
        # instead of crashing on parsed[...] below (Responses pattern).
        return nil unless parsed.is_a?(Hash)

        effective_type = type == "message" ? parsed["type"].to_s : type
        return nil if effective_type == "ping"

        raise_stream_error!(parsed) if effective_type == "error"

        chunk = nil

        case effective_type
        when "content_block_start"
          cb = parsed["content_block"].is_a?(Hash) ? parsed["content_block"] : {}
          if ["thinking", "redacted_thinking"].include?(cb["type"])
            # Issue #888: capture the verbatim block (signature/redacted data
            # included) so it can be replayed on the next tool-bearing turn.
            chunk = Chunk.new(
              reasoning_delta: cb["type"] == "thinking" && cb["thinking"] ? cb["thinking"].to_s : nil,
              reasoning_block: { "index" => parsed["index"], "block" => cb },
              raw: parsed
            )
          end
        when "content_block_delta"
          delta = parsed["delta"].is_a?(Hash) ? parsed["delta"] : {}
          if delta["type"] == "text_delta" && delta["text"]
            chunk = Chunk.new(text_delta: delta["text"].to_s)
          elsif delta["type"] == "thinking_delta" && delta["thinking"]
            chunk = Chunk.new(
              reasoning_delta: delta["thinking"].to_s,
              reasoning_block: { "index" => parsed["index"], "thinking_delta" => delta["thinking"].to_s }
            )
          elsif delta["type"] == "signature_delta" && delta["signature"]
            chunk = Chunk.new(
              reasoning_block: { "index" => parsed["index"], "signature_delta" => delta["signature"].to_s }
            )
          elsif delta["type"] == "input_json_delta"
            chunk = Chunk.new(
              tool_use_delta: {
                "index" => parsed["index"],
                "arguments_delta" => delta["partial_json"].to_s
              }
            )
          end
        when "message_delta"
          delta = parsed["delta"].is_a?(Hash) ? parsed["delta"] : {}
          usage = parsed["usage"] || delta["usage"]
          chunk = Chunk.new(usage: usage, raw: parsed)
        when "message_stop"
          chunk = Chunk.new(done: true, raw: parsed)
        when "message_start"
          usage = parsed["message"].is_a?(Hash) ? parsed["message"]["usage"] : nil
          chunk = Chunk.new(usage: usage, raw: parsed)
        when "content_block_stop"
          chunk = Chunk.new(raw: parsed)
          # Non-reasoning block starts (text/tool_use) fall through to the
          # raw-chunk default below so the assembler sees their index/id.
        end

        chunk || Chunk.new(raw: parsed)
      rescue JSON::ParserError
        nil
      end

      private

      def raise_stream_error!(parsed_err)
        # Issue #968: a non-Hash error payload (or scalar "error" inside
        # one) degrades to the generic message instead of crashing on
        # dig before the raise.
        err_hash = parsed_err.is_a?(Hash) ? parsed_err : {}
        err_obj = err_hash["error"].is_a?(Hash) ? err_hash["error"] : {}
        msg = err_obj["message"] || err_hash["message"] ||
              (err_hash["error"] if err_hash["error"].is_a?(String)) || "Anthropic streaming error"
        raise ClientError.new(msg, transient: BaseFormatter.in_band_error_transient?(err_hash["error"] || err_hash))
      end
    end
  end
end
