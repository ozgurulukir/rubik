# frozen_string_literal: true

require_relative "../test_helper"

# Issue #1010: a manager with live children stays registered for the
# process-exit sweep even when nothing else references it; only disposal
# kills the children and releases the registry.
class TestTaskManagerLifetimeIssue1010 < Minitest::Test
  def child_alive?(pid)
    Process.kill(0, pid)
    true
  rescue Errno::ESRCH
    false
  end

  def wait_for_exit(pid)
    wait_until(5.0, step: 0.01) { !child_alive?(pid) }
  end

  def test_exit_sweep_kills_the_child_of_a_dropped_manager
    guard = Rubik::Security::Guard.new(command_allowlist: ["ruby"])
    manager = Rubik::Runtime::TaskManager.new(guard: guard)
    task = manager.start('ruby -e "sleep 30"')
    pid = task.pid
    assert child_alive?(pid)

    manager = nil # rubocop:disable Lint/UselessAssignment -- deliberate reference drop before the exit sweep
    GC.start
    Rubik::Runtime::TaskRegistry.sweep

    assert wait_for_exit(pid), "the exit sweep must kill a child whose manager was dropped"
  end

  def test_kill_all_keeps_manager_registered_for_later_children
    guard = Rubik::Security::Guard.new(command_allowlist: ["ruby"])
    manager = Rubik::Runtime::TaskManager.new(guard: guard)
    manager.kill_all
    assert_includes Rubik::Runtime::TaskRegistry.to_a, manager, "kill_all is operational, not disposal"

    task = manager.start('ruby -e "sleep 30"')
    assert child_alive?(task.pid)
    assert_includes Rubik::Runtime::TaskRegistry.to_a, manager, "later children must still be swept"
  ensure
    manager&.dispose
  end

  def test_dispose_kills_child_and_releases_registry_reference
    guard = Rubik::Security::Guard.new(command_allowlist: ["ruby"])
    manager = Rubik::Runtime::TaskManager.new(guard: guard)
    task = manager.start('ruby -e "sleep 30"')
    pid = task.pid
    assert child_alive?(pid)

    manager.dispose

    assert wait_for_exit(pid), "dispose must kill the child immediately"
    refute_includes Rubik::Runtime::TaskRegistry.to_a, manager
  end

  def test_registry_holds_managers_strongly_until_disposal
    registry = Rubik::Runtime::TaskRegistry
    manager = Rubik::Runtime::TaskManager.new
    assert_includes registry.to_a, manager

    manager.dispose
    refute_includes registry.to_a, manager
  end

  def test_disposing_the_bound_context_releases_the_manager_from_the_registry
    context = Rubik::Runtime::Context.new
    manager = Rubik::Runtime::TaskManager.new(context: context)
    assert_includes Rubik::Runtime::TaskRegistry.to_a, manager

    context.dispose

    refute_includes Rubik::Runtime::TaskRegistry.to_a, manager, "a disposed context must not leave a manager pinned"
  end

  def test_dispose_releases_the_registry_even_when_a_kill_fails
    manager = Rubik::Runtime::TaskManager.new
    failing = Rubik::Runtime::Task.new(id: "task-boom", pid: 123_456, status: :running)
    manager.instance_variable_get(:@tasks)["task-boom"] = failing
    failing_kill = ->(_pid, **_kwargs) { raise Errno::EPERM, "boom" }

    Rubik::Platform.stub(:kill_tree, failing_kill) do
      assert_raises(Errno::EPERM) { manager.dispose }
    end

    refute_includes Rubik::Runtime::TaskRegistry.to_a, manager
  end

  def test_failed_start_does_not_dispose_caller_shared_context
    disposed = false
    shared_ctx = Object.new
    shared_ctx.define_singleton_method(:on_dispose) { |&block| block }
    shared_ctx.define_singleton_method(:dispose) { disposed = true }

    guard = Rubik::Security::Guard.new(command_allowlist: ["nonexistent_rubik_cmd_xyz"])
    manager = Rubik::Runtime::TaskManager.new(guard: guard)

    assert_raises(Errno::ENOENT) do
      manager.start("nonexistent_rubik_cmd_xyz", ctx: shared_ctx)
    end
    refute disposed, "rollback_failed_start must not dispose a caller-owned shared context"
  ensure
    manager&.dispose
  end
end
