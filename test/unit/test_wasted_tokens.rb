# frozen_string_literal: true

require_relative "../test_helper"

# Issue #810 item 6: tokens billed on a stream that failed mid-flight are
# discarded (never added to total_tokens). They must be accounted as wasted so
# a retry storm is visible in the usage report instead of inferred.
class TestWastedTokens < Minitest::Test
  # Anthropic-style split usage: input_tokens arrive on one chunk, output on
  # another; a naive replace would drop the earlier field.
  def test_usage_of_merges_partial_reported_usage
    chunks = [
      Rubik::LLM::Chunk.new(usage: { input_tokens: 120 }),
      Rubik::LLM::Chunk.new(text_delta: "hi"),
      Rubik::LLM::Chunk.new(usage: { output_tokens: 45 }, done: true)
    ]

    usage = Rubik::LLM::ChunkAssembler.usage_of(chunks)

    assert_equal 120, usage[:input_tokens]
    assert_equal 45, usage[:output_tokens]
  end

  def test_usage_of_ignores_estimate_free_chunks
    assert_equal({ input_tokens: 0, output_tokens: 0 },
                 Rubik::LLM::ChunkAssembler.usage_of([Rubik::LLM::Chunk.new(text_delta: "no usage")]))
  end

  # A provider that streams one usage-bearing chunk and then aborts.
  class MidStreamAbortProvider < Rubik::LLM::BaseProvider
    def stream_chat(_messages, _opts = {}, &block)
      block.call(Rubik::LLM::Chunk.new(text_delta: "partial "))
      block.call(Rubik::LLM::Chunk.new(usage: { input_tokens: 300, output_tokens: 20 }))
      raise Rubik::LLM::ClientError.new("stream aborted", transient: true)
    end
  end

  # A provider whose first (overflow) attempt bills tokens then fails; the
  # overflow recovery retries and the second attempt succeeds.
  class OverflowThenSuccessProvider < Rubik::LLM::BaseProvider
    def initialize
      super
      @calls = 0
    end

    def stream_chat(_messages, _opts = {}, &block)
      @calls += 1
      if @calls == 1
        block.call(Rubik::LLM::Chunk.new(usage: { input_tokens: 111, output_tokens: 11 }))
        raise Rubik::LLM::ClientError.new("prompt is too long", transient: false)
      end
      block.call(Rubik::LLM::Chunk.new(text_delta: "recovered", usage: { input_tokens: 5, output_tokens: 2 }))
      []
    end
  end

  class ShellLedger
    include Rubik::REPL::WastedTokens
  end

  class LoopWithShell
    attr_accessor :step_count, :max_steps, :history, :last_turn_streamed,
                  :config, :context_limit, :max_output_tokens, :total_tokens,
                  :context_warning_emitted
    attr_reader :provider, :on_step, :budget_manager, :shell

    def initialize(provider:, shell:)
      @provider = provider
      @shell = shell
      @step_count = 1
      @max_steps = 40
      @history = []
      @total_tokens = { input: 0, output: 0 }
      @last_turn_streamed = false
      @context_warning_emitted = false
      @config = nil
      @context_limit = 32_768
      @max_output_tokens = 4_096
      @budget_manager = Object.new.tap { |o| o.define_singleton_method(:estimate_tokens_from_history) { 100 } }
    end

    def mark_last_turn_streamed!(value)
      @last_turn_streamed = value
    end

    def emergency_compact_and_notify!(_reason); end
  end

  def test_failed_stream_records_wasted_tokens_on_the_shell
    shell = ShellLedger.new
    loop_obj = LoopWithShell.new(provider: MidStreamAbortProvider.new, shell: shell)
    manager = Rubik::Orchestrator::StreamManager.new(loop_obj)

    assert_raises(Rubik::LLM::ClientError) { manager.execute_streaming_request({}) }

    assert_equal({ input: 300, output: 20 }, shell.wasted_tokens,
                 "the discarded attempt's reported tokens are accounted as wasted")
  end

  def test_overflow_retry_records_the_discarded_first_attempt
    shell = ShellLedger.new
    loop_obj = LoopWithShell.new(provider: OverflowThenSuccessProvider.new, shell: shell)
    manager = Rubik::Orchestrator::StreamManager.new(loop_obj)

    manager.execute_streaming_request({})

    assert_equal({ input: 111, output: 11 }, shell.wasted_tokens,
                 "the first attempt's billed tokens survive the internal overflow retry")
  end

  def test_usage_of_folds_cache_tokens_into_input
    chunks = [Rubik::LLM::Chunk.new(usage: { input_tokens: 10, cache_read_input_tokens: 90,
                                             cache_creation_input_tokens: 5, output_tokens: 7 })]

    usage = Rubik::LLM::ChunkAssembler.usage_of(chunks)

    assert_equal 105, usage[:input_tokens], "cached prompt tokens count as billed input"
    assert_equal 7, usage[:output_tokens]
  end

  def test_wasted_tokens_accumulate_across_failures
    shell = ShellLedger.new
    shell.record_wasted_tokens!(input_tokens: 100, output_tokens: 10)
    shell.record_wasted_tokens!(input_tokens: 50, output_tokens: 5)

    assert_equal({ input: 150, output: 15 }, shell.wasted_tokens)
  end
end
