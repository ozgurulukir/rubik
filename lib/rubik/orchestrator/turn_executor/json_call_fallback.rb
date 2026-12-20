# frozen_string_literal: true

require "json"

module Rubik
  module Orchestrator
    class TurnExecutor
      # THE JSON-text tool-call fallback parser (Plan 61): a non-tool-native
      # model's JSON reply parses to one tool call. Degenerate model text — a
      # bare "```json" fence, an empty fence, or a valid-JSON non-object —
      # degrades to nil (no tool call; the text is treated as output) instead
      # of raising into the step loop: fallback text is model-controlled, so
      # the same bounded policy as parse_json_args applies.
      #
      # The literal-"\n" rewrite is a REPAIR, not a pre-pass (issue #750):
      # "\n" inside a JSON string value is already a valid escape, and
      # rewriting it to a raw newline made the text invalid — multi-line file
      # content (exactly the arguments a fallback call is most likely to
      # carry) then killed the call. Parse the fragment as-is first; only on
      # a real parse failure does one repaired copy get a retry, and the
      # repair never touches anything inside string literals — it rescues
      # literal "\n" separators the model emitted OUTSIDE strings (after a
      # "```json" opener, between members), where a backslash is invalid JSON
      # anyway.
      module JsonCallFallback
        module_function

        def parse_tool_call(text)
          json_str = json_fragment(text.to_s)
          return nil if json_str.nil? || json_str.empty?

          parse_json_object(json_str, allow_repair: true)
        end

        def json_fragment(text)
          if text.include?("```json")
            text.split("```json").last.to_s.split("```").first.to_s.strip
          elsif text.start_with?("{") && text.end_with?("}")
            text
          end
        end

        # A bare JSON object or a single fenced JSON object IS the whole
        # response; prose that merely embeds a fenced JSON example is not.
        def whole_response_call?(text)
          fragment = json_fragment(text.to_s).to_s
          return false if fragment.empty?

          cleaned = text.to_s.strip
          if cleaned.start_with?("```json")
            cleaned = cleaned.delete_prefix("```json")
            cleaned = cleaned[0...-3].strip if cleaned.end_with?("```")
          end
          cleaned == fragment
        end

        # Plan mode rejects native tool calls, empty text, and whole-response
        # JSON calls; a JSON example inside an otherwise prose plan is valid.
        def plan_format_violation?(text_resp, tool_calls, raw_calls)
          return true if text_resp.to_s.strip.empty?
          return true if raw_calls.is_a?(Array) && !raw_calls.empty?

          !tool_calls.empty? && whole_response_call?(text_resp)
        end

        # A parse failure is the only trigger for the repair retry (and only
        # once): the repaired copy may still be invalid, in which case the
        # second failure stays a nil, never a raise.
        def parse_json_object(json_str, allow_repair:)
          parsed = JSON.parse(json_str)
          parsed.is_a?(Hash) ? parsed : nil
        rescue JSON::ParserError
          return nil unless allow_repair

          repaired = repair_bare_newlines(json_str)
          return nil if repaired == json_str

          parse_json_object(repaired, allow_repair: false)
        end

        # Replace literal "\n" two-char sequences outside JSON string
        # literals with real newlines. Inside a string the backslash copy
        # advances past the escape pair verbatim ("\\n" stays an escaped
        # backslash followed by "n"), so string values can never be corrupted
        # into invalid raw-newline JSON.
        def repair_bare_newlines(json_str)
          out = +""
          in_string = false
          i = 0
          while i < json_str.length
            ch = json_str[i]
            if in_string
              out << ch
              if ch == "\\"
                i += 1
                out << json_str[i] if i < json_str.length
              elsif ch == '"'
                in_string = false
              end
            elsif ch == '"'
              in_string = true
              out << ch
            elsif ch == "\\" && json_str[i + 1] == "n"
              out << "\n"
              i += 1
            else
              out << ch
            end
            i += 1
          end
          out
        end
      end
    end
  end
end
