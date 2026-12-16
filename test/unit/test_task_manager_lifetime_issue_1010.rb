# frozen_string_literal: true

require_relative "../test_helper"

# Issue #1010, finding 3: a manager with live children must stay strongly
# registered for the process-exit sweep, even if the caller drops its own
# reference. Explicit disposal kills the child and releases the registry.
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

  def test_exit_sweep_keeps_child_of_dropped_manager
    guard = Rubik::Security::Guard.new(command_allowlist: ["ruby"])
    manager = Rubik::Runtime::TaskManager.new(guard: guard)
    task = manager.start('ruby -e "sleep 30"')
    pid = task.pid
    assert child_alive?(pid)

    manager = nil # rubocop:disable Lint/UselessAssignment -- deliberate reference drop before the exit sweep
    GC.start
    Rubik::Runtime::TaskRegistry.sweep

    assert wait_for_exit(pid), "at_exit sweep must kill a child whose manager was dropped"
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
end
