# frozen_string_literal: true

require_relative "../test_helper"
require_relative "../../lib/rubik/orchestrator/goal_registry"
require_relative "../../lib/rubik/orchestrator/goal_state"
require_relative "../../lib/rubik/runtime/context"

# Issue #820: a goal that suspends on a transient provider error must
# auto-resume through the existing in-process resume seam (bounded by
# llm.max_transient_auto_continues) instead of waiting for a typed
# `!goal resume`. A non-transient suspension stays honestly suspended.
class TestGoalTransientAutoResume < Minitest::Test
  GS = Rubik::Orchestrator::GoalSession

  Supervisor = Struct.new(:dispatched_count, :root_dir, keyword_init: true)

  # A runtime manager that delegates provide/unprovide to a real Context so
  # the Ω provide-swap discipline is exercised for real.
  class FakeRuntimeManager
    attr_reader :context

    def initialize(context)
      @context = context
    end

    def provide(key, value) = @context.provide(key, value)
    def unprovide(key) = @context.unprovide(key)
  end

  # Minimal shell stand-in for the goal driver: the fields drive_goal_turn and
  # its resume tail read, plus a no-op pruner seam.
  class FakeCtx
    attr_accessor :active_loop
    attr_reader :runtime_manager, :out, :recorder, :config, :event_bus, :conversation_history

    def initialize(runtime_manager:, config:)
      @runtime_manager = runtime_manager
      @config = config
      @out = StringIO.new
      @recorder = nil
      @event_bus = nil
      @conversation_history = []
      @active_loop = nil
    end

    def apply_staged_prune_plan! = nil
    def trim_conversation_window! = nil

    # handle_goal_completion reads buffer_manager.dirty? on the success path.
    def buffer_manager
      @buffer_manager ||= Object.new.tap { |o| o.define_singleton_method(:dirty?) { false } }
    end
  end

  # A loop double whose #resume! returns `resume_result` (or raises
  # `resume_error`) and counts entries — the seam #820 must reuse.
  class FakeLoop
    attr_reader :resume_calls, :total_tokens

    def initialize(resume_result: nil, resume_error: nil)
      @resume_result = resume_result
      @resume_error = resume_error
      @resume_calls = 0
      @total_tokens = { input: 0, output: 0 }
    end

    def resume!(*)
      @resume_calls += 1
      raise @resume_error if @resume_error

      @resume_result
    end
  end

  def setup
    @ws_root = mint_test_root
    @context = Rubik::Runtime::Context.new
    @registry = Rubik::Orchestrator::GoalRegistry.new
    @context.provide(Rubik::Coeffects::GOAL_REGISTRY, @registry)
    @context.provide(Rubik::Coeffects::SUBAGENT_SUPERVISOR,
                     Supervisor.new(dispatched_count: 0, root_dir: @ws_root))
    @runtime_manager = FakeRuntimeManager.new(@context)
  end

  def teardown
    @context&.dispose
    remove_temp_dir(@ws_root) if @ws_root
  end

  def build_ctx(cap:)
    config = { "llm" => { "max_transient_auto_continues" => cap } }
    FakeCtx.new(runtime_manager: @runtime_manager, config: config)
  end

  def goal_state
    gs = Rubik::Orchestrator::GoalState.new
    gs.start!("ship it", 10)
    gs.update_steps(3, 10)
    gs
  end

  def suspend(ctx, loop, transient:)
    GS.suspend_goal_turn(ctx, orchestrator: loop, goal_state: goal_state, goal_ledger: nil,
                              goal_text: "ship it", goal_id: "goal-auto-1",
                              record_pair: ->(*, **) {}, reason: "503 provider hiccup",
                              tokens: { input: 1, output: 1 }, transient: transient)
  end

  def test_transient_suspension_auto_resumes_through_the_resume_seam
    ctx = build_ctx(cap: 2)
    loop = FakeLoop.new(resume_result: { ok: true, output: "done", steps: 4, tokens: { input: 1, output: 1 } })

    suspend(ctx, loop, transient: true)

    assert_equal 1, loop.resume_calls, "re-entry must go through Loop#resume! (the existing seam)"
    assert_includes ctx.out.string, "auto-resuming"
    assert_nil @registry.latest, "a completed auto-resume leaves no suspended entry to revive"
  end

  def test_non_transient_suspension_stays_suspended
    ctx = build_ctx(cap: 2)
    loop = FakeLoop.new(resume_result: { ok: true, output: "done", steps: 4, tokens: { input: 1, output: 1 } })

    suspend(ctx, loop, transient: false)

    assert_equal 0, loop.resume_calls, "a non-transient suspension must not auto-resume"
    refute_nil @registry.latest, "the goal stays honestly suspended for `!goal resume`"
    refute_includes ctx.out.string, "auto-resuming"
  end

  def test_auto_resume_is_bounded_by_the_cap
    ctx = build_ctx(cap: 1)
    # The resumed run suspends again (transient) — the cap of 1 must stop the
    # second auto-resume and leave the goal suspended.
    loop = FakeLoop.new(resume_error: Rubik::LLM::ClientError.new("still down", transient: true))

    suspend(ctx, loop, transient: true)

    assert_equal 1, loop.resume_calls, "the cap is a hard ceiling"
    refute_nil @registry.latest, "exhaustion leaves the goal suspended, not silently dropped"
  end

  # Fails the first resume with a transient error, succeeds on the next.
  class FailThenSucceedLoop
    attr_reader :resume_calls, :total_tokens

    def initialize(success_result:)
      @resume_calls = 0
      @success_result = success_result
      @total_tokens = { input: 0, output: 0 }
    end

    def resume!(*)
      @resume_calls += 1
      raise Rubik::LLM::ClientError.new("still down", transient: true) if @resume_calls == 1

      @success_result
    end
  end

  def test_auto_resume_allows_the_full_cap
    ctx = build_ctx(cap: 2)
    loop = FailThenSucceedLoop.new(success_result: { ok: true, output: "done", steps: 4, tokens: { input: 1, output: 1 } })

    suspend(ctx, loop, transient: true)

    assert_equal 2, loop.resume_calls, "a cap of 2 must allow two auto-resumes, not one"
    assert_nil @registry.latest, "the successful resume completes the goal"
  end

  def test_non_transient_suspension_does_not_consume_the_auto_budget
    ctx = build_ctx(cap: 1)
    first = FakeLoop.new(resume_result: { ok: true, output: "done", steps: 4, tokens: { input: 1, output: 1 } })

    suspend(ctx, first, transient: false)
    assert_equal 0, first.resume_calls, "a non-transient suspension never auto-resumes"
    assert_equal 0, @registry.latest.auto_attempt

    second = FakeLoop.new(resume_result: { ok: true, output: "done", steps: 4, tokens: { input: 1, output: 1 } })
    suspend(ctx, second, transient: true)

    assert_equal 1, second.resume_calls, "the transient suspension still gets its full auto budget"
  end

  def test_cap_zero_preserves_todays_operator_only_contract
    ctx = build_ctx(cap: 0)
    loop = FakeLoop.new(resume_result: { ok: true, output: "done", steps: 4, tokens: { input: 1, output: 1 } })

    suspend(ctx, loop, transient: true)

    assert_equal 0, loop.resume_calls, "cap 0 = today's explicit `!goal resume` contract"
    refute_nil @registry.latest
  end
end
