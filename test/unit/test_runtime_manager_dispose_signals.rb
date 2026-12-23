# frozen_string_literal: true

require_relative "../test_helper"

# Issue #756: an Interrupt raised by a fiber's teardown inverse must not
# abandon the rest of Manager#dispose! (complete-drain contract, AGENTS.md
# §1.A). The signal is deferred, every remaining fiber and the root context
# still drain, @disposed seals only after the drain, and the FIRST signal
# re-raises — mirroring the pinned Context#dispose semantics.
class TestRuntimeManagerDisposeSignals < Minitest::Test
  def setup
    @ctx = Rubik::Runtime::Context.new
    @manager = Rubik::Runtime::Manager.new(@ctx)
    @torn_down = []
  end

  def teardown
    @manager.dispose! unless @ctx.disposed? || @manager.disposed?
    @ctx.dispose unless @ctx.disposed?
  end

  # Registers a fiber whose teardown inverse records the name and the
  # manager's disposed? value as observed from inside the drain.
  def register_worker(name, inverse: nil)
    torn_down = @torn_down
    manager = @manager
    @manager.register_component(name) do |sub_ctx|
      sub_ctx.on_dispose do
        torn_down << [name, manager.disposed?]
        inverse&.call
      end
      Object.new
    end
  end

  def test_interrupt_from_first_disposed_fiber_still_drains_all_fibers_and_root_context
    20.times { |i| register_worker("worker-#{i}") }
    @manager.register_component("bomb") do |sub_ctx|
      sub_ctx.on_dispose { raise Interrupt, "ctrl-c mid-teardown" }
      Object.new
    end

    error = assert_raises(Interrupt) { @manager.dispose! }
    assert_equal "ctrl-c mid-teardown", error.message

    assert_equal 20, @torn_down.size, "every fiber must still be torn down despite the deferred Interrupt"
    assert @ctx.disposed?, "the root context must be disposed after the drain"
    assert @manager.disposed?, "disposed? must seal once the drain completed"
    assert_empty @manager.fibers, "disposed fibers must be detached from the registry"
  end

  def test_disposed_stays_false_until_the_drain_completes
    register_worker("worker-early")
    register_worker("worker-late")
    register_worker("probe")
    register_worker("bomb", inverse: -> { raise Interrupt, "ctrl-c" })

    assert_raises(Interrupt) { @manager.dispose! }

    assert_equal 4, @torn_down.size
    assert_equal [false, false, false, false], @torn_down.map(&:last),
                 "disposed? must stay false while the drain is still running"
    assert @manager.disposed?
  end

  def test_first_deferred_signal_wins_and_dispose_is_idempotent_afterwards
    register_worker("worker")
    # Registration order is reverse disposal order: "late" runs first, so its
    # Interrupt is the FIRST deferred signal.
    register_worker("bomb-1", inverse: -> { raise Interrupt, "late" })
    register_worker("bomb-2", inverse: -> { raise Interrupt, "early" })

    error = assert_raises(Interrupt) { @manager.dispose! }
    assert_equal "early", error.message, "the FIRST deferred signal must be re-raised"

    assert_equal 3, @torn_down.size, "no fiber may be skipped by a deferred signal"
    assert @ctx.disposed?

    # A retried dispose! is an idempotent no-op, not a recovery wedge.
    assert_nil @manager.dispose!
  end

  def test_registration_during_the_drain_is_rejected_and_does_not_leak
    entered = Queue.new
    release = Queue.new
    @manager.register_component("blocker") do |sub_ctx|
      sub_ctx.on_dispose do
        entered << :in
        release.pop
      end
      Object.new
    end

    disposer = Thread.new { @manager.dispose! }
    entered.pop

    # The disposal snapshot has been taken and the drain is in progress:
    # a fiber registered now would never be disposed (issue #756).
    assert_raises(Rubik::Runtime::ContextDisposedError) do
      @manager.register_component("late") { Object.new }
    end

    release << :go
    disposer.join(5)
    refute disposer.alive?, "dispose! must finish once the drain is released"

    assert @manager.disposed?
    assert_empty @manager.fibers, "a fiber registered mid-drain must not survive the seal"
  end

  def test_system_exit_from_fiber_teardown_also_drains_completely
    register_worker("worker")
    register_worker("exiting", inverse: -> { raise SystemExit, "exit during teardown" })

    error = assert_raises(SystemExit) { @manager.dispose! }
    assert_equal "exit during teardown", error.message

    assert_equal 2, @torn_down.size
    assert @ctx.disposed?
    assert @manager.disposed?
  end

  def test_register_fiber_reconciles_replacement_when_previous_dispose_raises_interrupt
    register_worker("slot", inverse: -> { raise Interrupt, "old slot interrupted" })
    replacement_activated = false

    error = assert_raises(Interrupt) do
      @manager.register_component("slot") do
        replacement_activated = true
        :new_instance
      end
    end

    assert_equal "old slot interrupted", error.message
    assert replacement_activated, "replacement fiber must still reconcile when previous dispose raises Interrupt"
    assert_equal :active, @manager.fibers["slot"].state
  end

  def test_unprovide_is_noop_when_manager_disposed
    @manager.provide(:svc, :value)
    @manager.dispose!

    assert_nil @manager.unprovide(:svc)
  end

  def test_handle_fiber_cycle_defers_interrupt_until_all_cycled_fibers_marked
    marked = []
    first = Object.new
    first.define_singleton_method(:name) { "cycle-a" }
    first.define_singleton_method(:mark_failed!) do |_err|
      marked << :first
      raise Interrupt, "cycle interrupt"
    end
    second = Object.new
    second.define_singleton_method(:name) { "cycle-b" }
    second.define_singleton_method(:mark_failed!) do |_err|
      marked << :second
    end

    error = assert_raises(Interrupt) { @manager.handle_fiber_cycle([first, second]) }
    assert_equal "cycle interrupt", error.message
    assert_equal [:first, :second], marked
  end
end
