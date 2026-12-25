# frozen_string_literal: true

require "json"
require_relative "provider"
require_relative "formatter"
require_relative "../text/content_blocks"
require_relative "in_band_error"
require_relative "../log"

module Rubik
  module LLM
    # OpenAI Responses API dialect (issue #887): stateless input items,
    # typed output items, and the typed SSE event stream. History stays
    # Rubik-owned — every request sends the full history with store: false
    # and never uses previous_response_id. Reasoning items replay through
    # the #888 mechanism (reasoning_blocks on the assistant row).
    class ResponsesFormatter < BaseFormatter
      def initialize
        super
        @call_meta = {}
        @tool_output_indexes = {}
        @emitted_text_indexes = Set.new
        @emitted_tool_indexes = Set.new
        @emitted_reasoning_delta_indexes = Set.new
        # Issue #919/#1122: emitted items are tracked per output index, not
        # per type — a completed fallback must recover every item whose
        # own index never streamed a delta or done chunk.
        @emitted_reasoning_indexes = Set.new
      end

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
            blocks = replay_blocks(m, capabilities)
            items.concat(blocks)
            if tcs.empty?
              items << message_item("assistant", content) unless Text::ContentBlocks.empty?(content)
            else
              unless Text::ContentBlocks.empty?(content)
                item = message_item("assistant", content)
                items << item unless item["content"].empty?
              end
              tcs.each_with_index do |tc, call_index|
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

      # SSE event ({type:, data:}) -> Chunk or nil. Unknown events yield a
      # raw-only chunk so usage/finish state still flows to the assembler.
      def parse_stream_event(event)
        type = event[:type].to_s
        data = event[:data].to_s
        raise_stream_error!(type, data) if ["error", "response.failed"].include?(type)
        return nil if data.strip.empty?

        parsed = JSON.parse(data)
        return nil unless parsed.is_a?(Hash)

        effective_type = type == "message" ? parsed["type"].to_s : type
        case effective_type
        when "response.output_text.delta"
          @emitted_text_indexes << (parsed["output_index"] || 0) unless parsed["delta"].to_s.empty?
          Chunk.new(text_delta: parsed["delta"].to_s, raw: parsed)
        when "response.reasoning_summary_text.delta"
          @emitted_reasoning_delta_indexes << (parsed["output_index"] || 0) unless parsed["delta"].to_s.empty?
          Chunk.new(reasoning_delta: parsed["delta"].to_s, raw: parsed)
        when "response.output_item.added"
          output_item_added(parsed)
        when "response.function_call_arguments.delta"
          idx = parsed["output_index"] || 0
          @emitted_tool_indexes << idx
          meta = @call_meta[parsed["item_id"].to_s] || {}
          record_tool_index(meta["call_id"], parsed["output_index"])
          Chunk.new(
            tool_use_delta: {
              "index" => idx,
              "id" => meta["call_id"], "name" => meta["name"],
              "arguments_delta" => parsed["delta"].to_s
            },
            raw: parsed
          )
        when "response.output_item.done"
          output_item_done(parsed)
        when "response.completed", "response.incomplete"
          # Issue #913: incomplete recovers the same way as completed;
          # parse_response emits the incomplete diagnostic from the embedded
          # response's status/incomplete_details.
          completed_chunk(parsed)
        when "response.failed", "error"
          raise_parsed_stream_error!(parsed)
        else
          Chunk.new(raw: parsed)
        end
      rescue JSON::ParserError
        nil
      end

      private

      def output_item_added(parsed)
        item = parsed["item"]
        return Chunk.new(raw: parsed) unless item.is_a?(Hash)
        return Chunk.new(raw: parsed) unless item["type"] == "function_call"

        call_id = ToolCallId.present(item["call_id"]) || ToolCallId.present(item["id"])
        @call_meta[item["id"].to_s] = { "call_id" => call_id, "name" => item["name"] }
        record_tool_index(call_id, parsed["output_index"])
        idx = parsed["output_index"] || 0
        Chunk.new(
          tool_use_delta: { "index" => idx, "id" => call_id, "name" => item["name"], "arguments_delta" => "" },
          raw: parsed
        )
      end

      def output_item_done(parsed)
        item = parsed["item"]
        return Chunk.new(raw: parsed) unless item.is_a?(Hash)

        idx = parsed["output_index"] || 0
        case item["type"]
        when "reasoning" then reasoning_done_chunk(item, idx, parsed)
        when "function_call" then function_call_done_chunk(item, idx, parsed)
        when "message" then message_done_chunk(item, idx, parsed)
        else Chunk.new(raw: parsed)
        end
      end

      def reasoning_done_chunk(item, idx, parsed)
        block = item.each_with_object({}) { |(k, v), h| h[k.to_s] = v }
        @emitted_reasoning_indexes << idx
        reasoning_delta = nil
        unless @emitted_reasoning_delta_indexes.include?(idx)
          summary = reasoning_summary_text(item)
          unless summary.empty?
            reasoning_delta = summary
            @emitted_reasoning_delta_indexes << idx
          end
        end
        Chunk.new(reasoning_delta: reasoning_delta, reasoning_block: { "index" => idx, "block" => block }, raw: parsed)
      end

      def function_call_done_chunk(item, idx, parsed)
        @emitted_tool_indexes << idx
        call_id = ToolCallId.present(item["call_id"]) || ToolCallId.present(item["id"])
        @call_meta[item["id"].to_s] = { "call_id" => call_id, "name" => item["name"] }
        record_tool_index(call_id, idx)
        delta = { "index" => idx, "id" => call_id, "name" => item["name"] }
        arguments = item["arguments"]
        # Wholesale overwrite: the assembler replaces streamed args_json
        # with a wholesale "args" value, so a complete done item cannot
        # duplicate or corrupt arguments already streamed via deltas.
        delta["args"] = arguments if arguments.is_a?(Hash) || (arguments.is_a?(String) && !arguments.empty?)
        Chunk.new(tool_use_delta: delta, raw: parsed)
      end

      def message_done_chunk(item, idx, parsed)
        return Chunk.new(raw: parsed) if @emitted_text_indexes.include?(idx)

        text = message_item_text(item)
        return Chunk.new(raw: parsed) if text.empty?

        @emitted_text_indexes << idx
        Chunk.new(text_delta: text, raw: parsed)
      end

      # response.completed is the terminator. Gateways that only send it
      # (no deltas / no output_item.done) would otherwise lose every
      # output, so recover the missing pieces from the embedded response
      # — but only for output indexes nothing was emitted for yet, so
      # streamed text/tool/reasoning is never duplicated (#919/#1122).
      def completed_chunk(parsed)
        response = parsed["response"].is_a?(Hash) ? parsed["response"] : {}
        usage = response["usage"].is_a?(Hash) ? response["usage"] : {}
        parts = parse_response(response)

        text_delta = recover_completed_text(response)

        tool_deltas = parts[:tool_calls].empty? ? nil : completed_tool_deltas(response, parts[:tool_calls])

        reasoning_delta = recover_completed_reasoning_delta(response)

        # Issue #909: recover every reasoning block at its own output index,
        # not just the first, so a multi-message stream can replay all items.
        # Issue #919: suppression is per-index — an item that streamed its
        # done chunk is skipped, but later items that never streamed are
        # still recovered instead of being dropped with the first.
        reasoning_blocks = nil
        unless parts[:reasoning_blocks].empty?
          positions = completed_reasoning_positions(response)
          recovered = parts[:reasoning_blocks].each_with_index.filter_map do |block, i|
            pos = positions[i] || i
            next if @emitted_reasoning_indexes.include?(pos)

            @emitted_reasoning_indexes << pos
            { "index" => pos, "block" => block }
          end
          reasoning_blocks = recovered unless recovered.empty?
        end

        Chunk.new(
          text_delta: text_delta, tool_use_delta: tool_deltas, usage: usage, done: true, raw: parsed,
          reasoning_delta: reasoning_delta, reasoning_blocks: reasoning_blocks
        )
      end

      def recover_completed_text(response)
        text_parts = []
        Array(response["output"]).each_with_index do |item, pos|
          next unless item.is_a?(Hash) && item["type"] == "message"
          next if @emitted_text_indexes.include?(pos)

          msg_text = message_item_text(item)
          next if msg_text.empty?

          @emitted_text_indexes << pos
          text_parts << msg_text
        end
        text_parts.empty? ? nil : text_parts.join
      end

      def recover_completed_reasoning_delta(response)
        thought_parts = []
        Array(response["output"]).each_with_index do |item, pos|
          next unless item.is_a?(Hash) && item["type"] == "reasoning"
          next if @emitted_reasoning_delta_indexes.include?(pos)

          summary = reasoning_summary_text(item)
          next if summary.empty?

          @emitted_reasoning_delta_indexes << pos
          thought_parts << summary
        end
        thought_parts.empty? ? nil : thought_parts.join("\n")
      end

      def completed_tool_deltas(response, tool_calls)
        positions = completed_output_positions(response)
        recovered = tool_calls.each_with_index.filter_map do |tc, i|
          pos = positions[tc["id"].to_s] || @tool_output_indexes[tc["id"].to_s] || i
          next if @emitted_tool_indexes.include?(pos)

          @emitted_tool_indexes << pos
          args_value = tc["malformed_args"] || tc["args"]
          {
            "index" => pos,
            "id" => ToolCallId.present(tc["id"]), "name" => tc["tool"], "args" => args_value
          }
        end
        recovered.empty? ? nil : recovered
      end

      # Output-array position of every reasoning item, in order, so the
      # completed/incomplete fallback can key each recovered block to the
      # slot the streaming path would have used (#909).
      def completed_reasoning_positions(response)
        Array(response["output"]).each_with_index.filter_map do |item, pos|
          pos if item.is_a?(Hash) && item["type"] == "reasoning"
        end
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

      # Output-array position per function_call call_id: the wire
      # output_index of an item is its position in response.output, so
      # recovered wholesale deltas land on the same assembler slot an
      # earlier added/delta event opened instead of minting a duplicate slot.
      def completed_output_positions(response)
        positions = {}
        Array(response["output"]).each_with_index do |item, pos|
          next unless item.is_a?(Hash)

          next unless item["type"] == "function_call"

          call_id = ToolCallId.present(item["call_id"]) || ToolCallId.present(item["id"])
          positions[call_id.to_s] = pos unless call_id.nil?
        end
        positions
      end

      def record_tool_index(call_id, output_index)
        return if call_id.nil? || call_id.to_s.empty?

        @tool_output_indexes[call_id.to_s] = output_index || 0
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

      def error_present?(error)
        !error.nil? && error != false && !(error.respond_to?(:empty?) && error.empty?)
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

      # Handle SSE `error` / `response.failed` frames before general parsing so
      # empty or truncated payloads raise ClientError instead of being dropped.
      def raise_stream_error!(type, data)
        raise ClientError.new(in_band_message("empty #{type} event"), transient: false) if data.strip.empty?

        parsed = begin
          JSON.parse(data)
        rescue JSON::ParserError
          raise ClientError.new(in_band_message(data), transient: InBandError.transient?(data))
        end
        return raise_parsed_stream_error!(parsed) if parsed.is_a?(Hash)

        raise ClientError.new(in_band_message(parsed), transient: InBandError.transient?(parsed))
      end

      def raise_parsed_stream_error!(parsed)
        # Issue #910 review: a real response.failed event nests the error
        # under "response" ({"response":{"status":"failed","error":...}});
        # classify that envelope too so a 500-shaped failure can switch.
        envelope = parsed["response"].is_a?(Hash) ? parsed["response"] : parsed
        failure = envelope["error"] || parsed["error"] || envelope
        transient = InBandError.transient?(failure) || InBandError.transient?(envelope)
        raise ClientError.new(in_band_message(failure), transient: transient)
      end

      def in_band_message(error)
        detail = error.is_a?(Hash) ? (error["message"] || error["code"] || error.inspect) : error.to_s
        "OpenAI Responses error: #{detail}"
      end
    end
  end
end
