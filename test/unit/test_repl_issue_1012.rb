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

  # A Hash config bypasses the validated setter, like a hand-edited file value.
  def with_config_value(value)
    @shell.instance_variable_set(:@config, { "subagents.cancel_timeout" => value })
    yield
  ensure
    @shell.instance_variable_set(:@config, @config)
  end

  def cancel_with(value)
    with_config_value(value) do
      @shell.cancel_foreground_task!(Rubik::Orchestrator::TaskCancellation.new)
      @timeouts.last
    end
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
    capture_io do
      ["not-a-number", Float::NAN, Float::INFINITY, Object.new].each do |value|
        assert_equal mod::CANCEL_TIMEOUT_DEFAULT, cancel_with(value), "value #{value.inspect} must use the default grace period"
      end
    end
  end

  def test_invalid_cancel_timeout_logs_the_substitution
    mod = Rubik::REPL::InputExecution
    value = "not-a-number"
    warnings = []
    Rubik::Log.stub(:warn_once, ->(key, subsystem, message) { warnings << [key, subsystem, message] }) do
      assert_equal mod::CANCEL_TIMEOUT_DEFAULT, cancel_with(value)
    end

    assert_equal 1, warnings.size
    assert_equal value.inspect, warnings.first[0]
    assert_equal :repl, warnings.first[1]
    assert_includes warnings.first[2], mod::CANCEL_TIMEOUT_DEFAULT.to_s
  end

  def test_cancel_foreground_task_still_stops_owned_work_with_junk_timeout
    capture_io do
      with_config_value("oops") do
        outcome = @shell.cancel_foreground_task!(Rubik::Orchestrator::TaskCancellation.new)
        assert outcome.cancelled
        assert_equal ["s1"], outcome.stopped
      end
    end

    assert_equal Rubik::REPL::InputExecution::CANCEL_TIMEOUT_DEFAULT, @timeouts.last
  end

  def test_failed_cancellation_is_not_reported_as_nothing_to_cancel
    failing = Object.new
    failing.define_singleton_method(:cancel_owned) { |_task, **_opts| raise "cancellation failed" }
    @context.provide(Rubik::Coeffects::SUBAGENT_SUPERVISOR, failing)

    outcome = nil
    capture_io { outcome = @shell.cancel_foreground_task!(Rubik::Orchestrator::TaskCancellation.new) }

    assert_same Rubik::REPL::InputExecution::CANCELLATION_FAILED, outcome
    lines = @shell.task_cancellation_lines(outcome)
    assert_equal 1, lines.size
    assert_match(/cancellation failed/i, lines.first)
    refute_includes lines.first, "no linked subagents"
  end

  def test_config_default_and_schema_bounds_match_normalization_constants
    mod = Rubik::REPL::InputExecution
    spec = Rubik::Config::Schema::DEFINITIONS["subagents.cancel_timeout"]
    refute_nil spec, "cancel_timeout must be typed at the config boundary"
    assert_equal :float, spec[:type]
    assert_equal mod::CANCEL_TIMEOUT_MIN, spec[:min]
    assert_equal mod::CANCEL_TIMEOUT_MAX, spec[:max]
    assert_equal mod::CANCEL_TIMEOUT_DEFAULT, Rubik::Config::Defaults::DEFAULT_CONFIG.dig("subagents", "cancel_timeout")
    assert Rubik::Config::Schema.validate_value!("subagents.cancel_timeout", 2), "the Integer default must still validate"
    refute Rubik::Config::Schema.validate_value!("subagents.cancel_timeout", "junk")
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
