# frozen_string_literal: true

require_relative "../test_helper"
require "timeout"

# Regressions for subagent teardown and durable persistence (#680): a settled
# run keeps its outcome, blocking kill/sweep work stays off the supervisor
# monitor, and a failed transcript write never passes the durability gate.
class TestSubagentTeardownAndDurability < Minitest::Test
  def setup
    @ws_root = mint_test_root
    @root_context = Rubik::Runtime::Context.new
    @bus = Rubik::EventBus.new
    @supervisors = []
  end

  def teardown
    @supervisors.each(&:shutdown_all)
    @root_context.dispose unless @root_context.disposed?
    remove_temp_dir(@ws_root) if @ws_root
  end

  def new_supervisor(provider: done_provider, config: nil)
    sup = Rubik::Orchestrator::Subagent::Supervisor.new(
      root_context: @root_context, event_bus: @bus, root_dir: @ws_root,
      provider: provider, config: config
    )
    @supervisors << sup
    sup
  end

  def done_provider(content = "All done")
    resp = Struct.new(:content, :tool_calls).new(content, [])
    provider = Object.new
    provider.define_singleton_method(:complete) { |_hist, _opts = {}| resp }
    provider
  end

  def settled_instance(sup, role)
    inst = sup.spawn(role: role, prompt: "first task", max_steps: 2)
    wait_until { inst.terminal_and_settled? }
    inst
  end

  def test_killing_a_settled_subagent_keeps_its_result_and_writes_no_cancellation
    sup = new_supervisor
    inst = settled_instance(sup, "Keeper")
    journal_path = inst.journal_path
    before = File.read(journal_path)

    assert_equal :already_finished, sup.kill(inst.id)

    assert_equal :completed, inst.state, "a settled run must not be flipped to :canceling"
    assert_equal "All done", inst.result, "its result survives the kill request"
    assert_same inst, sup.get(inst.id)
    assert_equal before, File.read(journal_path), "no cancelled record may follow run_finished"
  end

  def test_manage_subagents_kill_reports_settled_runs_as_already_finished
    sup = new_supervisor
    inst = settled_instance(sup, "Reporter")
    tool = Rubik::Tools::ManageSubagentsTool.new(supervisor: sup)

    out = tool.execute(action: "kill", conversation_ids: [inst.id])

    assert_includes out, "Already finished subagent(s): #{inst.id}"
    assert_includes out, "left untouched"
    refute_includes out, "Killed subagent(s): #{inst.id}"
  end

  def test_kill_does_not_hold_the_supervisor_monitor_during_instance_teardown
    gate = Queue.new
    provider = Object.new
    provider.define_singleton_method(:complete) { |_h, _o = {}| gate.pop }
    sup = new_supervisor(provider: provider)
    inst = sup.spawn(role: "Blocked", prompt: "work")
    wait_until { inst.state == :running }

    entered = Queue.new
    release = Queue.new
    calls = 0
    inst.define_singleton_method(:kill) do |**_kwargs|
      calls += 1
      if calls == 1
        entered << true
        release.pop
      end
      true
    end

    killer = Thread.new { sup.kill(inst.id) }
    Timeout.timeout(3) { entered.pop }

    listed = Timeout.timeout(1) { sup.list }
    assert_includes listed.map(&:id), inst.id, "list must answer while a kill is unwinding"

    release << :go
    Timeout.timeout(3) { killer.join }
  ensure
    gate << :release if gate
    release << :go if release
  end

  def test_reap_orphans_does_not_hold_the_supervisor_monitor_during_the_sweep
    sup = new_supervisor
    entered = Queue.new
    release = Queue.new
    calls = 0
    sup.define_singleton_method(:reap_finished!) do |**_kwargs|
      calls += 1
      if calls == 1
        entered << true
        release.pop
      end
      []
    end

    sweeper = Thread.new { sup.reap_orphans }
    Timeout.timeout(3) { entered.pop }
    Timeout.timeout(1) { sup.list }

    release << :go
    Timeout.timeout(3) { sweeper.join }
  ensure
    release << :go if release
  end

  def test_spawn_does_not_hold_the_supervisor_monitor_while_releasing_the_worker
    entered = Queue.new
    release = Queue.new
    calls = 0
    original_new = Rubik::Orchestrator::Subagent::Instance.method(:new)
    factory = lambda do |**opts|
      inst = original_new.call(**opts)
      inst.define_singleton_method(:release_start!) do
        calls += 1
        if calls == 1
          entered << true
          release.pop
        end
        true
      end
      inst
    end

    sup = nil
    spawned = nil
    thread = nil
    Rubik::Orchestrator::Subagent::Instance.stub(:new, factory) do
      sup = new_supervisor
      thread = Thread.new { spawned = sup.spawn(role: "Slow Start", prompt: "work") }
      Timeout.timeout(3) { entered.pop }
      Timeout.timeout(1) { sup.list }
      release << :go
      Timeout.timeout(3) { thread.join }
    end
    refute_nil spawned, "the spawn must still complete"
  ensure
    release << :go if release
  end

  def test_transcript_save_replaces_the_file_atomically
    path = File.join(@ws_root, ".rubik", "subagents", "atomic", "transcript.jsonl")
    formatter = Rubik::Orchestrator::Subagent::TranscriptFormatter
    assert formatter.save!(path, [{ role: "system", content: "S" }, { role: "user", content: "first" }], Monitor.new)

    calls = []
    writer = Rubik::Platform.method(:atomic_write)
    spy = lambda do |target, content|
      calls << [target, content]
      writer.call(target, content)
    end
    Rubik::Platform.stub(:atomic_write, spy) do
      assert formatter.save!(path, [{ role: "user", content: "second" }], Monitor.new)
    end

    # Other live components may write unrelated files through
    # Platform.atomic_write; only calls for this transcript prove the
    # once-per-save contract.
    target_calls = calls.select { |target, _content| target == path }
    assert_equal 1, target_calls.size
    assert_includes target_calls.first[1], "second"
    assert_includes File.read(path), "second"
    assert_empty Dir.glob(File.join(File.dirname(path), "*.tmp.*")), "no temp file may be left behind"
  end

  def test_failed_transcript_save_keeps_the_previous_file
    path = File.join(@ws_root, ".rubik", "subagents", "failed-save", "transcript.jsonl")
    formatter = Rubik::Orchestrator::Subagent::TranscriptFormatter
    assert formatter.save!(path, [{ role: "user", content: "good history" }], Monitor.new)

    Rubik::Platform.stub(:atomic_write, ->(*) { raise "disk full" }) do
      captured = capture_io do
        assert_nil formatter.save!(path, [{ role: "user", content: "replacement" }], Monitor.new)
      end
      assert_includes captured[1], "Failed to save"
    end

    assert_includes File.read(path), "good history"
    refute_includes File.read(path), "replacement"
  end

  def test_a_failed_transcript_save_is_not_durable_for_reaping
    sup = new_supervisor
    inst = settled_instance(sup, "Fragile")
    assert File.exist?(inst.transcript_uri)

    # A torn rewrite left a short file, but the successful-save marker is
    # absent — existence alone must not open the reaping gate (#680).
    File.write(inst.transcript_uri, '{"role":"user"')
    inst.instance_variable_set(:@transcript_path, nil)

    assert_equal [], sup.reap_finished!(force: true)
    assert sup.instances.key?(inst.id)
    refute inst.history.empty?

    inst.send(:save_transcript!)
    assert_equal [inst.id], sup.reap_finished!(force: true)
  end
end
