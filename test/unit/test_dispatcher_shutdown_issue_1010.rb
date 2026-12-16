# frozen_string_literal: true

require_relative "../test_helper"

# Issue #1010, finding 2: every event accepted by post(true) must be
# delivered before shutdown completes, including events posted by many
# threads in the window between the drain barrier and the stop marker.
class TestDispatcherShutdownIssue1010 < Minitest::Test
  def teardown
    @shutdown_dispatcher&.stop(0.2)
  end

  def test_stop_flushes_every_accepted_event_under_concurrent_posting
    @shutdown_dispatcher = Rubik::Kernel::Dispatcher.new
    received = []
    mutex = Mutex.new
    @shutdown_dispatcher.subscribe(:shutdown) { |payload| mutex.synchronize { received << payload[:id] } }

    # Hold the worker inside one event so the whole accepted batch is
    # observable in the queue; release it and stop immediately, exercising
    # the drain path with 1600 queued accepted events.
    entered = Thread::Queue.new
    release = Thread::Queue.new
    @shutdown_dispatcher.subscribe(:gate) do
      entered.push(true)
      release.pop
    end
    assert @shutdown_dispatcher.post(:gate)
    entered.pop
    threads = Array.new(8) do |thread_id|
      Thread.new do
        200.times { |seq| assert @shutdown_dispatcher.post(:shutdown, id: (thread_id * 200) + seq) }
      end
    end
    threads.each(&:join)

    assert_equal 1600, @shutdown_dispatcher.queue_size
    release.push(true)
    assert @shutdown_dispatcher.stop(5.0)
    assert_equal 1600, received.size, "every accepted event must be delivered by stop"
    assert_equal 1600, received.uniq.size
    refute @shutdown_dispatcher.alive?
  end

  def test_post_after_shutdown_is_explicitly_refused
    @shutdown_dispatcher = Rubik::Kernel::Dispatcher.new
    assert @shutdown_dispatcher.stop(1.0)
    refute @shutdown_dispatcher.post(:after_stop), "a post after stop must return false, never silently queue"
  end

  class WedgedLogger
    attr_reader :warnings

    def initialize
      @warnings = []
    end

    def warn(message) = @warnings << message
    def error(*) = nil
  end

  def test_clean_stop_has_no_abandoned_warning_and_succeeding_drains
    logger = WedgedLogger.new
    @shutdown_dispatcher = Rubik::Kernel::Dispatcher.new(logger: logger)
    assert @shutdown_dispatcher.post(:shutdown, id: 1)
    drain = Thread.new { @shutdown_dispatcher.sync_drain(1.0) }

    assert @shutdown_dispatcher.stop(1.0)
    assert_equal true, drain.value, "a drain queued before CLOSED must succeed on a clean stop"
    assert_empty logger.warnings, "a clean stop must not report abandoned events"
  end

  def test_wedged_shutdown_fails_waiting_drains_instead_of_silently_dropping
    logger = WedgedLogger.new
    @shutdown_dispatcher = Rubik::Kernel::Dispatcher.new(logger: logger)
    entered = Thread::Queue.new
    release = Thread::Queue.new
    @shutdown_dispatcher.subscribe(:wedged) do
      entered.push(true)
      release.pop
    end
    assert @shutdown_dispatcher.post(:wedged)
    entered.pop # the worker is now blocked inside the subscriber
    20.times { assert @shutdown_dispatcher.post(:wedged, queued: true) }

    drain_results = Array.new(3) { Thread.new { @shutdown_dispatcher.sync_drain(5.0) } }
    # Wait until all three barriers are queued behind the accepted events,
    # then shut down deterministically without a fixed sleep.
    assert(wait_until(5.0, step: 0.01) do
      @shutdown_dispatcher.instance_variable_get(:@queue).size >= 3
    end)
    assert @shutdown_dispatcher.stop(0.1)
    results = drain_results.map(&:value)
    release.push(true)

    assert results.all? { |result| result == false },
           "drains abandoned by shutdown must return false, not true"
    assert(logger.warnings.any? { |message| message.include?("abandoned") },
           "abandoned events must be reported through the logger")
  end
end
