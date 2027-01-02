# frozen_string_literal: true

# Headless contract client used by test/unit/test_api_headless_core.rb in a
# clean subprocess. Requires ONLY the versioned API contract + implementation
# (and core LLM/tool leaves) — never test_helper, rubik, repl/, ui/ or Reline.
require "json"
require "tmpdir"
require "stringio"
require "rubik/api"
require "rubik/api/core"
require "rubik/llm/provider"
require "rubik/tools/base"
require "rubik/tools/result"

module ApiContractClient
  CHECKS = {} # rubocop:disable Style/MutableConstant -- populated by check() during run_all

  class ScriptedProvider < Rubik::LLM::BaseProvider
    def initialize(responses, block_seconds: 0.0)
      super()
      @responses = responses.dup
      @block_seconds = block_seconds
      @calls = 0
    end

    def complete(_messages, _opts = {})
      @calls += 1
      sleep @block_seconds if @calls == 1 && @block_seconds.positive?
      text = @responses.shift || '{"tool": "finish", "args": {"message": "done"}}'
      Rubik::LLM::Response.new(text: text)
    end
  end

  class RiskyTool < Rubik::Tools::BaseTool
    attr_reader :executions

    def initialize
      super(name: "risky_tool", risk: :execute, description: "contract test tool", params_schema: {})
      @executions = []
    end

    def execute(args = {})
      @executions << args
      Rubik::Tools::Result.new(tool_name: "risky_tool", status: :ok, output: "ran:#{args['value']}")
    end
  end

  RISKY_CALL = '{"tool": "risky_tool", "args": {"value": "original"}}'
  FINISH_CALL = '{"tool": "finish", "args": {"message": "all done"}}'

  module_function

  def check(name, condition, detail = nil)
    CHECKS[name] = condition ? true : (detail || false)
  end

  def with_core(responses, block_seconds: 0.0)
    Dir.mktmpdir("rubik-api-client") do |root_dir|
      tool = RiskyTool.new
      provider = ScriptedProvider.new(responses, block_seconds: block_seconds)
      core = Rubik::API::HeadlessCore.new(provider: provider, root_dir: root_dir, session_id: "client-session")
      core.tool_registry.register(tool)
      begin
        yield core, tool
      ensure
        core.dispose
      end
    end
  end

  def collect(core, handle, on_event: nil)
    queue = core.queue_for(handle)
    events = []
    loop do
      event = queue.pop
      events << event
      on_event&.call(event)
      break if event["type"] == "turn_finished"
    end
    events
  end

  def consistent_sequence?(events)
    events.each_with_index.all? { |e, i| e["seq"] == i + 1 }
  end

  def json_roundtrip?(events)
    events.all? { |e| JSON.parse(JSON.generate(e)) == e }
  end

  def run_all
    check("version", Rubik::API::API_VERSION == "1.0", Rubik::API::API_VERSION)

    # 1. Full turn: deltas, message, completion, seq/JSON/id invariants.
    with_core([FINISH_CALL]) do |core, _tool|
      handle = core.subscribe
      turn_id = core.submit_prompt("say hi")
      events = collect(core, handle)
      types = events.map { |e| e["type"] }
      check("full_turn_events", ["turn_started", "assistant_delta", "assistant_message", "turn_finished"] - types == [], types)
      check("full_turn_finished", events.last["kind"] == "completed" && events.last["output"] == "all done", events.last)
      check("full_turn_seq", consistent_sequence?(events), events.map { |e| e["seq"] })
      check("full_turn_json", json_roundtrip?(events))
      check("full_turn_ids", events.all? { |e| e["session_id"] == "client-session" && e["turn_id"] == turn_id })
      check("full_turn_v", events.all? { |e| e["v"] == Rubik::API::API_VERSION && !e["ts"].empty? })
    end

    # 2. Approval allow + edited args + real tool execution.
    with_core([RISKY_CALL, FINISH_CALL]) do |core, tool|
      handle = core.subscribe
      core.submit_prompt("run risky")
      events = collect(core, handle, on_event: lambda { |e|
        core.resolve_approval(e["approval_id"], :allow, args: { "value" => "edited" }) if e["type"] == "approval_requested"
      })
      types = events.map { |e| e["type"] }
      req = events.find { |e| e["type"] == "approval_requested" }
      result = events.find { |e| e["type"] == "tool_result" }
      check("approval_allow_flow", (types & ["tool_call", "approval_requested", "approval_resolved", "tool_result"]).size == 4, types)
      check("approval_allow_fields", req && req["tool"] == "risky_tool" && req["risk"] == "execute" && req["args"]["value"] == "original", req)
      check("approval_allow_decision", events.any? { |e| e["type"] == "approval_resolved" && e["decision"] == "allow" })
      check("approval_allow_result", result && result["status"] == "ok" && result["output"] == "ran:edited", result)
      check("approval_allow_executed", tool.executions == [{ "value" => "edited" }], tool.executions)
    end

    # 3. Approval deny: no tool execution, tool_result error, turn completes.
    with_core([RISKY_CALL, FINISH_CALL]) do |core, tool|
      handle = core.subscribe
      core.submit_prompt("run risky")
      events = collect(core, handle, on_event: lambda { |e|
        core.resolve_approval(e["approval_id"], :deny) if e["type"] == "approval_requested"
      })
      result = events.find { |e| e["type"] == "tool_result" }
      check("approval_deny_result", result && result["status"] == "error" && !result["error"].to_s.empty?, result)
      check("approval_deny_not_executed", tool.executions.empty?, tool.executions)
      check("approval_deny_finished", events.last["type"] == "turn_finished" && ["completed", "error"].include?(events.last["kind"]))
    end

    # 4. allow_always suppresses subsequent approval requests.
    with_core([RISKY_CALL, RISKY_CALL, FINISH_CALL]) do |core, tool|
      handle = core.subscribe
      core.submit_prompt("run twice")
      events = collect(core, handle, on_event: lambda { |e|
        core.resolve_approval(e["approval_id"], :allow_always) if e["type"] == "approval_requested"
      })
      check("approval_always_single_request", events.one? { |e| e["type"] == "approval_requested" })
      check("approval_always_executed_twice", tool.executions.size == 2, tool.executions)
    end

    # 5. Cancel promptness with blocking provider.
    with_core([FINISH_CALL], block_seconds: 10.0) do |core, _tool|
      handle = core.subscribe
      turn_id = core.submit_prompt("blocking")
      start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      sleep 0.05 # let the provider enter its blocking call
      core.cancel(turn_id)
      events = collect(core, handle)
      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - start
      check("cancel_prompt", elapsed < 1.0, elapsed)
      check("cancel_kind", events.last["type"] == "turn_finished" && events.last["kind"] == "cancelled", events.last)
    end

    # 6. Snapshot + replay subscription + filtering + notice(wake: true).
    with_core([RISKY_CALL, FINISH_CALL]) do |core, _tool|
      handle = core.subscribe
      core.submit_prompt("inspect")
      queue = core.queue_for(handle)
      requested = nil
      loop do
        e = queue.pop
        if e["type"] == "approval_requested"
          requested = e
          break
        end
      end
      snap = core.snapshot
      check("snapshot_pending", snap["pending_approvals"].any? { |a| a["approval_id"] == requested["approval_id"] }, snap)
      check("snapshot_recent", snap["recent_events"].size >= 5 && snap["seq"] == snap["recent_events"].last["seq"])
      replay = core.subscribe({ "types" => ["approval_requested"] }, replay: true)
      replayed = core.queue_for(replay)
      first = replayed.pop
      check("replay_filter", first["type"] == "approval_requested" && first["approval_id"] == requested["approval_id"], first)
      check("unsubscribe", core.unsubscribe(replay) && !core.unsubscribe(replay))
      core.notify(kind: "wake", text: "wake up", wake: true)
      check("notice_wake", core.events.recent_events.last["wake"] == true)
      core.resolve_approval(requested["approval_id"], :deny)
      events = collect(core, handle)
      check("snapshot_turn_finished", events.last["type"] == "turn_finished")
    end

    # 7. Command surface (structured result) + dmesg shows contract events.
    with_core([FINISH_CALL]) do |core, _tool|
      core.submit_prompt("say hi")
      sleep 0.05
      help = core.run_command("!help")
      status = core.run_command("!status")
      dmesg = core.run_command("!dmesg -n 30")
      unknown = core.run_command("!nonexistent")
      check("command_help", help["status"] == "ok" && help["output"].include?("!dmesg"), help)
      check("command_status", status["status"] == "ok" && status["output"].include?("session=client-session"), status)
      check("command_dmesg_events", dmesg["status"] == "ok" && dmesg["output"].include?("api_event:turn_finished"), dmesg["output"])
      check("command_unknown", unknown["status"] == "unknown" && unknown["handled"] == false, unknown)
      custom = core.commands.register("ping") { |_args, ctx| ctx.puts "pong" }
      check("command_custom", custom && core.run_command("!ping")["output"].strip == "pong")
    end

    # 8. Dispose: pending approval waiter woken, subscriptions removed, no thread leak.
    baseline = Thread.list.size
    with_core([RISKY_CALL, FINISH_CALL]) do |core, _tool|
      handle = core.subscribe
      core.submit_prompt("park")
      queue = core.queue_for(handle)
      loop do
        break if queue.pop["type"] == "approval_requested"
      end
      core.dispose
      check("dispose_pending_cleared", core.approvals.pending.empty?)
      check("dispose_subscription_removed", !core.unsubscribe(handle))
      check("dispose_turn_finished", core.events.recent_events.any? { |e| e["type"] == "turn_finished" })
      begin
        core.submit_prompt("after dispose")
        check("dispose_fails_fast", false)
      rescue Rubik::API::ContractError
        check("dispose_fails_fast", true)
      end
    end
    sleep 0.05
    check("dispose_no_thread_leak", Thread.list.size == baseline, "baseline=#{baseline} now=#{Thread.list.size}")

    # 9. Architectural footprint of this client process.
    reline_loaded = $LOADED_FEATURES.any? { |p| p.match?(%r{/rubik/(repl|ui)/}i) || p.match?(/reline/i) }
    check("no_repl_or_reline_loaded", !reline_loaded, $LOADED_FEATURES.grep(%r{/rubik/(repl|ui)/}i))

    # 10. Contract hardening: finite-safe payloads, eager filter validation,
    # mutation isolation, and COMMANDS vocabulary alignment.
    with_core([FINISH_CALL]) do |core, _tool|
      check("commands_notify", Rubik::API::COMMANDS.include?("notify"))
      check("invalid_filter_eager", begin
        core.subscribe({ "types" => ["bogus_event"] })
        false
      rescue Rubik::API::ContractError
        true
      end)
      seq_before = core.events.seq
      emitted = core.events.emit("notice", kind: "info", score: Float::NAN)
      last = core.events.recent_events.last
      check("nan_payload_json_safe", emitted["score"] == "NaN" && last["score"] == "NaN" &&
                                     JSON.parse(JSON.generate(last)) == last && last["seq"] == seq_before + 1, last)
      emitted["type"] = "mutated"
      check("event_ring_isolation", core.events.recent_events.last["type"] == "notice")
    end

    CHECKS
  end
end

report = begin
  { "ok" => true, "checks" => ApiContractClient.run_all }
rescue StandardError => e
  { "ok" => false, "error" => "#{e.class}: #{e.message}", "backtrace" => e.backtrace.first(8), "checks" => ApiContractClient::CHECKS }
end
puts JSON.generate(report)
exit(report["ok"] && report["checks"].values.all? { |v| v == true } ? 0 : 1)
