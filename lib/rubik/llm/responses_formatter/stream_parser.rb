# frozen_string_literal: true

require "json"
require_relative "../provider"
require_relative "../formatter"
require_relative "../in_band_error"
require_relative "../tool_call_id"
require_relative "response_parser"

module Rubik
  module LLM
    class ResponsesFormatter < BaseFormatter
      # Stateful per-stream SSE event parser and completed/incomplete recovery
      # seam for OpenAI Responses API streams (issue #1245). Each
      # ResponsesFormatter owns a fresh StreamParser instance so emitted-index
      # tracking never leaks across streams.
      class StreamParser
        def initialize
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
            summary = ResponseParser.reasoning_summary_text(item)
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

          text = ResponseParser.message_item_text(item)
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
          parts = ResponseParser.parse_response(response)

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

            msg_text = ResponseParser.message_item_text(item)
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

            summary = ResponseParser.reasoning_summary_text(item)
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

        # Handle SSE `error` / `response.failed` frames before general parsing so
        # empty or truncated payloads raise ClientError instead of being dropped.
        def raise_stream_error!(type, data)
          raise ClientError.new(ResponseParser.in_band_message("empty #{type} event"), transient: false) if data.strip.empty?

          parsed = begin
            JSON.parse(data)
          rescue JSON::ParserError
            raise ClientError.new(ResponseParser.in_band_message(data), transient: InBandError.transient?(data))
          end
          return raise_parsed_stream_error!(parsed) if parsed.is_a?(Hash)

          raise ClientError.new(ResponseParser.in_band_message(parsed), transient: InBandError.transient?(parsed))
        end

        def raise_parsed_stream_error!(parsed)
          # Issue #910 review: a real response.failed event nests the error
          # under "response" ({"response":{"status":"failed","error":...}});
          # classify that envelope too so a 500-shaped failure can switch.
          envelope = parsed["response"].is_a?(Hash) ? parsed["response"] : parsed
          failure = envelope["error"] || parsed["error"] || envelope
          transient = InBandError.transient?(failure) || InBandError.transient?(envelope)
          raise ClientError.new(ResponseParser.in_band_message(failure), transient: transient)
        end
      end
    end
  end
end
