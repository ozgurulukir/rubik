# frozen_string_literal: true

require_relative "../test_helper"

# Terminal cleanup for a goal stopped behind the loop-level completion guard
# (issue #679): a stop is terminal, so no suspended registry entry may remain
# for `!goal resume` to revive into a false "Goal Achieved".
class TestGoalSessionStop < Minitest::Test
  GS = Rubik::Orchestrator::GoalSession

  Supervisor = Struct.new(:dispatched_count, :root_dir, keyword_init: true)
  Runtime = Struct.new(:context)
  Ctx = Struct.new(:runtime_manager, :out, :recorder)

  class CtxWithCoeffects
    attr_reader :registry, :supervisor

    def initialize(registry:, supervisor:)
      @registry = registry
      @supervisor = supervisor
      @coeffects = {
        Rubik::Coeffects::GOAL_REGISTRY => registry,
        Rubik::Coeffects::SUBAGENT_SUPERVISOR => supervisor
      }
    end

    def get(key) = @coeffects[key]

    def extend = Object.new.tap { |o| o.define_singleton_method(:dispose) { nil } }
  end

  class StoppableState
    attr_reader :step_count

    def initialize
      @step_count = 2
    end

    def stop!(reason)
      @stop_reason = reason
    end

    def stopped? = !@stop_reason.nil?
  end

  def setup
    @ws_root = mint_test_root
    @registry = Rubik::Orchestrator::GoalRegistry.new
    @registry.register(Rubik::Orchestrator::GoalRegistry::Entry.new(
                         goal_id: "goal-stop-1", goal_text: "review PRs", attempt: 1
                       ))
    @ctx = Ctx.new(Runtime.new(CtxWithCoeffects.new(registry: @registry, supervisor: Supervisor.new(dispatched_count: 1, root_dir: @ws_root))),
                   StringIO.new, nil)
  end

  def teardown
    remove_temp_dir(@ws_root) if @ws_root
  end

  def test_stop_with_live_subagents_clears_the_suspended_registry_entry
    state = StoppableState.new
    res = { ok: true, steps: 2, tokens: { input: 1, output: 1 } }

    args = { res: res, goal_state: state, goal_ledger: nil,
             goal_id: "goal-stop-1", record_pair: ->(*, **) {} }
    GS.handle_goal_completion(@ctx, **args)

    assert state.stopped?, "the goal is honestly stopped, not completed"
    assert_nil @registry.fetch("goal-stop-1"), "a stopped goal must not stay resumable (issue #679)"
    assert_empty @registry
    assert_includes @ctx.out.string, "still running"
  end
end
