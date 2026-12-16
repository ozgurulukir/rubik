# frozen_string_literal: true

require_relative "../test_helper"

# Issue #1010: disposing a context removes its subscriptions from whichever
# dispatcher is current, across any number of dispatcher swaps.
class TestEventBusIssue1010 < Minitest::Test
  def test_migrated_context_unsubscribes_from_new_dispatcher_on_dispose
    bus = Rubik::EventBus.new
    old_dispatcher = bus.dispatcher
    context = Rubik::Runtime::Context.new
    received = []
    bus.subscribe(:migrated, context: context) { |payload| received << payload[:seq] }

    new_dispatcher = Rubik::Kernel::Dispatcher.new
    bus.dispatcher = new_dispatcher
    assert old_dispatcher.stopped?

    bus.emit(:migrated, seq: 1)
    assert_equal [1], received, "subscription must survive a dispatcher swap"

    context.dispose
    bus.emit(:migrated, seq: 2)
    assert_equal [1], received, "disposed context must unsubscribe on the migrated dispatcher"
  ensure
    new_dispatcher&.stop
    bus&.stop
  end

  def test_shared_listener_block_keeps_per_event_contexts_across_swap
    bus = Rubik::EventBus.new
    context_a = Rubik::Runtime::Context.new
    context_b = Rubik::Runtime::Context.new
    received_a = []
    received_b = []
    listener = lambda do |payload|
      (payload[:event] == :a ? received_a : received_b) << payload[:seq]
    end
    bus.subscribe(:a, context: context_a, &listener)
    bus.subscribe(:b, context: context_b, &listener)

    second = Rubik::Kernel::Dispatcher.new
    bus.dispatcher = second
    assert_equal 1, second.subscribers(:a).size, "one block means one subscription per event"
    assert_equal 1, second.subscribers(:b).size

    context_a.dispose
    bus.emit(:a, seq: 1, event: :a)
    bus.emit(:b, seq: 2, event: :b)
    assert_empty received_a, "disposing ctx_a must not remove the live :b subscription"
    assert_equal [2], received_b
  ensure
    second&.stop
    bus&.stop
  end

  def test_same_block_on_one_event_keeps_one_subscription_per_context_across_swaps
    bus = Rubik::EventBus.new
    context_a = Rubik::Runtime::Context.new
    context_b = Rubik::Runtime::Context.new
    received = []
    listener = ->(payload) { received << payload[:seq] }
    bus.subscribe(:shared, context: context_a, &listener)
    bus.subscribe(:shared, context: context_b, &listener)

    2.times { bus.dispatcher = Rubik::Kernel::Dispatcher.new }
    assert_equal 2, bus.dispatcher.subscribers(:shared).size, "a swap must not multiply registrations"

    context_a.dispose
    bus.emit(:shared, seq: 1)
    assert_equal [1], received, "disposing one context must leave the other registration live"

    context_b.dispose
    bus.emit(:shared, seq: 2)
    assert_equal [1], received
  ensure
    bus&.stop
  end

  def test_swaps_do_not_stack_context_inverses
    bus = Rubik::EventBus.new
    context = Rubik::Runtime::Context.new
    bus.subscribe(:a, context: context) { nil }
    bus.subscribe(:b, context: context) { nil }
    baseline = context.disposable_count

    3.times { bus.dispatcher = Rubik::Kernel::Dispatcher.new }

    assert_equal baseline, context.disposable_count, "one inverse per registration, never one per swap"
  ensure
    bus&.stop
  end

  def test_listener_subscribed_after_a_swap_is_removed_by_its_context_after_the_next_swap
    bus = Rubik::EventBus.new
    bus.dispatcher = Rubik::Kernel::Dispatcher.new
    context = Rubik::Runtime::Context.new
    received = []
    bus.subscribe(:late, context: context) { |payload| received << payload[:seq] }

    bus.dispatcher = Rubik::Kernel::Dispatcher.new
    bus.emit(:late, seq: 1)
    context.dispose
    bus.emit(:late, seq: 2)

    assert_equal [1], received
  ensure
    bus&.stop
  end

  def test_failed_swap_leaves_both_dispatchers_untouched
    bus = Rubik::EventBus.new
    old_dispatcher = bus.dispatcher
    2.times { bus.subscribe(:stable) { nil } }
    failing = Rubik::Kernel::Dispatcher.new
    calls = 0
    failing.define_singleton_method(:subscribe) do |*args, **kwargs, &block|
      calls += 1
      raise "boom" if calls == 2

      super(*args, **kwargs, &block)
    end

    assert_raises(RuntimeError) { bus.dispatcher = failing }

    assert_same old_dispatcher, bus.dispatcher, "a failed swap must keep the current dispatcher"
    refute old_dispatcher.stopped?
    assert_empty failing.subscribers(:stable), "a retry must not be able to register a listener twice"
  ensure
    failing&.stop
    bus&.stop
  end

  def test_unsubscribing_migrated_listener_does_not_reintroduce_on_next_swap
    bus = Rubik::EventBus.new
    received = []
    listener = bus.subscribe(:swap_twice) { |payload| received << payload[:seq] }

    second = Rubik::Kernel::Dispatcher.new
    bus.dispatcher = second
    bus.unsubscribe(:swap_twice, listener)

    third = Rubik::Kernel::Dispatcher.new
    bus.dispatcher = third
    bus.emit(:swap_twice, seq: 1)

    assert_empty received
  ensure
    second&.stop
    third&.stop
    bus&.stop
  end
end
