# frozen_string_literal: true

require_relative "../test_helper"
require "stringio"

# Bounded cancellation grace and deterministic model-target resolution
# under configured defaults (issue #1012).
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

  def real_catalog_ctx(default_provider: "openai")
    registry = Rubik::LLM::Registry.new(nil)
    registry.register("lmstudio", Object.new)
    ollama_models = [
      { "name" => "llama3" },
      { "name" => "llama3.1:8b-instruct/q4" },
      { "name" => "meta-llama/llama-3.1-70b-instruct" }
    ]
    lmstudio_models = [
      { "name" => "llama3" },
      { "name" => "llama3.1:8b-instruct/q4" }
    ]
    registry.send(:register_models_catalog, "ollama", ollama_models, "http://localhost:11434")
    registry.send(:register_models_catalog, "lmstudio", lmstudio_models, "http://localhost:1234")

    config = Object.new
    config.define_singleton_method(:model_spec) { |_role| { "provider" => default_provider, "name" => "test-model" } }
    ctx = Object.new
    ctx.define_singleton_method(:llm_registry) { registry }
    ctx.define_singleton_method(:config) { config }
    ctx
  end

  def test_catalog_disambiguates_only_ambiguous_targets
    ctx = real_catalog_ctx
    mod = Rubik::REPL::Commands::AgentModels

    assert_equal ["openai", "llama3"], mod.parse_model_target("llama3", ctx),
                 "a bare name keeps the configured default provider"
    assert_equal ["ollama", "llama3"], mod.parse_model_target("ollama/llama3", ctx)
    assert_equal ["ollama", "llama3.1:8b-instruct/q4"], mod.parse_model_target("llama3.1:8b-instruct/q4", ctx)
    assert_equal ["ollama", "meta-llama/llama-3.1-70b-instruct"], mod.parse_model_target("meta-llama/llama-3.1-70b-instruct", ctx)
    assert_equal ["ollama", "llama3.1:8b-instruct/q4"], mod.parse_model_args(["llama3.1:8b-instruct/q4"], ctx)
  end

  def test_registered_provider_prefix_is_never_overridden_by_catalog
    registry = Object.new
    registry.define_singleton_method(:list) { ["ollama", "openai"] }
    registry.define_singleton_method(:catalog_providers_for) { |_name| ["lmstudio"] }
    config = Object.new
    config.define_singleton_method(:model_spec) { |_role| { "provider" => "openai", "name" => "test-model" } }
    ctx = Object.new
    ctx.define_singleton_method(:llm_registry) { registry }
    ctx.define_singleton_method(:config) { config }
    mod = Rubik::REPL::Commands::AgentModels

    assert_equal ["ollama", "llama3"], mod.parse_model_target("ollama/llama3", ctx)
    assert_equal ["openai", "some:model"], mod.parse_model_target("openai:some:model", ctx)
  end

  def test_catalog_prefers_default_provider_when_several_match
    ctx = real_catalog_ctx(default_provider: "lmstudio")
    mod = Rubik::REPL::Commands::AgentModels

    assert_equal ["lmstudio", "llama3.1:8b-instruct/q4"], mod.parse_model_target("llama3.1:8b-instruct/q4", ctx)
  end
end
