# frozen_string_literal: true

require_relative "../test_helper"
require "json"
require "open3"
require "rbconfig"
require "rubik/api"
require "rubik/api/event_stream"
require "rubik/api/approval_gate"
require "rubik/api/evented_provider"

# Issue #1375: versioned headless-core command/event contract. The acceptance
# client runs in a clean subprocess that requires ONLY rubik/api (+ api/core),
# so `$LOADED_FEATURES` proves no repl/, ui/ or Reline is pulled in.
class TestApiHeadlessCore < Minitest::Test
  LIB_DIR = File.expand_path("../../lib", __dir__)
  CLIENT = File.expand_path("../support/api_contract_client.rb", __dir__)
  FINISH_CALL = '{"tool": "finish", "args": {"message": "all done"}}'

  class ScriptedProvider < Rubik::LLM::BaseProvider
    def initialize(responses)
      super()
      @responses = responses.dup
    end

    def complete(_messages, _opts = {})
      Rubik::LLM::Response.new(text: @responses.shift || FINISH_CALL)
    end
  end

  class GateProvider < Rubik::LLM::BaseProvider
    def initialize(arrived, gate)
      super()
      @arrived = arrived
      @gate = gate
    end

    def complete(_messages, _opts = {})
      @arrived.push(true)
      @gate.pop
      Rubik::LLM::Response.new(text: FINISH_CALL)
    end
  end

  Chunk = Struct.new(:chunk_text) do
    def text_delta? = true
    def text_delta = chunk_text
  end

  class RecordingTool < Rubik::Tools::BaseTool
    attr_reader :executions

    def initialize(name: "risky_tool", risk: :execute, on_execute: nil)
      super(name: name, risk: risk, description: "contract test tool", params_schema: {})
      @executions = []
      @on_execute = on_execute
    end

    def execute(args = {})
      @executions << args
      @on_execute&.call(args)
      Rubik::Tools::Result.new(tool_name: name, status: :ok, output: "ran:#{args['value']}")
    end
  end

  def wait_for_event(core, type, count: 1, timeout: 5.0)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
    loop do
      matching = core.events.recent_events.select { |e| e["type"] == type }
      return matching.last if matching.size >= count
      break if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

      sleep 0.01
    end
    nil
  end

  def wait_for_pending(gate, timeout: 5.0)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
    loop do
      id = gate.snapshot.first&.fetch("approval_id")
      return id if id
      break if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

      sleep 0.01
    end
    nil
  end

  def test_headless_client_runs_full_turn_cancel_and_approvals_without_repl
    stdout, stderr, status = Open3.capture3(RbConfig.ruby, "-I#{LIB_DIR}", CLIENT)
    assert_predicate status, :success?, "headless client failed (#{status.exitstatus}): #{stderr}\n#{stdout}"
    report = JSON.parse(stdout)
    assert_equal true, report["ok"], "client error: #{report['error']} #{report['backtrace']}"
    checks = report.fetch("checks")
    assert checks.values.all? { |v| v == true }, "failed checks: #{checks.reject { |_, v| v == true }.inspect}"
    assert_operator checks.size, :>=, 30
  end

  def test_contract_builders_validate_and_roundtrip_json
    event = Rubik::API.build_event("notice", session_id: "s1", turn_id: "t1", seq: 7,
                                             kind: :info, text: "hello", wake: false, extra: { a: [1, :b] })
    assert Rubik::API.valid_event?(event)
    assert_equal ["v", "seq", "ts", "session_id", "turn_id", "type", "kind", "text", "wake", "extra"], event.keys
    assert_equal "1.0", event["v"]
    assert_equal "b", event["extra"]["a"][1]
    assert_equal event, JSON.parse(JSON.generate(event))
    assert_raises(Rubik::API::ContractError) { Rubik::API.build_event("unknown_event", session_id: "s1") }
    refute Rubik::API.valid_event?(event.merge("v" => "2.0"))
  end

  def test_decision_and_command_validation_fail_fast
    assert_equal "allow", Rubik::API.validate_decision!(:allow)
    assert_equal "allow_always", Rubik::API.validate_decision!("allow_always")
    assert_raises(Rubik::API::ContractError) { Rubik::API.validate_decision!("maybe") }
    assert_equal "dmesg", Rubik::API.validate_command!("!dmesg -n 10".split.first)
    assert_raises(Rubik::API::ContractError) { Rubik::API.validate_command!("") }
    assert_includes Rubik::API::COMMANDS, "notify"
  end

  def test_filter_matching_wildcards_and_validation
    event = { "type" => "tool_call", "session_id" => "s1", "turn_id" => "t1" }
    assert Rubik::API.matches?(event, nil)
    assert Rubik::API.matches?(event, { types: ["tool_call", "notice"] })
    assert Rubik::API.matches?(event, { "session_id" => "s1", "turn_id" => nil })
    refute Rubik::API.matches?(event, { types: ["notice"] })
    refute Rubik::API.matches?(event, { "turn_id" => "t2" })
    assert_raises(Rubik::API::ContractError) { Rubik::API.matches?(event, "tool_call") }
    assert_raises(Rubik::API::ContractError) { Rubik::API.matches?(event, { "bogus" => 1 }) }
    assert_raises(Rubik::API::ContractError) { Rubik::API.matches?(event, { types: ["bogus_event"] }) }
  end

  def test_event_stream_subscription_replay_and_disposal_are_ctx_scoped
    ctx = Rubik::Runtime::Context.new
    stream = Rubik::API::EventStream.new(session_id: "s-ctx")
    stream.emit("turn_started", turn_id: "t1", text: "hi")
    handle = stream.subscribe({ types: ["turn_started"] }, replay: true)
    ctx.on_dispose { stream.dispose }
    assert_equal "turn_started", stream.queue_for(handle).pop["type"]
    ctx.dispose
    refute stream.unsubscribe(handle)
  end

  def test_tool_approval_gate_is_fail_closed_on_invalid_verdict
    core_ctx = Rubik::Runtime::Context.new
    core_ctx.provide(Rubik::Coeffects::API_APPROVAL, ->(**) { :unexpected })
    tool = Rubik::Tools::BaseTool.new(name: "safe", risk: :read, description: "d")
    assert_equal [false, {}], Rubik::Orchestrator::ToolApprovalGate.resolve(core_ctx, tool, {}, call_id: "call-1")
    empty_ctx = Rubik::Runtime::Context.new
    assert_equal [true, {}], Rubik::Orchestrator::ToolApprovalGate.resolve(empty_ctx, tool, {})
  end

  def test_json_safe_normalizes_non_finite_floats_without_burning_seq
    stream = Rubik::API::EventStream.new(session_id: "s-nan")
    event = stream.emit("notice", kind: "info", score: Float::NAN, delta: Float::INFINITY, neg: -Float::INFINITY)
    assert_equal "NaN", event["score"]
    assert_equal "Infinity", event["delta"]
    assert_equal "-Infinity", event["neg"]
    assert_equal event, JSON.parse(JSON.generate(event))
    assert_equal 1, stream.seq
    assert_raises(Rubik::API::ContractError) { stream.emit("unknown_event") }
    next_event = stream.emit("notice", kind: "info")
    assert_equal 2, next_event["seq"], "a failed emit must not consume a seq number"
  end

  def test_invalid_filter_raises_immediately_on_subscribe
    stream = Rubik::API::EventStream.new(session_id: "s-filter")
    assert_raises(Rubik::API::ContractError) { stream.subscribe({ "types" => ["not_an_event"] }) }
    assert_raises(Rubik::API::ContractError) { stream.subscribe({ "unknown_field" => "x" }) }
    assert_raises(Rubik::API::ContractError) { stream.subscribe("notice") }
    assert_equal 0, stream.recent_events.size
  end

  def test_event_delivery_isolates_subscriber_mutation
    stream = Rubik::API::EventStream.new(session_id: "s-iso")
    seen = []
    handle1 = stream.subscribe(nil, &lambda { |e|
      e["type"] = "mutated"
      e["args"]["nested"] = "mutated"
      seen << e
    })
    handle2 = stream.subscribe
    queue2 = stream.queue_for(handle2)
    stream.emit("tool_call", tool: "t", args: { "nested" => "original" })
    delivered = queue2.pop
    assert_equal "tool_call", delivered["type"]
    assert_equal "original", delivered["args"]["nested"]
    assert_equal "mutated", seen.first["type"]
    ring_event = stream.recent_events.first
    assert_equal "tool_call", ring_event["type"]
    assert_equal "original", ring_event["args"]["nested"]
    stream.unsubscribe(handle1)
    stream.unsubscribe(handle2)
  end

  def test_concurrent_turn_delivery_preserves_seq_order
    arrived = Thread::Queue.new
    gate = Thread::Queue.new
    root = mint_test_root
    core = Rubik::API::HeadlessCore.new(provider: GateProvider.new(arrived, gate), root_dir: root)
    delivered = []
    delivery_lock = Mutex.new
    core.subscribe(nil, &lambda do |event|
      delivery_lock.synchronize { delivered << event["seq"] }
      sleep 0.001 # widen the interleaving window for concurrent emitters
    end)
    t1 = t2 = nil
    begin
      t1 = Thread.new { core.submit_prompt("first") }
      t2 = Thread.new { core.submit_prompt("second") }
      2.times { arrived.pop }
      2.times { gate.push(true) }
      assert t1.join(5), "first submit_prompt did not finish"
      assert t2.join(5), "second submit_prompt did not finish"
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5.0
      loop do
        break if core.events.recent_events.count { |e| e["type"] == "turn_finished" } >= 2 ||
                 Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

        sleep 0.01
      end
      assert_equal(2, core.events.recent_events.count { |e| e["type"] == "turn_finished" })
      assert_equal delivered, delivered.sort, "callback delivery seqs must be strictly increasing: #{delivered}"
      assert_equal delivered.uniq, delivered
      assert_equal core.events.seq, delivered.last
    ensure
      [t1, t2].each { |t| t&.join(2.0) }
      core.dispose
      remove_temp_dir(root)
    end
  end

  def test_callback_subscriber_cannot_stall_cancel
    root = mint_test_root
    core = Rubik::API::HeadlessCore.new(provider: ScriptedProvider.new([FINISH_CALL]), root_dir: root)
    entered = Thread::Queue.new
    release = Thread::Queue.new
    core.subscribe(nil, &lambda do |event|
      if event["type"] == "turn_started"
        entered.push(true)
        release.pop
      end
    end)
    submitter = Thread.new { core.submit_prompt("blocking callback") }
    begin
      assert entered.pop
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      assert core.cancel("turn-1"), "cancel must find the already-registered turn"
      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
      assert_operator elapsed, :<, 2.0, "cancel was blocked by the callback subscriber (#{elapsed}s)"
    ensure
      release.push(true)
      assert submitter.join(5), "submit_prompt thread did not finish"
      core.dispose
      remove_temp_dir(root)
    end
  end

  def test_cancel_while_parked_clears_pending_and_emits_cancellation
    root = mint_test_root
    core = Rubik::API::HeadlessCore.new(provider: ScriptedProvider.new(['{"tool": "risky_tool", "args": {"value": "x"}}', FINISH_CALL]),
                                        root_dir: root)
    core.tool_registry.register(RecordingTool.new)
    handle = core.subscribe
    queue = core.queue_for(handle)
    begin
      turn_id = core.submit_prompt("park on approval")
      requested = nil
      loop do
        event = queue.pop
        requested = event if event["type"] == "approval_requested"
        break if requested
      end
      assert_equal 1, core.approvals.pending.size
      assert core.cancel(turn_id)
      refute_nil wait_for_event(core, "turn_finished")
      assert_empty core.approvals.pending
      assert_empty core.snapshot["pending_approvals"]
      cancelled = core.events.recent_events.find do |e|
        e["type"] == "approval_resolved" && e["approval_id"] == requested["approval_id"] &&
          e["decision"] == "deny" && e["reason"] == "cancelled"
      end
      refute_nil cancelled, "expected approval_resolved(cancelled) in #{core.events.recent_events.map { |e| e['type'] }}"
      assert(core.events.recent_events.any? { |e| e["type"] == "turn_finished" && e["kind"] == "cancelled" })
    ensure
      core.dispose
      remove_temp_dir(root)
    end
  end

  def test_approval_deny_precedes_pre_execution_auto_apply
    root = mint_test_root
    path = File.join(root, "notes.txt")
    File.write(path, "original")
    config = Rubik::Config.new(root_dir: root)
    config.set("buffer.auto_apply", "on_test")
    provider = ScriptedProvider.new(['{"tool": "run_tests", "args": {}}', FINISH_CALL])
    core = Rubik::API::HeadlessCore.new(provider: provider, root_dir: root, config: config)
    tool = RecordingTool.new(name: "run_tests")
    core.tool_registry.register(tool)
    handle = core.subscribe
    queue = core.queue_for(handle)
    begin
      core.buffer_manager.write("notes.txt", "staged on disk")
      core.submit_prompt("run tests")
      requested = loop do
        event = queue.pop
        break event if event["type"] == "approval_requested"
      end
      assert core.resolve_approval(requested["approval_id"], :deny)
      loop { break if queue.pop["type"] == "turn_finished" }
      assert_equal "original", File.read(path), "denied approval must not flush staged buffer edits"
      assert_empty tool.executions, "denied tool must not execute"
      assert core.buffer_manager.dirty?("notes.txt"), "buffer edit should remain staged"
    ensure
      core.dispose
      remove_temp_dir(root)
    end
  end

  def test_approval_allow_flushes_pre_execution_auto_apply
    root = mint_test_root
    path = File.join(root, "notes.txt")
    File.write(path, "original")
    config = Rubik::Config.new(root_dir: root)
    config.set("buffer.auto_apply", "on_test")
    core = Rubik::API::HeadlessCore.new(provider: ScriptedProvider.new(['{"tool": "run_tests", "args": {}}', FINISH_CALL]),
                                        root_dir: root, config: config)
    tool = RecordingTool.new(name: "run_tests")
    core.tool_registry.register(tool)
    handle = core.subscribe
    queue = core.queue_for(handle)
    begin
      core.buffer_manager.write("notes.txt", "staged on disk")
      core.submit_prompt("run tests")
      requested = loop do
        event = queue.pop
        break event if event["type"] == "approval_requested"
      end
      assert core.resolve_approval(requested["approval_id"], :allow)
      loop { break if queue.pop["type"] == "turn_finished" }
      assert_equal "staged on disk", File.read(path), "approved call should flush staged edits"
      assert_equal 1, tool.executions.size
    ensure
      core.dispose
      remove_temp_dir(root)
    end
  end

  def test_circuit_open_skips_approval_request
    root = mint_test_root
    config = Rubik::Config.new(root_dir: root)
    config.set("tools.circuit_breaker", { "enabled" => true, "threshold" => 1, "cooldown_seconds" => 60 })
    core = Rubik::API::HeadlessCore.new(provider: ScriptedProvider.new(['{"tool": "failing_tool", "args": {}}',
                                                                        '{"tool": "failing_tool", "args": {}}',
                                                                        FINISH_CALL]),
                                        root_dir: root, config: config)
    tool = RecordingTool.new(name: "failing_tool", on_execute: ->(_args) { raise "boom" })
    core.tool_registry.register(tool)
    begin
      core.submit_prompt("call twice")
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5.0
      loop do
        pending = core.events.recent_events.select { |e| e["type"] == "approval_requested" }
        approval = pending.first
        core.resolve_approval(approval["approval_id"], :allow) if approval && !approval["resolved"]
        break if core.events.recent_events.count { |e| e["type"] == "tool_result" } >= 2 ||
                 Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

        sleep 0.01
      end
      assert_equal 1, core.events.recent_events.count { |e| e["type"] == "approval_requested" },
                   "a circuit-blocked tool call must not trigger approval"
      assert_equal 1, tool.executions.size
    ensure
      core.dispose
      remove_temp_dir(root)
    end
  end

  def test_nested_ui_approval_suppressed_after_api_approval
    root = mint_test_root
    ui_answers = []
    core = Rubik::API::HeadlessCore.new(provider: ScriptedProvider.new(['{"tool": "nested_tool", "args": {}}', FINISH_CALL]),
                                        root_dir: root)
    core.tool_registry.register(RecordingTool.new(name: "nested_tool", on_execute: lambda { |_args|
      ui_answers << Rubik::Coeffects.get(core.ctx, Rubik::Coeffects::UI_APPROVAL).call("Confirm nested command?")
    }))
    handle = core.subscribe
    queue = core.queue_for(handle)
    begin
      core.submit_prompt("run nested")
      requested = loop do
        event = queue.pop
        break event if event["type"] == "approval_requested"
      end
      assert core.resolve_approval(requested["approval_id"], :allow)
      refute_nil wait_for_event(core, "turn_finished", count: 1)
      approval_requests = core.events.recent_events.select { |e| e["type"] == "approval_requested" }
      assert_equal 1, approval_requests.size, "nested UI_APPROVAL must not emit a second approval_requested"
      assert_equal ["y"], ui_answers, "nested UI_APPROVAL should see the already-approved verdict"
    ensure
      core.dispose
      remove_temp_dir(root)
    end
  end

  def test_nested_ui_approval_deny_still_blocks_execution
    root = mint_test_root
    ui_calls = 0
    core = Rubik::API::HeadlessCore.new(provider: ScriptedProvider.new(['{"tool": "nested_tool", "args": {}}', FINISH_CALL]),
                                        root_dir: root)
    tool = RecordingTool.new(name: "nested_tool", on_execute: lambda { |_args|
      ui_calls += 1
      Rubik::Coeffects.get(core.ctx, Rubik::Coeffects::UI_APPROVAL).call("Confirm nested command?")
    })
    core.tool_registry.register(tool)
    handle = core.subscribe
    queue = core.queue_for(handle)
    begin
      core.submit_prompt("run nested")
      requested = loop do
        event = queue.pop
        break event if event["type"] == "approval_requested"
      end
      assert core.resolve_approval(requested["approval_id"], :deny)
      refute_nil wait_for_event(core, "turn_finished")
      assert_empty tool.executions
      assert_equal 0, ui_calls
      assert_equal(1, core.events.recent_events.count { |e| e["type"] == "approval_requested" })
    ensure
      core.dispose
      remove_temp_dir(root)
    end
  end

  def test_edited_args_truncation_raises_contract_error
    stream = Rubik::API::EventStream.new(session_id: "s-args")
    gate = Rubik::API::ApprovalGate.new(event_stream: stream)
    waiter = Thread.new { gate.request(tool: "risky_tool", args: { "value" => "x" }) }
    approval_id = wait_for_pending(gate)
    refute_nil approval_id
    assert_raises(Rubik::API::ContractError) { gate.resolve(approval_id, :allow, args: { "items" => (1..201).to_a }) }
    assert_equal 1, gate.pending.size, "failed resolution must leave the approval pending"
    assert gate.resolve(approval_id, :allow, args: { "value" => "edited" })
    assert waiter.join(5)
  end

  def test_evented_provider_handles_enumerator_and_block_without_duplicates
    emitted = []
    emitter = ->(type, **payload) { emitted << [type, payload] }
    enum_provider = Object.new
    def enum_provider.stream_chat(_messages, _opts = {}, &)
      Enumerator.new do |y|
        y << TestApiHeadlessCore::Chunk.new("a")
        y << TestApiHeadlessCore::Chunk.new("b")
      end
    end
    wrapped = Rubik::API::EventedProvider.new(enum_provider, emitter: emitter)
    wrapped.stream_chat([])
    assert_equal [["assistant_delta", { turn_id: nil, delta: "a" }],
                  ["assistant_delta", { turn_id: nil, delta: "b" }],
                  ["assistant_message", { turn_id: nil, text: "ab" }]], emitted

    emitted.clear
    block_provider = Object.new
    def block_provider.stream_chat(_messages, _opts = {}, &block)
      block.call(TestApiHeadlessCore::Chunk.new("c"))
      :done
    end
    assert_equal :done, Rubik::API::EventedProvider.new(block_provider, emitter: emitter).stream_chat([])
    assert_equal [["assistant_delta", { turn_id: nil, delta: "c" }],
                  ["assistant_message", { turn_id: nil, text: "c" }]], emitted
  end

  def test_headless_core_does_not_mutate_caller_config
    root = mint_test_root
    caller_config = Rubik::Config.new(root_dir: root)
    caller_config.set("subagents.maestro_gate", true)
    core = Rubik::API::HeadlessCore.new(provider: ScriptedProvider.new([]), root_dir: root, config: caller_config)
    begin
      assert_equal false, core.config.fetch("subagents.maestro_gate")
      assert_equal true, caller_config.fetch("subagents.maestro_gate")
    ensure
      core.dispose
      remove_temp_dir(root)
    end
  end
end
