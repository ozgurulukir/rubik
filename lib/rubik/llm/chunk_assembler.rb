# frozen_string_literal: true

# Red-team: JSON.parse is used in the args paths; without this require a
# standalone load (or any load order where json is not yet loaded) turns
# every parse into a NameError that the StandardError rescue silently
# converts to empty args — tool arguments vanish without a trace.
require "json"

require_relative "provider"

module Rubik
  module LLM
    class Chunk
      # Incremental, single-pass assembler (Plan 87 E-2, carrying Plan 86
      # D-1): each pushed chunk updates O(1) accumulators — text/thought
      # buffers, tool-call slots, last-writer-wins usage/raw/finish state —
      # so batch callers never buffer the chunk list. #finish produces the
      # exact Response the multi-pass ChunkAssembler.build produces; the
      # equivalence is pinned by the golden snapshots and the build ↔
      # incremental equivalence test in test_chunk_assembler.rb.
      #
      # Known accepted divergence (same class as Red-team B3): build runs
      # the tool_use_delta pass over ALL chunks before the raw pass, while
      # push interleaves both per chunk. For same-index tool calls arriving
      # as one raw message and one delta with DIFFERENT ids, the resulting
      # slot order may differ; runtime matching is by call id, not order.
      class Assembler
        # split_on_new_id: only providers that genuinely reuse a stream
        # index for a NEW logical call (lmdeploy/InternLM, Plan 85) opt in
        # via BaseProvider#reuses_stream_index_for_new_call? (#878). Default
        # false merges a rotated id at the same index into the base slot
        # (#876: one index per call, stable-or-rotating id for the call).
        def initialize(split_on_new_id: false, on_suspected_second_call: nil)
          @split_on_new_id = split_on_new_id == true
          @on_suspected_second_call = on_suspected_second_call
          @text = +""
          @thought = +""
          @reasoning_blocks_map = {}
          @tool_calls_map = {}
          @last_usage = nil
          @last_raw = nil
          @finish_raw = nil
          @pushed = false
        end

        # Whether any chunk reached the assembler (used by #complete to
        # decide the Enumerator drain fallback).
        def pushed?
          @pushed
        end

        def push(chunk)
          @pushed = true
          @text << chunk.text_delta.to_s unless chunk.text_delta.nil?
          @thought << chunk.reasoning_delta.to_s if chunk.respond_to?(:reasoning_delta?) && chunk.reasoning_delta? && !chunk.reasoning_delta.nil?
          accumulate_reasoning_block(chunk.reasoning_block) if chunk.respond_to?(:reasoning_block) && chunk.reasoning_block.is_a?(Hash)

          deltas = chunk.tool_use_delta
          unless deltas.nil?
            deltas_array = deltas.is_a?(Array) ? deltas : [deltas]
            deltas_array.each { |d| process_tool_delta(d) }
          end

          process_raw_tool_calls(chunk.raw) if chunk.raw.is_a?(Hash)

          @last_usage = merge_usage(chunk.usage)
          @last_raw = chunk.raw if chunk.raw && !chunk.raw.empty?
          @finish_raw = chunk.raw if chunk.raw.is_a?(Hash) && extract_finish_value(chunk.raw)
          self
        end

        def finish(streamed: false, estimate_history: nil, estimate_text: nil, on_malformed_args: nil)
          tool_calls, degenerate = parsed_tool_calls_with_degenerate(on_malformed_args)
          @text = append_degenerate_text(degenerate)
          final_usage = resolve_usage(@text, estimate_history, estimate_text)

          Rubik::LLM::Response.new(
            text: @text,
            usage: final_usage,
            raw: promoted_raw,
            tool_calls: tool_calls,
            streamed: streamed == true,
            thought: @thought.empty? ? nil : @thought,
            reasoning_blocks: assembled_reasoning_blocks
          )
        end

        private

        def process_tool_delta(delta)
          return unless delta.is_a?(Hash)

          base_idx = delta["index"] || delta[:index] || 0
          d_id = delta["id"] || delta[:id]
          d_tool = delta["tool"] || delta[:tool] || delta["name"] || delta[:name]

          key = resolve_slot(base_idx, d_id)
          args_delta = (delta["arguments_delta"] || delta[:arguments_delta]).to_s
          wholesale = delta["args"] || delta[:args]
          notify_suspected_second_call(key, d_id, d_tool, args_delta: args_delta, wholesale: wholesale)
          @tool_calls_map[key]["id"] ||= d_id
          @tool_calls_map[key]["tool"] ||= d_tool
          @tool_calls_map[key]["args_json"] += args_delta if delta["arguments_delta"] || delta[:arguments_delta]
          @tool_calls_map[key]["args"] = wholesale if wholesale
        end

        def process_raw_tool_calls(raw)
          if raw["type"] == "content_block_start" && raw["content_block"].is_a?(Hash)
            cb = raw["content_block"]
            if cb["type"] == "tool_use"
              key = resolve_slot(raw["index"] || 0, cb["id"])
              @tool_calls_map[key]["id"] ||= cb["id"]
              @tool_calls_map[key]["tool"] ||= cb["name"]
            end
          end

          return unless raw["message"] && raw["message"]["tool_calls"].is_a?(Array)

          raw["message"]["tool_calls"].each_with_index do |tc, idx|
            fn = tc["function"] || {}
            key = resolve_slot(idx, tc["id"])
            notify_suspected_second_call(key, tc["id"], fn["name"], args_delta: fn["arguments"].to_s, wholesale: nil)
            @tool_calls_map[key]["id"] ||= tc["id"]
            @tool_calls_map[key]["tool"] ||= fn["name"]
            @tool_calls_map[key]["args"] ||= fn["arguments"]
          end
        end

        # Red-team B2: üç montaj yolu (tool_use_delta, content_block_start, raw
        # message) aynı slot-çözme mantığını kullansın. Aynı index üzerinde dolu ve
        # farklı bir id görüldüğünde ayrı bir slot açılır: InternLM/lmdeploy ve bazı
        # stream'ler aynı index'i yeni bir logical call için yeniden kullanabilir;
        # katıştırmak arguments'ları karıştırıp bozuk JSON'a yol açar. Boş/nil id bir
        # call'ı tanımlamaz — split'i tetiklemez.
        #
        # Issue #878 gating: split yalnızca @split_on_new_id (provider'ın
        # reuses_stream_index_for_new_call? capability'si) true ise açılır.
        # Varsayılan false (#876): aynı index'te değişen id, aynı logical
        # call'ın döndürülmüş id'sidir — base slot'ta birleşir (ilk id kazanır,
        # args_json parçaları arka arkaya eklenir). Yalnızca lmdeploy/InternLM
        # gerçekten aynı index'i yeni call için yeniden kullanır.
        #
        # Red-team notları (bilinen sınırlar):
        # - B3: `tool_calls_map` insertion-order üretir; interleaved delta sırası
        #   `values` sırasını değiştirebilir. Runtime'da zararsızdır çünkü sonraki
        #   eşleşme call id/tool_call_id üzerindendir, sıra değil.
        # - B4: aynı index üzerinde id'siz iki FARKLI call ayırt edilemez (bilgi
        #   yok). lmdeploy her call'a en az bir id ya da benzersiz index verdiği
        #   sürece oluşmaz.
        # - B5: composite key `"#{base_idx}:#{d_id}"`; d_id içinde ':' olsa bile
        #   farklı key'ler ayrı kalır (çakışma yok, çünkü tam-string eşleşmesi).
        def resolve_slot(base_idx, d_id)
          key = base_idx
          if @split_on_new_id && @tool_calls_map.key?(base_idx) &&
             !d_id.nil? && !d_id.to_s.empty? &&
             !@tool_calls_map[base_idx]["id"].nil? &&
             @tool_calls_map[base_idx]["id"] != d_id
            key = "#{base_idx}:#{d_id}"
          end
          @tool_calls_map[key] ||= { "id" => nil, "tool" => nil, "args_json" => "", "args" => nil }
          key
        end

        # Issue #881: under the default merge polarity a genuinely second
        # same-index call is silently concatenated into the first. Surface a
        # diagnostic (observability only — dispatch still merges, first
        # id/tool win) when the incoming delta looks like a new call: changed
        # id with a different tool, a fresh "{" after the slot's args already
        # parse as a complete object, or a wholesale args hash overwriting a
        # non-empty slot. Fires once per slot; legit rotation (same tool,
        # incomplete args) stays silent.
        def notify_suspected_second_call(key, new_id, new_tool, args_delta:, wholesale:)
          return if @split_on_new_id

          slot = @tool_calls_map[key]
          return unless slot && !slot["_second_call_noted"]
          return unless slot["id"] || slot["tool"] || slot["args"] || !slot["args_json"].to_s.strip.empty?

          present = ->(v) { !v.nil? && !v.to_s.empty? }
          changed_tool = present.call(new_id) && present.call(slot["id"]) && slot["id"] != new_id &&
                         present.call(new_tool) && present.call(slot["tool"]) && slot["tool"] != new_tool
          # Same call echoed via a second channel (delta + raw both carrying
          # the same id/tool with complete args) is not a second call: gate
          # fresh/overwrite on not-same-call so the echo stays silent.
          # changed_tool already implies a different call.
          same_call = present.call(new_id) && present.call(slot["id"]) && slot["id"] == new_id &&
                      (!present.call(new_tool) || !present.call(slot["tool"]) || slot["tool"] == new_tool)
          fresh = !same_call && args_delta.lstrip.start_with?("{") && complete_json_object?(slot["args_json"])
          overwrite = !same_call && !wholesale.nil? && (slot["args"] || !slot["args_json"].to_s.strip.empty?)
          return unless changed_tool || fresh || overwrite

          slot["_second_call_noted"] = true
          fragment = args_delta.empty? ? wholesale.to_s : args_delta
          tool = slot["tool"] || new_tool
          if @on_suspected_second_call
            begin
              @on_suspected_second_call.call(tool, fragment)
            rescue StandardError => e
              Rubik::Log.warn(:llm, "suspected-second-call callback failed: #{e.message}") if defined?(Rubik::Log)
            end
          elsif defined?(Rubik::Log)
            Rubik::Log.warn(:llm, "suspected second tool call merged at same stream index (tool=#{tool}); " \
                                  "arguments fragment: #{fragment.to_s[0, 200]}")
          end
        end

        def complete_json_object?(str)
          JSON.parse(str.to_s.strip).is_a?(Hash)
        rescue JSON::ParserError
          false
        end

        # Issue #888: accumulate verbatim reasoning fragments per
        # content-block index (block start / thinking delta / signature
        # delta) so the finished Response carries replayable blocks.
        def accumulate_reasoning_block(fragment)
          idx = fragment["index"] || fragment[:index] || 0
          start = fragment["block"] || fragment[:block]
          if start.is_a?(Hash) && ["thinking", "redacted_thinking", "reasoning"].include?(start["type"] || start[:type])
            block = start.each_with_object({}) { |(k, v), h| h[k.to_s] = v }
            block["thinking"] ||= +"" if block["type"] == "thinking"
            block["signature"] ||= +"" if block["type"] == "thinking"
            @reasoning_blocks_map[idx] = block
            return
          end

          block = @reasoning_blocks_map[idx]
          return unless block && block["type"] == "thinking"

          block["thinking"] = "#{block['thinking']}#{fragment['thinking_delta'] || fragment[:thinking_delta]}" if fragment["thinking_delta"] || fragment[:thinking_delta]
          block["signature"] = "#{block['signature']}#{fragment['signature_delta'] || fragment[:signature_delta]}" if fragment["signature_delta"] || fragment[:signature_delta]
        end

        def assembled_reasoning_blocks
          @reasoning_blocks_map.keys.sort_by { |k| reasoning_block_sort_key(k) }.map { |k| @reasoning_blocks_map[k] }
        end

        # Integer / numeric-string indexes sort numerically (index 10 must
        # not precede index 2); anything else falls back to string order
        # after the numeric keys.
        def reasoning_block_sort_key(key)
          str = key.to_s
          str.match?(/\A-?\d+\z/) ? [0, str.to_i, str] : [1, 0, str]
        end

        def parsed_tool_calls_with_degenerate(on_malformed_args)
          parsed_tool_calls = @tool_calls_map.values.map do |tc_data|
            args = tc_data["args"]
            malformed = nil
            if args.nil?
              args_str = tc_data["args_json"].strip
              if args_str.empty?
                args = {}
              else
                begin
                  parsed = JSON.parse(args_str)
                  if parsed.is_a?(Hash)
                    args = parsed
                  else
                    args = {}
                    malformed = args_str
                  end
                rescue JSON::ParserError
                  on_malformed_args&.call(tc_data["tool"], args_str)
                  args = {}
                  malformed = args_str
                end
              end
            elsif args.is_a?(String)
              begin
                parsed = JSON.parse(args)
                if parsed.is_a?(Hash)
                  args = parsed
                else
                  malformed = args
                  args = {}
                end
              rescue JSON::ParserError
                on_malformed_args&.call(tc_data["tool"], args)
                malformed = args
                args = {}
              end
            elsif !args.is_a?(Hash)
              malformed = args.to_s
              args = {}
            end

            row = {
              # No provider id → nil, never a random mint (issue #885):
              # the orchestrator normalizer mints turn-unique ids, and a
              # random id here could collide and dedupe-drop a real call.
              "id" => tc_data["id"],
              "tool" => tc_data["tool"],
              "args" => args || {}
            }
            # Issue #55 3.4: the executor turns this marker into the
            # model-visible error row quoting the rejected payload — the
            # degrade must not be silent at both layers.
            row["malformed_args"] = malformed if malformed
            row
          end
          # Duplicate-id guard: the same provider call id can reach two slots
          # (gateway emits it at two stream indexes, or the delta/raw channels
          # disagree on the shared index). Strict Responses-style gateways
          # reject the turn with "Duplicate function_call_output for call_id"
          # because each function_call must have exactly one output — the
          # first slot wins, later duplicates are dropped.
          seen_ids = {}
          parsed_tool_calls.select! do |tc|
            id = tc["id"]
            next true if id.nil? || id.to_s.empty?
            next false if seen_ids.key?(id)

            seen_ids[id] = true
            true
          end
          # Red-team B1: tool name'siz yarım call'ı sessizce silmek, üretilmiş
          # arguments'ı da yok eder ve (text boşken) "Empty response from model"a
          # yol açabilir. Arguments'ı metne bağlayarak bilgiyi koruyor ve modelin
          # boş olmayan bir yanıt görmesini sağlıyoruz; gerçekten boş call'lar elenir.
          degenerate = []
          parsed_tool_calls = parsed_tool_calls.reject do |tc|
            if tc["tool"].nil? || tc["tool"].to_s.empty?
              args = tc["args"]
              degenerate << args if args.is_a?(Hash) && !args.empty?
              true
            else
              false
            end
          end
          [parsed_tool_calls, degenerate]
        end

        def append_degenerate_text(degenerate)
          return @text if degenerate.empty?

          appended = degenerate.map { |a| "[Incomplete tool call — arguments: #{a.to_json}]" }.join(" ")
          @text.to_s.empty? ? appended : "#{@text}\n#{appended}"
        end

        # Streaming providers emit usage in pieces: Anthropic's message_start
        # carries input_tokens while message_delta carries only output_tokens.
        # Replacing the hash would drop the earlier field, so merge partial
        # hashes (normalized to symbol keys) and let later chunks win per key.
        def merge_usage(incoming)
          return @last_usage if incoming.nil? || incoming.empty?

          normalized = incoming.each_with_object({}) { |(key, value), out| out[key.to_sym] = value }
          (@last_usage || {}).merge(normalized)
        end

        def resolve_usage(text, estimate_history, estimate_text)
          usage = @last_usage || {}
          in_tokens = usage[:input_tokens] || usage["input_tokens"]
          out_tokens = usage[:output_tokens] || usage["output_tokens"]

          in_tokens ||= estimate_history.respond_to?(:call) ? estimate_history.call : nil
          out_tokens = estimate_text.call(text) || (text.length / 4.0).ceil if out_tokens.nil? && estimate_text.respond_to?(:call)

          return {} unless in_tokens || out_tokens

          resolved = { input_tokens: in_tokens || 0, output_tokens: out_tokens || 0 }
          # Anthropic reports cached prompt tokens separately from
          # input_tokens; carry them so budget accounting can sum them.
          cache_read = usage[:cache_read_input_tokens] || usage["cache_read_input_tokens"]
          cache_creation = usage[:cache_creation_input_tokens] || usage["cache_creation_input_tokens"]
          resolved[:cache_read_input_tokens] = cache_read if cache_read
          resolved[:cache_creation_input_tokens] = cache_creation if cache_creation
          resolved
        end

        def promoted_raw
          last_raw = @last_raw.is_a?(Hash) ? @last_raw : {}
          if @finish_raw.is_a?(Hash) && !extract_finish_value(last_raw)
            last_raw = last_raw.dup
            finish_val = @finish_raw["finish_reason"] || choice_finish_value(@finish_raw)
            last_raw["finish_reason"] = finish_val if finish_val
            stop_val = @finish_raw["stop_reason"] || delta_stop_value(@finish_raw)
            last_raw["stop_reason"] = stop_val if stop_val
            last_raw["done_reason"] = @finish_raw["done_reason"] if @finish_raw["done_reason"]
          end
          last_raw
        end

        def choice_finish_value(raw)
          choices = raw["choices"]
          choices[0]["finish_reason"] if choices.is_a?(Array) && choices[0].is_a?(Hash)
        end

        def delta_stop_value(raw)
          delta = raw["delta"]
          delta["stop_reason"] if delta.is_a?(Hash)
        end

        def extract_finish_value(raw)
          return nil unless raw.is_a?(Hash)

          raw["finish_reason"] || choice_finish_value(raw) || raw["stop_reason"] || delta_stop_value(raw) || raw["done_reason"]
        end
      end
    end

    # Assembles a final Response from accumulated stream Chunks (Plan 61
    # D-4). Single source of truth shared by Orchestrator::StreamManager
    # (live agent loop) and BaseProvider#complete (batch fallback for
    # stream-only providers), so both paths produce identical text,
    # tool_calls and usage — assembly is provider-agnostic *given* the
    # split_on_new_id capability flag resolved at the BaseProvider/
    # StreamManager edge (#878).
    #
    # Optional callbacks:
    #   estimate_history::  ->( ) { Integer }   input-token fallback (loop history estimate)
    #   estimate_text::     ->(text) { Integer } output-token fallback (provider estimator)
    #   on_malformed_args:: ->(tool_name, fragment) — D-10 diagnostics for
    #   tool-call arguments that arrived truncated/unparseable; the call
    #   still executes with {} args so the model sees the tool's complaint.
    module ChunkAssembler
      module_function

      # Plan 87 E-2: build feeds the chunk list through the incremental
      # Chunk::Assembler — one assembly logic, two consumption styles.
      def build(chunks, streamed: false, estimate_history: nil, estimate_text: nil, on_malformed_args: nil, split_on_new_id: false, on_suspected_second_call: nil)
        assembler = Chunk::Assembler.new(split_on_new_id: split_on_new_id, on_suspected_second_call: on_suspected_second_call)
        chunks.each { |chunk| assembler.push(chunk) }
        assembler.finish(
          streamed: streamed,
          estimate_history: estimate_history,
          estimate_text: estimate_text,
          on_malformed_args: on_malformed_args
        )
      end

      # Issue #810 item 6: provider-reported usage from a (possibly partial)
      # chunk list, with NO estimate fallback. Used to account for the tokens
      # already billed on a stream that failed mid-flight and was discarded —
      # estimates would inflate the wasted figure, so only real counts count.
      def usage_of(chunks)
        merged = {}
        Array(chunks).each do |chunk|
          usage = chunk.respond_to?(:usage) ? chunk.usage : nil
          next if usage.nil? || usage.empty?

          # Ignore nil so a later usage-bearing chunk cannot blank a field an
          # earlier chunk already reported.
          usage.each { |key, value| merged[key.to_sym] = value unless value.nil? }
        end
        # Anthropic's `input_tokens` EXCLUDES cached content; the cached counts
        # are billed input too, so fold them into the reported input total.
        input = merged[:input_tokens].to_i +
                merged[:cache_read_input_tokens].to_i +
                merged[:cache_creation_input_tokens].to_i
        { input_tokens: input, output_tokens: merged[:output_tokens].to_i }
      end
    end
  end
end
