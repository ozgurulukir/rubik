# frozen_string_literal: true

require_relative "../test_helper"

# G19: opt-in tool execution circuit breaker. Default config is disabled —
# the loop's synchronous execution is by design; the breaker only stops
# repeated futile calls once enabled.
class TestToolCircuitBreaker < Minitest::Test
  def setup
    # A 1s cooldown keeps the 10-thread race below well inside one window;
    # 0.05s let late-scheduled threads legitimately hit the wedged-probe
    # recovery branch and return more than one true (release-gate flake).
    @breaker = Rubik::Orchestrator::ToolCircuitBreaker.new(threshold: 3, cooldown_seconds: 1.0)
  end

  def test_starts_closed_and_opens_after_consecutive_failures
    assert_equal :closed, @breaker.state("web")
    assert @breaker.allow?("web")

    2.times { @breaker.record_failure("web") }
    assert_equal :closed, @breaker.state("web")
    assert @breaker.allow?("web")

    @breaker.record_failure("web")
    assert_equal :open, @breaker.state("web")
    refute @breaker.allow?("web"), "open circuit must short-circuit"
  end

  def test_other_tools_keep_their_own_circuit
    3.times { @breaker.record_failure("web") }
    refute @breaker.allow?("web")
    assert @breaker.allow?("files"), "per-tool isolation"
  end

  def test_success_resets_the_count
    2.times { @breaker.record_failure("web") }
    @breaker.record_success("web")
    2.times { @breaker.record_failure("web") }
    assert_equal :closed, @breaker.state("web"), "count must reset on success, not accumulate"
  end

  def test_cooldown_elapsed_allows_one_probe_then_reopens_on_failure
    3.times { @breaker.record_failure("web") }

    # Polling allow? is side-effect-free while the cooldown is still running
    # (state :open, denied), so the poll that returns true is exactly the
    # half-open probe grant the original post-sleep assert observed.
    assert wait_until(2.0) { @breaker.allow?("web") },
           "cooldown elapsed -> half-open probe"
    @breaker.record_failure("web")
    refute @breaker.allow?("web"), "failed probe -> reopened for another cooldown"
  end

  def test_half_open_gate_blocks_subsequent_calls_while_probe_in_flight
    3.times { @breaker.record_failure("web") }

    assert wait_until(2.0) { @breaker.allow?("web") },
           "first call in half-open state gets the probe token"
    refute @breaker.allow?("web"), "subsequent call while probe is in flight must be blocked"
    refute @breaker.allow?("web"), "third call while probe is in flight must also be blocked"
  end

  def test_half_open_state_does_not_raise_argument_error
    3.times { @breaker.record_failure("web") }

    assert wait_until(2.0) { @breaker.allow?("web") } # transitions to half-open and launches probe
    assert_equal :half_open, @breaker.state("web"), "state must be :half_open while probe is in flight"
    refute @breaker.allow?("web"), "subsequent call in half-open must return false without ArgumentError"
  end

  def test_half_open_wedged_probe_recovers_after_cooldown
    3.times { @breaker.record_failure("web") }

    assert wait_until(2.0) { @breaker.allow?("web") }, "first probe granted"
    refute @breaker.allow?("web"), "second probe blocked while first in flight"

    # Simulate probe getting stuck/wedged: cooldown expires without record_success/failure.
    # While the probe is in flight and its cooldown still runs, allow? denies
    # without side effects, so the poll that returns true is the new probe retry.
    assert wait_until(2.0) { @breaker.allow?("web") },
           "wedged probe times out and allows a new probe retry"
  end

  def test_concurrent_half_open_allows_exactly_one_probe
    3.times { @breaker.record_failure("web") }
    # A second circuit opened strictly AFTER "web" acts as a canary: the
    # breaker is per-tool, so polling the canary's allow? observes "the
    # cooldown has elapsed" without consuming the single half-open probe
    # that the concurrent race below is about. The canary's opened_at is
    # never earlier than web's, so canary-ready implies web-ready.
    3.times { @breaker.record_failure("probe-canary") }
    assert wait_until(5.0) { @breaker.allow?("probe-canary") },
           "canary cooldown elapsed -> web's cooldown is likewise elapsed"

    results = []
    threads = 10.times.map do
      Thread.new do
        results << @breaker.allow?("web")
      end
    end
    threads.each(&:join)

    assert_equal 1, results.count(true), "exactly one thread should obtain the half-open probe"
    assert_equal 9, results.count(false), "all other concurrent threads should be denied"
  end

  def test_tool_name_symbol_and_string_consistency
    3.times { @breaker.record_failure(:web) }
    assert_equal :open, @breaker.state("web")
    refute @breaker.allow?(:web)
    @breaker.record_success("web")
    assert_equal :closed, @breaker.state(:web)
  end

  def test_successful_probe_closes_the_circuit
    3.times { @breaker.record_failure("web") }

    assert wait_until(2.0) { @breaker.allow?("web") }
    @breaker.record_success("web")
    assert_equal :closed, @breaker.state("web")
    assert @breaker.allow?("web")
  end

  # ── StepExecutor wiring ────────────────────────────────────────────────

  class FlakyTool < Rubik::Tools::BaseTool
    def initialize(fail_times)
      super(name: "flaky", description: "wedged", risk: :read, params_schema: {})
      @left = fail_times
    end

    def execute(_args)
      raise "wedged backend" if @left.positive?

      @left -= 1
      "ok output"
    end
  end

  class BreakerLoop
    attr_accessor :step_count, :max_steps, :history, :invalid_tool_count, :total_tokens,
                  :last_turn_streamed, :buffer_manager, :shell, :lsp_manager,
                  :tool_registry, :config

    def initialize(registry, config)
      @step_count = 1
      @max_steps = 10
      @history = []
      @invalid_tool_count = 0
      @total_tokens = 0
      @last_turn_streamed = false
      @buffer_manager = nil
      @shell = nil
      @lsp_manager = nil
      @tool_registry = registry
      @config = config
    end

    def on_step
      @events ||= []
      ->(evt) { @events << evt }
    end
  end

  def test_disabled_by_default_tools_run_normally
    registry = Rubik::Tools::Registry.new
    registry.register(FlakyTool.new(0))
    loop_double = BreakerLoop.new(registry, nil)
    executor = Rubik::Orchestrator::StepExecutor.new(loop_double)

    # Distinct ids per invocation: ToolHistory.write is idempotent per
    # call_id (a replayed id must not mint a duplicate function_call_output).
    5.times do |i|
      executor.execute_single_tool_call({ "tool" => "flaky", "args" => {}, "id" => "c#{i}" }, "")
    end

    assert_nil executor.instance_variable_get(:@circuit_breaker), "no breaker without config"
    assert_equal(5, loop_double.history.count { |h| h[:status] == :ok })
  end

  def test_enabled_breaker_short_circuits_wedged_tool
    registry = Rubik::Tools::Registry.new
    registry.register(FlakyTool.new(99))
    config = { "tools.circuit_breaker" => { "enabled" => true, "threshold" => 2, "cooldown_seconds" => 60 } }
    loop_double = BreakerLoop.new(registry, config)
    # The breaker config is read through the loop's shell (ShellDeps surface);
    # without a shell double the breaker silently never engages.
    shell = Object.new
    shell.define_singleton_method(:config) { config }
    loop_double.shell = shell
    executor = Rubik::Orchestrator::StepExecutor.new(loop_double)

    # Distinct ids per invocation (see disabled-by-default test above).
    2.times do |i|
      executor.execute_single_tool_call({ "tool" => "flaky", "args" => {}, "id" => "c#{i}" }, "")
    end
    executor.execute_single_tool_call({ "tool" => "flaky", "args" => {}, "id" => "c2" }, "")

    last = loop_double.history.last
    assert_equal :error, last[:status]
    assert_includes last[:content], "circuit open",
                    "the third call must be blocked by the breaker before reaching the backend"
    refute last[:content].include?("wedged backend"),
           "open circuit must not execute the tool again"
  end

  def test_defensive_coercion_for_invalid_threshold_and_cooldown
    breaker = Rubik::Orchestrator::ToolCircuitBreaker.new(threshold: "bad", cooldown_seconds: Float::NAN)
    4.times { breaker.record_failure("web") }
    assert_equal :closed, breaker.state("web"), "invalid threshold falls back to default 5"
    breaker.record_failure("web")
    assert_equal :open, breaker.state("web")
    refute breaker.allow?("web"), "NaN cooldown falls back to default 60s instead of opening immediately"

    zero_breaker = Rubik::Orchestrator::ToolCircuitBreaker.new(threshold: 0, cooldown_seconds: -5)
    4.times { zero_breaker.record_failure("x") }
    assert_equal :closed, zero_breaker.state("x"), "non-positive threshold falls back to default 5"

    bool_breaker = Rubik::Orchestrator::ToolCircuitBreaker.new(threshold: true, cooldown_seconds: false)
    4.times { bool_breaker.record_failure("x") }
    assert_equal :closed, bool_breaker.state("x"), "boolean threshold falls back to default 5"

    str_breaker = Rubik::Orchestrator::ToolCircuitBreaker.new(threshold: "2", cooldown_seconds: "0")
    2.times { str_breaker.record_failure("x") }
    assert_equal :open, str_breaker.state("x")
    assert str_breaker.allow?("x"), "numeric string cooldown '0' allows immediate half-open probe"
  end

  def test_step_executor_rebuilds_circuit_breaker_on_live_config_change
    registry = Rubik::Tools::Registry.new
    registry.register(FlakyTool.new(99))
    config = { "tools.circuit_breaker" => { "enabled" => true, "threshold" => 2, "cooldown_seconds" => 60 } }
    loop_double = BreakerLoop.new(registry, config)
    shell = Object.new
    shell.define_singleton_method(:config) { config }
    loop_double.shell = shell
    executor = Rubik::Orchestrator::StepExecutor.new(loop_double)

    first = executor.send(:circuit_breaker_for)
    assert_same first, executor.send(:circuit_breaker_for), "unchanged config reuses breaker instance"

    config["tools.circuit_breaker"] = { "enabled" => true, "threshold" => 4, "cooldown_seconds" => 10 }
    rebuilt = executor.send(:circuit_breaker_for)
    refute_same first, rebuilt, "changed config signature must rebuild breaker"

    config["tools.circuit_breaker"] = { "enabled" => false, "threshold" => 4, "cooldown_seconds" => 10 }
    assert_nil executor.send(:circuit_breaker_for), "disabling breaker live clears instance"
  end
end
