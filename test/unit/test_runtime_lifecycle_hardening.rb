# frozen_string_literal: true

require_relative "../test_helper"
require "json"
require "stringio"

# Lifecycle hardening for runtime fibers, contexts, probes, logs and overlay
# dispatch (issue #690). Each test pins a state transition that used to leak or
# invert a lock order.
class TestRuntimeLifecycleHardening < Minitest::Test
  def setup
    @temp_dir = Dir.mktmpdir("rubik_runtime_hardening")
  end

  def teardown
    remove_temp_dir(@temp_dir)
  end

  def test_reregistering_fiber_disposes_previous_instance_before_replacement
    manager = Rubik::Runtime::Manager.new
    events = []
    first = Rubik::Runtime::ComponentFiber.new(name: "x") do |ctx|
      events << :first
      ctx.on_dispose { events << :first_inverse }
    end
    manager.register_fiber(first)
    assert_equal [:first], events

    second = Rubik::Runtime::ComponentFiber.new(name: "x") { |_ctx| events << :second }
    manager.register_fiber(second)

    assert_includes events, :first_inverse
    assert_equal :first_inverse, events[1], "the old inverse must run before the new factory"
    assert_same second, manager.fibers["x"]
  ensure
    manager&.dispose!
  end

  def test_late_inverse_on_disposed_context_runs_immediately
    ctx = Rubik::Runtime::Context.new
    manager = Rubik::Runtime::Manager.new(ctx)
    ctx.dispose
    ran = false

    ctx.on_dispose { ran = true }

    assert ran, "a sealed accumulator must run the late inverse instead of dropping it"
    assert_equal 0, ctx.disposable_count
    assert manager.disposed? == false
  end

  def test_probe_dispose_after_reaping_does_not_signal_process_group
    ctx = Rubik::Runtime::Context.new
    probe = Rubik::Runtime::RepairProbe.new(root_dir: @temp_dir)
    signals = []

    kill_stub = lambda do |signal, pid|
      signals << [signal, pid]
      1
    end
    Process.stub(:kill, kill_stub) do
      result = probe.send(:run_probe_process, ["echo"], ["--help"], "echo", ctx)
      assert_equal [true, nil], result
      ctx.dispose
    end

    assert_empty signals, "a reaped probe must not KILL a possibly reused process group"
  end

  def test_diagnose_sanitizes_invalid_utf8_tagged_output
    bad = "\xFF".dup.force_encoding(Encoding::UTF_8)

    failure = Rubik::Runtime::DiagnosticEngine.diagnose(cmd: "tool", exit_code: 1, stderr: bad)

    assert_kind_of Rubik::Runtime::ExecutionFailure, failure
    assert_predicate failure.stderr, :valid_encoding?
    refute_nil failure.category
  end

  def test_dmesg_log_sanitizes_invalid_utf8_message_and_facility
    dmesg = Rubik::Kernel::Dmesg.new
    bad = "\xFF".dup.force_encoding(Encoding::UTF_8)

    record = dmesg.log(:probe, :info, bad, facility_id: bad)

    assert_predicate record.message, :valid_encoding?
    assert_predicate record.facility_id, :valid_encoding?
    assert JSON.generate(record.to_h)
  end

  def test_skills_validator_warns_on_non_string_frontmatter_key
    skill, issues = Rubik::Skills::Validator.validate(
      dir_name: "demo", root: "/x/demo", scope: :project, path: "/x/demo/SKILL.md",
      frontmatter: { "name" => "demo", "description" => "d", 123 => "ignored" }
    )

    refute_nil skill, "an unknown frontmatter key is a warning, not a fatal issue"
    assert(issues.any? { |issue| issue.warning? && issue.field == :"123" })
  end

  def test_task_manager_evicts_old_terminal_tasks_and_ignores_their_ids
    manager = Rubik::Runtime::TaskManager.new(guard: Rubik::Security::Guard.new)
    now = Time.now
    tasks = 101.times.each_with_object({}) do |i, memo|
      id = "task-#{i + 1}"
      memo[id] = Rubik::Runtime::Task.new(id: id, command: "true", pid: 1,
                                          started_at: now - (101 - i), ended_at: now - (101 - i),
                                          status: :completed, exit_code: 0)
    end
    manager.instance_variable_set(:@tasks, tasks)

    Rubik::Runtime::TaskRetention.prune!(tasks)

    assert_equal 100, manager.list.size
    assert_nil manager.get("task-1")
    refute manager.kill("task-1")
    refute_nil manager.get("task-101")
  end

  def test_overlay_storage_requires_manifest_store_standalone
    lib_dir = File.expand_path("../../lib", __dir__)
    stdout, stderr, status = Open3.capture3(RbConfig.ruby, "-I", lib_dir, "-e",
                                            'require "rubik/runtime/overlay_storage"; puts Rubik::Runtime::OverlayStorage.name')

    assert_predicate status, :success?, stderr
    assert_includes stdout, "Rubik::Runtime::OverlayStorage"
  end
end
