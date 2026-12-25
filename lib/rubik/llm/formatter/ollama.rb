# frozen_string_literal: true

module Rubik
  module LLM
    class OllamaFormatter < BaseFormatter
      def format_messages(messages, capabilities: nil) # rubocop:disable Lint/UnusedMethodArgument -- shared formatter interface
        formatted = []
        history_rows(messages).each do |m|
          # Issue #933: Ollama skips MessageSanitizer upstream, so junk/nil
          # rows must not detonate on row access here (mirrors the
          # ResponsesFormatter Hash guard).
          next unless m.is_a?(Hash)

          role = extract_role(m)
          content = extract_content(m)
          tcs = history_tool_calls(extract_tool_calls(m))

          if role == "tool"
            tool_name = (m[:tool_name] || m["tool_name"]).to_s
            label = tool_name.empty? ? "Tool" : tool_name
            # Prefix ile modelin tool sonucunu kullanıcı mesajıyla karıştırmaması
            # sağlanır. Ollama native tool calling'i olmayan modeller için açık
            # etiket kritik (Plan 85 D-1).
            prefixed_content = "[Tool result: #{label}]\n#{Text::ContentBlocks.text_of(content)}"
            formatted << {
              "role" => "user",
              "content" => prefixed_content
            }
          elsif role == "assistant" && tool_calls_present?(tcs)
            formatted_tcs = tcs.map do |tc|
              fn_args = tc["args"] || tc[:args] || {}
              {
                "function" => {
                  "name" => tc["tool"] || tc[:tool] || tc["name"] || tc[:name],
                  "arguments" => fn_args
                }
              }
            end
            msg = { "role" => "assistant", "tool_calls" => formatted_tcs }
            msg["content"] = Text::ContentBlocks.text_of(content) unless Text::ContentBlocks.empty?(content)
            formatted << msg
          elsif empty_assistant_shell?(role, content, tcs)
            next
          else
            formatted << {
              "role" => role,
              "content" => Text::ContentBlocks.text_of(content)
            }
          end
        end
        formatted
      end

      def format_tools(tools)
        tool_definitions(tools).map do |tool|
          if tool.key?(:function) || tool.key?("function")
            tool
          else
            {
              type: "function",
              function: {
                name: tool[:name] || tool["name"],
                description: tool[:description] || tool["description"],
                parameters: tool[:params_schema] || tool["params_schema"] || tool[:parameters] || tool["parameters"]
              }
            }
          end
        end
      end

      # Ollama NDJSON streaming line → Chunk.
      # `/api/chat` lines carry { "message": { "role", "content",
      # "tool_calls"? } } while legacy `/api/generate` lines carry a
      # top-level "response" — both shapes are supported (Plan 61 B15/B4:
      # the chat shape used to be dropped entirely, losing streamed text
      # AND native tool calls). The final line has "done": true plus
      # eval_count / prompt_eval_count.
      def parse_stream_event(event)
        data = event[:data].to_s
        return nil if data.empty?

        parsed = JSON.parse(data)
        # Issue #968: a non-Hash event payload skips like malformed JSON
        # instead of crashing on parsed["error"] below (Responses pattern).
        return nil unless parsed.is_a?(Hash)

        # Ollama reports failures inside an HTTP 200 body (both /api/chat and
        # legacy /api/generate): {"error":"..."} or
        # {"error":{"message":"...","type":"..."}}. Without this check the body
        # degrades into a bare chunk with no text/done/error, so the turn ends
        # empty with nothing to report (issue #556).
        if (error = parsed["error"])
          raise ClientError.new(
            BaseFormatter.in_band_error_message(error, fallback: "Ollama streaming error"),
            transient: BaseFormatter.in_band_error_transient?(error)
          )
        end

        chat_msg = parsed["message"].is_a?(Hash) ? parsed["message"] : {}

        text = chat_msg["content"]
        text = parsed["response"] if text.to_s.empty?
        text = nil if text.to_s.empty?

        tool_deltas = nil
        if chat_msg["tool_calls"].is_a?(Array) && !chat_msg["tool_calls"].empty?
          # Junk wire entries skip instead of crashing on tc["function"];
          # wire indexes are preserved so a valid entry after junk keeps
          # its original slot (filter_map.with_index, not a renumbering map).
          deltas = chat_msg["tool_calls"].filter_map.with_index do |tc, idx|
            next unless tc.is_a?(Hash)

            fn = tc["function"].is_a?(Hash) ? tc["function"] : {}
            delta = { "index" => idx, "id" => ToolCallId.present(tc["id"]), "name" => fn["name"] }
            # Ollama sends complete argument objects, not partial JSON.
            args = fn["arguments"]
            delta["args"] = args if args.is_a?(Hash) || args.is_a?(String)
            delta
          end
          tool_deltas = deltas.empty? ? nil : deltas
        end

        done = parsed["done"] == true
        usage = nil
        if done
          usage = {
            input_tokens: parsed["prompt_eval_count"] || 0,
            output_tokens: parsed["eval_count"] || 0
          }
        end
        Chunk.new(
          text_delta: text,
          tool_use_delta: tool_deltas,
          usage: usage,
          done: done,
          raw: parsed
        )
      rescue JSON::ParserError
        nil
      end
    end
  end
end
