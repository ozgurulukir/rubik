# frozen_string_literal: true

require "json"
require_relative "../platform"
require_relative "content_blocks"
require_relative "in_band_error"
require_relative "tool_call_id"

module Rubik
  module LLM
    class BaseFormatter
      def self.format_messages(messages)
        new.format_messages(messages)
      end

      def self.format_tools(tools)
        new.format_tools(tools)
      end

      # Parse one streaming event into a `Chunk`. The `event` argument is the
      # `{ type:, data: }` Hash produced by `SSEParser` (SSE providers) or
      # `{ raw: <json-string> }` (NDJSON providers). Returns nil to indicate
      # the event should be skipped (e.g. ping, malformed JSON, comment).
      def self.parse_stream_event(event)
        new.parse_stream_event(event)
      end

      # +capabilities+ is the per-request resolved LLM::Capabilities
      # (issue #886); dialects that need no capability input ignore it.
      def format_messages(messages, capabilities: nil) # rubocop:disable Lint/UnusedMethodArgument -- shared formatter interface
        messages
      end

      def format_tools(tools)
        tools
      end

      # Default: no streaming. Subclasses override.
      def parse_stream_event(_event)
        nil
      end

      # Extract the provider's message from an in-band error payload. Some
      # gateways report failures inside an HTTP 200 body as
      # {"error": "<string>"} or {"error": {"message": "..."}}; both the
      # streaming formatters and the batch providers share this extraction
      # so the two paths surface the same text (issue #744).
      def self.in_band_error_message(error, fallback:)
        message = if error.is_a?(Hash)
                    error["message"] || error[:message] || error.to_s
                  else
                    error.to_s
                  end
        message.to_s.empty? ? fallback : message.to_s
      end

      # In-band errors carry their own severity in status/code/type fields
      # (#910). Shared so every dialect's raise site decides transient vs
      # permanent the same way and failover can switch on a 200-body outage.
      def self.in_band_error_transient?(error)
        Rubik::LLM::InBandError.transient?(error)
      end

      # Canonical replay-validity rule for Anthropic reasoning blocks
      # (issue #888): a block is replayable iff it is a Hash typed
      # "thinking" with a non-empty signature, or "redacted_thinking"
      # with non-empty data (string or symbol keys). The Anthropic
      # replay gate and formatter extraction share this rule so a
      # malformed row cannot pass one layer and earn a permanent
      # provider 400 at the next; session-restore sanitizing uses the
      # wider restorable_reasoning_blocks union below (issue #919).
      def self.valid_reasoning_blocks(blocks)
        return [] unless blocks.is_a?(Array)

        blocks.select { |block| valid_reasoning_block?(block) }
      end

      def self.valid_reasoning_block?(block)
        return false unless block.is_a?(Hash)

        key = case (block["type"] || block[:type]).to_s
              when "thinking" then "signature"
              when "redacted_thinking" then "data"
              else return false
              end
        [block[key], block[key.to_sym]].any? { |value| !value.nil? && !value.to_s.empty? }
      end

      # Restore-validity union (issue #909): Responses reasoning items
      # survive dialogue/session sanitizing alongside Anthropic thinking
      # blocks. Each formatter still narrows to its own dialect on replay
      # (ResponsesFormatter whitelists type "reasoning"; Anthropic
      # extraction uses valid_reasoning_blocks), so accepting the union
      # here cannot leak one dialect's item into the other's request.
      def self.restorable_reasoning_blocks(blocks)
        return [] unless blocks.is_a?(Array)

        blocks.select { |block| valid_reasoning_block?(block) || valid_responses_reasoning_block?(block) }
      end

      def self.valid_responses_reasoning_block?(block)
        return false unless block.is_a?(Hash)
        return false unless (block["type"] || block[:type]).to_s == "reasoning"

        ["id", "encrypted_content", "summary"].any? do |key|
          value = block[key] || block[key.to_sym]
          !value.nil? && !(value.respond_to?(:empty?) && value.empty?)
        end
      end

      protected

      def extract_role(message)
        (message[:role] || message["role"]).to_s
      end

      def extract_content(message)
        message[:content] || message["content"] || ""
      end

      def extract_tool_calls(message)
        message[:tool_calls] || message["tool_calls"]
      end

      # Verbatim reasoning blocks for replay (issue #888), string-keyed for
      # the wire. Only emitted when the resolved profile sets
      # replay_reasoning — the Anthropic formatter is the sole consumer.
      # Only blocks passing the canonical validity rule
      # (BaseFormatter.valid_reasoning_blocks) are emitted; a streamed
      # thinking block whose signature never arrived is dropped here.
      def extract_reasoning_blocks(message, capabilities)
        return [] unless capabilities&.replay_reasoning

        blocks = message[:reasoning_blocks] || message["reasoning_blocks"]
        BaseFormatter.valid_reasoning_blocks(blocks).map do |b|
          b.each_with_object({}) { |(k, v), h| h[k.to_s] = v }
        end
      end

      # First non-empty id spelling on +item+, else +default+ (nil unless
      # the caller supplies a fallback). Empty and whitespace-only strings
      # count as missing (#923): "" is truthy in Ruby, so a plain || chain
      # would leak it to the wire.
      def extract_call_id(item, default = nil)
        return default unless item.is_a?(Hash)

        [:tool_call_id, :call_id, :id].each do |key|
          [key, key.to_s].each do |k|
            value = ToolCallId.present(item[k])
            return value if value
          end
        end
        default
      end

      # Honor top-level strict:true on a pre-formatted passthrough tool by
      # copying it into its wire location: OpenAI nests it under
      # function.strict, Anthropic carries it top-level. Caller hashes are
      # dup'd, never mutated. Key spelling follows the existing key style.
      def passthrough_strict(tool, nested_key)
        strict = tool.key?(:strict) ? tool[:strict] : tool["strict"]
        return tool unless strict == true

        copy = tool.dup
        if nested_key
          fn_key = tool.key?(nested_key) ? nested_key : nested_key.to_s
          fn = tool[fn_key]
          return tool unless fn.is_a?(Hash)

          fn_copy = fn.dup
          fn_copy[fn_copy.keys.any?(String) ? "strict" : :strict] = true
          copy[fn_key] = fn_copy
        else
          copy[tool.keys.any?(String) ? "strict" : :strict] = true
        end
        copy
      end

      # [] is truthy in Ruby but must count as absent: strict providers
      # reject "tool_calls": [] / "content": [] shapes (issue #885).
      def tool_calls_present?(tcs)
        !tcs.nil? && !(tcs.respond_to?(:empty?) && tcs.empty?)
      end

      # An assistant row with neither content nor calls is an empty shell;
      # sending it earns a strict-provider 400, so formatters skip it.
      # Issue #889: an empty Array must count as empty (its to_s never is).
      def empty_assistant_shell?(role, content, tcs)
        role == "assistant" && !tool_calls_present?(tcs) && ContentBlocks.empty?(content)
      end

      # Wire id for a tool-result row (issue #885): an explicit id wins and
      # consumes its pending entry; an id-less row pairs FIFO with the
      # nearest preceding unanswered call; with none pending, a positional
      # fallback suffixed via unique_fallback_id until unique against every
      # id already seen in this history (issue #929).
      def resolve_tool_result_id(message, pending_call_ids, message_index, seen_call_ids)
        explicit = extract_call_id(message)
        if explicit
          idx = pending_call_ids.index(explicit)
          pending_call_ids.delete_at(idx) if idx
          seen_call_ids << explicit
          explicit
        else
          pending = pending_call_ids.shift
          return pending if pending

          unique_fallback_id("call_fmt_#{message_index}_0", seen_call_ids).tap { |id| seen_call_ids << id }
        end
      end

      # Every explicit call/tool-result id in the history, seeded before
      # formatting so a positional fallback cannot collide with a real id
      # anywhere in the history — earlier, already-answered, or later
      # (issue #929).
      def seeded_seen_call_ids(messages)
        seen = Set.new
        Array(messages).each do |m|
          next unless m.is_a?(Hash)

          if extract_role(m) == "tool"
            id = extract_call_id(m)
            seen << id if id
          else
            tcs = extract_tool_calls(m)
            next unless tcs.is_a?(Array)

            tcs.each do |tc|
              next unless tc.is_a?(Hash)

              id = extract_call_id(tc)
              seen << id if id
            end
          end
        end
        seen
      end

      # Wire id for one assistant tool call (issue #929): an explicit id
      # wins; a positional fallback is suffixed until it collides with
      # nothing already emitted in this history. The chosen id is
      # registered in +seen_call_ids+ either way.
      def wire_call_id(tool_call, fallback_base, seen_call_ids)
        call_id = extract_call_id(tool_call) || unique_fallback_id(fallback_base, seen_call_ids)
        seen_call_ids << call_id
        call_id
      end

      def unique_fallback_id(base, seen_call_ids)
        candidate = base
        counter = 1
        while seen_call_ids.include?(candidate)
          counter += 1
          candidate = "#{base}_#{counter}"
        end
        candidate
      end
    end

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
        return [] if messages.nil?

        formatted = []
        pending_call_ids = []
        seen_call_ids = seeded_seen_call_ids(messages)
        messages.each_with_index do |m, idx|
          role = extract_role(m)
          content = extract_content(m)
          tcs = extract_tool_calls(m)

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
                  "name" => tc["tool"] || tc[:tool],
                  "arguments" => args_str
                }
              }
            end
            msg = { "role" => "assistant", "tool_calls" => formatted_tcs }
            msg["content"] = ContentBlocks.translate(content, :openai) unless ContentBlocks.empty?(content)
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
                "content" => ContentBlocks.text_of(content)
              }
            else
              # Tool-native olmayan modeller için prefix'li user mesajı (Plan 85 D-5)
              tool_name = (m[:tool_name] || m["tool_name"]).to_s
              label = tool_name.empty? ? "Tool" : tool_name
              formatted << { "role" => "user", "content" => "[Tool result: #{label}]\n#{ContentBlocks.text_of(content)}" }
            end
          elsif role == "system"
            sys_text = ContentBlocks.text_of(content)
            formatted << if idx.zero? || mid_system_inline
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
              "content" => ContentBlocks.translate(content, :openai)
            }
          end
        end
        formatted
      end

      def format_tools(tools)
        return [] if tools.nil?

        tools.map do |tool|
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

        choices = parsed["choices"] || []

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

        choice = choices[0] || {}
        delta = choice["delta"] || {}
        text = delta["content"] && !delta["content"].to_s.empty? ? delta["content"].to_s : nil

        reasoning = delta["reasoning_content"] || delta["reasoning"] || delta["thought"]
        reasoning_text = reasoning && !reasoning.to_s.empty? ? reasoning.to_s : nil

        tool_deltas = nil
        if delta["tool_calls"] && !delta["tool_calls"].empty?
          tool_deltas = delta["tool_calls"].map do |tc|
            {
              "index" => tc["index"],
              "id" => ToolCallId.present(tc["id"]),
              "name" => tc.dig("function", "name"),
              "arguments_delta" => tc.dig("function", "arguments").to_s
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

    class AnthropicFormatter < BaseFormatter
      def format_messages(messages, capabilities: nil)
        return [] if messages.nil?

        formatted = []
        pending_call_ids = []
        seen_call_ids = seeded_seen_call_ids(messages)
        messages.each_with_index do |m, idx|
          role = extract_role(m)
          content = extract_content(m)
          tcs = extract_tool_calls(m)
          # Issue #888: verbatim reasoning blocks replay only when the
          # resolved profile opts in (replay_reasoning); generic dialects
          # never reach this formatter, and rows without blocks emit none.
          rblocks = extract_reasoning_blocks(m, capabilities)

          if role == "assistant" && (tool_calls_present?(tcs) || !rblocks.empty?)
            content_blocks = []
            content_blocks.concat(rblocks)
            if content.is_a?(Array)
              content_blocks.concat(ContentBlocks.translate(content, :anthropic))
            elsif content && !content.empty?
              content_blocks << { "type" => "text", "text" => content }
            end
            (tcs || []).each_with_index do |tc, call_index|
              # Id-less legacy rows get a positional id (issue #885):
              # deterministic across requests, unique within one history
              # (#929: suffixed past any real id it would collide with).
              call_id = wire_call_id(tc, "call_fmt_#{idx}_#{call_index}", seen_call_ids)
              pending_call_ids << call_id
              content_blocks << {
                "type" => "tool_use",
                "id" => call_id,
                "name" => tc["tool"] || tc[:tool],
                "input" => tc["args"] || tc[:args] || {}
              }
            end
            formatted << { "role" => "assistant", "content" => content_blocks }
          elsif role == "tool"
            call_id = resolve_tool_result_id(m, pending_call_ids, idx, seen_call_ids)
            block = { "type" => "tool_result", "tool_use_id" => call_id, "content" => ContentBlocks.translate(content, :anthropic) }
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

            wire = ContentBlocks.translate(content, :anthropic)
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
        return [] if tools.nil?

        tools.map do |tool|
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
          msg = parsed_err.dig("error", "message") || parsed_err["message"] || "Anthropic streaming error"
          raise ClientError.new(msg, transient: BaseFormatter.in_band_error_transient?(parsed_err["error"] || parsed_err))
        end

        parsed = JSON.parse(data)
        chunk = nil

        case type
        when "content_block_start"
          cb = parsed["content_block"] || {}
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
          delta = parsed["delta"] || {}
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
          usage = parsed["usage"] || parsed.dig("delta", "usage")
          chunk = Chunk.new(usage: usage, raw: parsed)
        when "message_stop"
          chunk = Chunk.new(done: true, raw: parsed)
        when "message_start"
          usage = parsed.dig("message", "usage")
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
    end

    class OllamaFormatter < BaseFormatter
      def format_messages(messages, capabilities: nil) # rubocop:disable Lint/UnusedMethodArgument -- shared formatter interface
        return [] if messages.nil?

        formatted = []
        messages.each do |m|
          # Issue #933: Ollama skips MessageSanitizer upstream, so junk/nil
          # rows must not detonate on row access here (mirrors the
          # ResponsesFormatter Hash guard).
          next unless m.is_a?(Hash)

          role = extract_role(m)
          content = extract_content(m)
          tcs = extract_tool_calls(m)

          if role == "tool"
            tool_name = (m[:tool_name] || m["tool_name"]).to_s
            label = tool_name.empty? ? "Tool" : tool_name
            # Prefix ile modelin tool sonucunu kullanıcı mesajıyla karıştırmaması
            # sağlanır. Ollama native tool calling'i olmayan modeller için açık
            # etiket kritik (Plan 85 D-1).
            prefixed_content = "[Tool result: #{label}]\n#{ContentBlocks.text_of(content)}"
            formatted << {
              "role" => "user",
              "content" => prefixed_content
            }
          elsif role == "assistant" && tool_calls_present?(tcs)
            formatted_tcs = Array(tcs).grep(Hash).map do |tc|
              fn_args = tc["args"] || tc[:args] || {}
              {
                "function" => {
                  "name" => tc["tool"] || tc[:tool],
                  "arguments" => fn_args
                }
              }
            end
            msg = { "role" => "assistant", "tool_calls" => formatted_tcs }
            msg["content"] = ContentBlocks.text_of(content) unless ContentBlocks.empty?(content)
            formatted << msg
          elsif empty_assistant_shell?(role, content, tcs)
            next
          else
            formatted << {
              "role" => role,
              "content" => ContentBlocks.text_of(content)
            }
          end
        end
        formatted
      end

      def format_tools(tools)
        return [] if tools.nil?

        tools.map do |tool|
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
          tool_deltas = chat_msg["tool_calls"].map.with_index do |tc, idx|
            fn = tc["function"] || {}
            delta = { "index" => idx, "id" => ToolCallId.present(tc["id"]), "name" => fn["name"] }
            # Ollama sends complete argument objects, not partial JSON.
            args = fn["arguments"]
            delta["args"] = args if args.is_a?(Hash) || args.is_a?(String)
            delta
          end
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
