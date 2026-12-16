# frozen_string_literal: true

require_relative "../test_helper"
require "stringio"

# Issue #1012: ^C cancellation must keep a bounded grace period even when
# subagents.cancel_timeout is junk, and model targets containing both ":"
# and "/" must resolve against the configured provider registry first.
class TestReplIssue1012 < Minitest::Test
  def setup
    @root = Dir.mktmpdir("rubik_issue_1012_root")
    @home = Dir.mktmpdir("rubik_issue_1012_home")
    @output = StringIO.new
    @config = Rubik::Config.new(root_dir: @root, home_dir: @home)
    @shell = Rubik::REPL::Shell.new(config: @config, output: @output, root_dir: @root)
    @timeouts = []
    recorded = @timeouts
    supervisor = Object.new
    supervisor.define_singleton_method(:cancel_owned) do |task, timeout:|
      task.cancel!("^C")
      recorded << timeout
      Rubik::Orchestrator::Subagent::TaskOwnershipSupervisor::CancellationOutcome.new(
        cancelled: true, stopped: ["s1"], remaining: [], queued_cancelled: []
      )
    end
    @context = @shell.runtime_manager.context
    @context.provide(Rubik::Coeffects::SUBAGENT_SUPERVISOR, supervisor)
  end

  def teardown
    @shell&.stop
    remove_temp_dir(@root)
    remove_temp_dir(@home)
  end

  def cancel_with(value)
    @config.set("subagents.cancel_timeout", value)
    @shell.cancel_foreground_task!(Rubik::Orchestrator::TaskCancellation.new)
    @timeouts.last
  end

  def test_cancel_timeout_is_clamped_and_numeric_strings_accepted
    mod = Rubik::REPL::InputExecution
    assert_equal mod::CANCEL_TIMEOUT_MIN, cancel_with(0)
    assert_equal mod::CANCEL_TIMEOUT_MIN, cancel_with(-4)
    assert_equal 1.5, cancel_with("1.5")
    assert_equal mod::CANCEL_TIMEOUT_MAX, cancel_with(999)
  end

  def test_cancel_timeout_falls_back_on_non_numeric_and_non_finite_values
    mod = Rubik::REPL::InputExecution
    ["not-a-number", Float::NAN, Float::INFINITY, Object.new].each do |value|
      assert_equal mod::CANCEL_TIMEOUT_DEFAULT, cancel_with(value), "value #{value.inspect} must use the default grace period"
    end
  end

  def test_cancel_foreground_task_still_stops_owned_work_with_junk_timeout
    @config.set("subagents.cancel_timeout", "oops")
    outcome = @shell.cancel_foreground_task!(Rubik::Orchestrator::TaskCancellation.new)

    assert outcome.cancelled
    assert_equal ["s1"], outcome.stopped
    assert_equal Rubik::REPL::InputExecution::CANCEL_TIMEOUT_DEFAULT, @timeouts.last
  end

  def test_slash_and_colon_model_name_resolves_through_catalog
    registry = Object.new
    registry.define_singleton_method(:list) { ["ollama"] }
    # A real registry stores names under "provider/model" keys with no :name;
    # the old parser skipped that catalog unless a :name field was present.
    registry.define_singleton_method(:models_catalog) do
      { "ollama/llama3.1:8b-instruct/q4" => { context_limit: 4096 } }
    end
    ctx = Object.new
    ctx.define_singleton_method(:llm_registry) { registry }
    config = Object.new
    config.define_singleton_method(:model_spec) { |_role| { "provider" => "custom-default" } }
    ctx.define_singleton_method(:config) { config }

    target = "llama3.1:8b-instruct/q4"
    assert_equal ["ollama", target], Rubik::REPL::Commands::AgentModels.parse_model_target(target, ctx)
    assert_equal ["ollama", target], Rubik::REPL::Commands::AgentModels.parse_model_args([target], ctx)
  end
end
