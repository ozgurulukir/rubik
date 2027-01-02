# frozen_string_literal: true

require_relative "../llm/chunk_assembler"
require_relative "../llm/provider_key"
require_relative "provider_recovery"
require_relative "../config_reader"

module Rubik
  module Orchestrator
    # Streaming request execution and chunk-to-response assembly (Plan 54
    # D-6). Stateless collaborator over Loop-held state. Overflow recovery
    # (retry-once after emergency compaction; Interrupt, not being a
    # StandardError, escapes to the shell's console restoration) lives in
    # ProviderRecovery — this class keeps the chunk pipeline and keeps ALL
    # per-attempt state inside the recovered block.
    class StreamManager
      # Plan 87 E-1: state is reached through the ShellDeps façade. Accepts a
      # bare loop for compatibility with existing test doubles (wrapped).
      def initialize(loop_or_deps)
        @deps = ShellDeps.wrap(loop_or_deps)
      end

      def execute_streaming_request(opts)
        # Recovery policy lives in ProviderRecovery; the block owns ALL
        # per-attempt state. `retry` re-yields the block, so a failed
        # attempt's accumulated chunks can never pollute the retried
        # response (the Candidate 03 fix). The config guard mirrors
        # #process_stream_chunk: bare test doubles may not expose config.
        # `attempt_chunks` and `wasted_usage` are hoisted so the rescue can
        # account for the tokens billed on streams that failed mid-flight
        # (issue #810 item 6). with_recovery `retry`s the block on an overflow,
        # so a failed attempt's chunks must be folded into `wasted_usage` at
        # the start of the next yield — resetting alone would lose them.
        attempt_chunks = []
        wasted_usage = { input_tokens: 0, output_tokens: 0 }
        merge_attempt_usage = lambda do
          usage = Rubik::LLM::ChunkAssembler.usage_of(attempt_chunks)
          wasted_usage[:input_tokens] += usage[:input_tokens]
          wasted_usage[:output_tokens] += usage[:output_tokens]
        end
        begin
          result = ProviderRecovery.with_recovery(
            config: @deps.respond_to?(:config) ? @deps.config : nil,
            compact: ->(reason) { @deps.emergency_compact_and_notify!(reason) }
          ) do
            merge_attempt_usage.call unless attempt_chunks.empty? # prior failed attempt
            attempt_chunks = []
            streamed_text = false
            res = @deps.provider.stream_chat(@deps.history, opts) do |chunk|
              @deps.check_cancelled! if @deps.respond_to?(:check_cancelled!)
              attempt_chunks << chunk
              streamed_text = true if process_stream_chunk(chunk)
            end

            if res.is_a?(Enumerator) && attempt_chunks.empty?
              res.each do |chunk|
                @deps.check_cancelled! if @deps.respond_to?(:check_cancelled!)
                attempt_chunks << chunk
                streamed_text = true if process_stream_chunk(chunk)
              end
            end

            @deps.on_step&.call(type: :chunk_end, step: @deps.step_count, max_steps: @deps.max_steps) if streamed_text
            @deps.mark_last_turn_streamed!(streamed_text)
            build_response_from_chunks(attempt_chunks, streamed_text: streamed_text)
          end
          # A successful retry still discarded the earlier attempt's stream.
          record_wasted_stream_usage!(wasted_usage)
          result
        rescue StandardError
          merge_attempt_usage.call unless attempt_chunks.empty? # the final failed attempt
          record_wasted_stream_usage!(wasted_usage)
          raise
        end
      end

      def build_response_from_chunks(accumulated_chunks, streamed_text: false)
        # Plan 61 D-4: assembly moved to Rubik::LLM::ChunkAssembler (shared
        # with BaseProvider#complete); this delegate keeps the historical
        # call signature for tests and any external consumers.
        Rubik::LLM::ChunkAssembler.build(
          accumulated_chunks,
          streamed: streamed_text == true,
          # Issue #878: only providers that genuinely reuse a stream index for
          # a new logical call (lmdeploy/InternLM) split on a changed id at the
          # same index; everyone else merges rotated ids (#876). Bare test
          # doubles without the predicate default to merge.
          split_on_new_id: @deps.provider.respond_to?(:reuses_stream_index_for_new_call?) &&
                           @deps.provider.reuses_stream_index_for_new_call? == true,
          estimate_history: -> { @deps.budget_manager.estimate_tokens_from_history },
          estimate_text: ->(t) { @deps.provider.respond_to?(:estimate_tokens) ? @deps.provider.estimate_tokens(t) : nil },
          on_malformed_args: lambda { |tool_name, fragment|
            @deps.on_step&.call(
              type: :malformed_tool_args, tool: tool_name,
              fragment: fragment.to_s[0, 200],
              step: @deps.step_count, max_steps: @deps.max_steps
            )
          },
          # Issue #881: a likely second same-index call merged into the first
          # slot surfaces on the same diagnostics channel (200-char cap).
          on_suspected_second_call: lambda { |tool_name, fragment|
            @deps.on_step&.call(
              type: :malformed_tool_args, tool: tool_name,
              fragment: fragment.to_s[0, 200],
              step: @deps.step_count, max_steps: @deps.max_steps
            )
          },
          empty_response_context: empty_response_context
        )
      end

      # Forwards HTTPClient retry notifications to the shell's on_step channel
      # as :llm_retry step_info so the REPL prints live retry lines instead of
      # appearing frozen. Custom providers that ignore opts[:on_retry] simply
      # produce no retry output. Loop state is read at invocation time.
      def llm_retry_notifier
        lambda do |attempt, max, reason|
          @deps.on_step&.call(type: :llm_retry, attempt: attempt, max: max, reason: reason,
                              step: @deps.step_count, max_steps: @deps.max_steps)
        end
      end

      private

      # Provider/model/request metadata for the empty-response diagnostic
      # (issue #1390); assembled by ChunkAssembler.build at streaming end.
      # Under FailoverProvider, #name/#model delegate to the primary, so a
      # fallback-produced empty response is attributed to the primary until
      # failover carries the actual producer identity.
      def empty_response_context
        provider = @deps.provider
        {
          provider: provider.respond_to?(:name) && !provider.name.to_s.empty? ? provider.name : Rubik::LLM::ProviderKey.derive(provider),
          model: provider.respond_to?(:model) ? provider.model : nil,
          request: @deps.respond_to?(:history) ? @deps.history : nil
        }
      end

      # Issue #810 item 6: account for the provider-reported tokens on a
      # discarded partial stream so a retry storm is visible in the usage
      # report. No-op when the shell has no ledger (bare test doubles).
      def record_wasted_stream_usage!(usage)
        return if usage.nil?
        return unless usage[:input_tokens].to_i.positive? || usage[:output_tokens].to_i.positive?
        return unless @deps.respond_to?(:shell)

        shell = @deps.shell
        return unless shell.respond_to?(:record_wasted_tokens!)

        shell.record_wasted_tokens!(usage)
      end

      # One chunk, both delivery forms (stream block + Enumerator replay):
      # resolve the reasoning-capture knob, forward deltas as step events,
      # and report whether a text delta was emitted (drives streamed_text
      # and chunk_end).
      def process_stream_chunk(chunk)
        capture_reasoning = if @deps.respond_to?(:safe_config)
                              @deps.safe_config("llm.capture_reasoning", true) != false
                            elsif @deps.respond_to?(:config) && @deps.config.respond_to?(:fetch)
                              Rubik::Config.get(@deps.config, "llm.capture_reasoning", true) != false
                            else
                              true
                            end
        if capture_reasoning &&
           chunk.respond_to?(:reasoning_delta?) && chunk.reasoning_delta? && !chunk.reasoning_delta.to_s.empty?
          @deps.on_step&.call(
            type: :llm_thought_delta,
            delta: chunk.reasoning_delta,
            step: @deps.step_count,
            max_steps: @deps.max_steps
          )
        end
        emitted_text = false
        if chunk.text_delta? && !chunk.text_delta.to_s.empty?
          emitted_text = true
          @deps.on_step&.call(
            type: :chunk,
            delta: chunk.text_delta,
            step: @deps.step_count,
            max_steps: @deps.max_steps
          )
        end
        emitted_text
      end
    end
  end
end
