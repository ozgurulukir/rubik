# frozen_string_literal: true

module Rubik
  module LLM
    class OpenAIFormatter < BaseFormatter
      # Plan 85 D-5 (opsiyonel): tool-native olmayan OpenAI-compatible modeller için
      # prefix'li user mesajı üretmeyi aç/kapat. Varsayılan true → mevcut davranış.
      # Issue #886: a resolved Capabilities (constructor or per-request)
      # overrides both knobs — tool_native and mid_system_role.
      attr_accessor :tool_native, :capabilities

      def initialize(tool_native: true, capabilities: nil)
        super()
        @tool_native = tool_native
        @capabilities = capabilities
      end

      def format_messages(messages, capabilities: nil)
        caps = capabilities || @capabilities
        tool_native = caps ? caps.tool_native : @tool_native
        mid_system_inline = caps&.mid_system_role == :inline

        formatted = []
        pending_call_ids = []
        seen_call_ids = seeded_seen_call_ids(messages)
        history_rows(messages).each_with_index do |m, idx|
          next unless m.is_a?(Hash)

          role = extract_role(m)
          content = extract_content(m)
          tcs = history_tool_calls(extract_tool_calls(m))

          if role == "assistant" && tool_calls_present?(tcs)
            formatted_tcs = tcs.map.with_index do |tc, call_index|
              fn_args = tc["args"] || tc[:args] || {}
              args_str = fn_args.is_a?(String) ? Rubik::Platform.clean_utf8(fn_args) : Rubik::Platform.safe_json_generate(fn_args)
              # Id-less legacy rows get a positional id (issue #885):
              # deterministic across requests, unique within one history
              # (#929: suffixed past any real id it would collide with).
              call_id = wire_call_id(tc, "call_fmt_#{idx}_#{call_index}", seen_call_ids)
              pending_call_ids << call_id
              {
                "id" => call_id,
                "type" => "function",
                "function" => {
                  "name" => tc["tool"] || tc[:tool] || tc["name"] || tc[:name],
                  "arguments" => args_str
                }
              }
            end
            msg = { "role" => "assistant", "tool_calls" => formatted_tcs }
            msg["content"] = Text::ContentBlocks.translate(content, :openai) unless Text::ContentBlocks.empty?(content)
            formatted << msg
          elsif role == "tool"
            if tool_native
              # Standart OpenAI tool result formatı (mevcut davranış)
              call_id = resolve_tool_result_id(m, pending_call_ids, idx, seen_call_ids)
              formatted << {
                "role" => "tool",
                "tool_call_id" => call_id,
                # OpenAI tool messages accept text only — image/file parts
                # would be invalid there, so project to plain text.
                "content" => Text::ContentBlocks.text_of(content)
              }
            else
              # Tool-native olmayan modeller için prefix'li user mesajı (Plan 85 D-5)
              tool_name = (m[:tool_name] || m["tool_name"]).to_s
              label = tool_name.empty? ? "Tool" : tool_name
              formatted << { "role" => "user", "content" => "[Tool result: #{label}]\n#{Text::ContentBlocks.text_of(content)}" }
            end
          elsif role == "system"
            sys_text = Text::ContentBlocks.text_of(content)
            # Leading system placement follows the first *emitted* row, not
            # the raw history index: a skipped junk row before it must not
            # demote the opening system message to a mid-conversation notice.
            formatted << if formatted.empty? || mid_system_inline
                           { "role" => "system", "content" => sys_text }
                         else
                           # Strict endpoints like DeepSeek/Groq reject mid-conversation system messages.
                           # Issue #886: profiles whose dialect accepts inline system rows
                           # (mid_system_role: inline) keep the role; the default as_user
                           # rewrite preserves the historical payload.
                           { "role" => "user", "content" => "[System Notification]\n#{sys_text}" }
                         end
          else
            next if empty_assistant_shell?(role, content, tcs)

            formatted << {
              "role" => role,
              "content" => Text::ContentBlocks.translate(content, :openai)
            }
          end
        end
        formatted
      end

      def format_tools(tools)
        tool_definitions(tools).map do |tool|
          if tool.key?(:function) || tool.key?("function")
            passthrough_strict(tool, :function)
          else
            fn_name = tool[:name] || tool["name"]
            fn_desc = tool[:description] || tool["description"]
            fn_params = tool[:params_schema] || tool["params_schema"] || tool[:parameters] || tool["parameters"] || { type: "object", properties: {} }

            fn = {
              name: fn_name,
              description: fn_desc,
              parameters: fn_params
            }
            # Issue #889: per-tool strict mode rides along when declared.
            strict = tool.key?(:strict) ? tool[:strict] : tool["strict"]
            fn[:strict] = true if strict == true
            {
              type: "function",
              function: fn
            }
          end
        end
      end

      # OpenAI SSE streaming event → Chunk.
      # OpenAI emits `data: {json}` lines for each delta and a
      # terminator `data: [DONE]` line. Each event Hash has
      # { type: "message", data: <json or "[DONE]"> }.
      def parse_stream_event(event)
        data = event[:data].to_s
        return nil if data.empty?
        return Chunk.new(done: true) if data.strip == "[DONE]"

        parsed = JSON.parse(data)
        # Issue #968: a non-Hash event payload skips like malformed JSON
        # instead of crashing on parsed["error"] below (Responses pattern).
        return nil unless parsed.is_a?(Hash)

        # OpenRouter and other OpenAI-compatible gateways report failures as
        # an in-band `{"error":...}` object with no `choices`. Without this
        # check the event is silently dropped and the turn ends as a partial
        # success (issue #674 finding 2).
        if (error = parsed["error"])
          raise ClientError.new(
            BaseFormatter.in_band_error_message(error, fallback: "OpenAI streaming error"),
            transient: BaseFormatter.in_band_error_transient?(error)
          )
        end

        choices = parsed["choices"].is_a?(Array) ? parsed["choices"] : []

        usage = nil
        done = false
        if parsed["usage"].is_a?(Hash)
          u = parsed["usage"].dup
          # JSON.parse yields string keys only, so both spellings must be
          # looked up by string (issue #588): input_tokens/output_tokens
          # gateways otherwise normalize to 0 and win the last-writer merge
          # in Chunk::Assembler#merge_usage.
          input = u.delete("prompt_tokens") || u.delete("input_tokens") || u[:input_tokens] || 0
          output = u.delete("completion_tokens") || u.delete("output_tokens") || u[:output_tokens] || 0
          u[:input_tokens] = input
          u[:output_tokens] = output
          usage = u
          done = true
        end

        if choices.empty?
          return usage ? Chunk.new(usage: usage, done: done, raw: parsed) : nil
        end

        choice = choices[0].is_a?(Hash) ? choices[0] : {}
        delta = choice["delta"].is_a?(Hash) ? choice["delta"] : {}
        raw_text = Text::ContentBlocks.text_of(delta["content"])
        text = raw_text.empty? ? nil : raw_text

        reasoning = delta["reasoning_content"] || delta["reasoning"] || delta["thought"]
        reasoning_text = reasoning && !reasoning.to_s.empty? ? reasoning.to_s : nil

        tool_deltas = nil
        # Scalar/junk wire shapes degrade to no deltas instead of crashing
        # on .empty?/.map/tc["index"] before the assembler guards run.
        # valid_tool_calls keeps Hash entries; the explicit wire index on
        # each entry is preserved untouched.
        wire_tool_calls = valid_tool_calls(delta["tool_calls"])
        unless wire_tool_calls.empty?
          tool_deltas = wire_tool_calls.each_with_index.map do |tc, idx|
            fn = tc["function"].is_a?(Hash) ? tc["function"] : {}
            {
              "index" => tc["index"] || idx,
              "id" => ToolCallId.present(tc["id"]),
              "name" => fn["name"],
              "arguments_delta" => fn["arguments"].to_s
            }
          end
        end

        done = true if choice["finish_reason"]

        Chunk.new(
          text_delta: text,
          tool_use_delta: tool_deltas,
          usage: usage,
          done: done,
          raw: parsed,
          reasoning_delta: reasoning_text
        )
      rescue JSON::ParserError
        nil
      end
    end
  end
end
