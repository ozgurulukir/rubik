# frozen_string_literal: true

require_relative "../test_helper"

# Issue #1010, finding 1: a dispatcher swap must carry the context side of
# each subscription with the block, so disposing that context unsubscribes
# the listener from the NEW dispatcher (not just the stopped old one).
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
