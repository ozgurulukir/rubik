# frozen_string_literal: true

require_relative "../test_helper"

# Issue #1010: every event accepted by post(true) is delivered before
# shutdown completes, or the loss is reported to the caller.
class TestDispatcherShutdownIssue1010 < Minitest::Test
  def teardown
    @shutdown_dispatcher&.stop(0.2)
  end

  def test_stop_flushes_every_accepted_event_under_concurrent_posting
    @shutdown_dispatcher = Rubik::Kernel::Dispatcher.new
    received = []
    mutex = Mutex.new
    @shutdown_dispatcher.subscribe(:shutdown) { |payload| mutex.synchronize { received << payload[:id] } }

    # Hold the worker inside one event so the accepted batch is observable
    # in the queue before the stop drains it.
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

  class RecordingLogger
    attr_reader :warnings

    def initialize
      @warnings = []
    end

    def warn(message) = @warnings << message
    def error(*) = nil
  end

  def wedged_dispatcher(logger)
    @shutdown_dispatcher = Rubik::Kernel::Dispatcher.new(logger: logger)
    entered = Thread::Queue.new
    release = Thread::Queue.new
    @shutdown_dispatcher.subscribe(:gate) do
      entered.push(true)
      release.pop
    end
    assert @shutdown_dispatcher.post(:gate)
    entered.pop
    [entered, release]
  end

  def test_clean_stop_has_no_abandoned_warning_and_succeeding_drains
    logger = RecordingLogger.new
    _entered, release = wedged_dispatcher(logger)
    assert @shutdown_dispatcher.post(:shutdown, id: 1)
    drain = Thread.new { @shutdown_dispatcher.sync_drain(1.0) }
    # shutdown event + drain barrier, queued while the worker is held.
    assert(wait_until(5.0) { @shutdown_dispatcher.queue_size >= 2 })
    stopper = Thread.new { @shutdown_dispatcher.stop(1.0) }
    # + stop barrier + seal: the drain is now queued strictly ahead of it.
    assert(wait_until(5.0) { @shutdown_dispatcher.queue_size >= 4 })
    release.push(true)

    assert stopper.value
    assert_equal true, drain.value, "a drain queued before the seal must succeed on a clean stop"
    assert_empty logger.warnings, "a clean stop must not report abandoned events"
  end

  def test_wedged_shutdown_fails_waiting_drains_and_reports_the_loss
    logger = RecordingLogger.new
    _entered, release = wedged_dispatcher(logger)
    20.times { assert @shutdown_dispatcher.post(:queued) }

    drains = Array.new(3) { Thread.new { @shutdown_dispatcher.sync_drain(5.0) } }
    # 20 events + the three drain barriers, all behind the wedged event.
    assert(wait_until(5.0) { @shutdown_dispatcher.queue_size >= 23 })

    refute @shutdown_dispatcher.stop(0.1), "abandoned accepted events must not report a clean stop"
    release.push(true)

    assert drains.map(&:value).all? { |result| result == false },
           "drains abandoned by shutdown must return false, not true"
    assert(logger.warnings.any? { |message| message.include?("abandoned 21 accepted event(s)") },
           "the wedged event and its 20 successors must be reported as lost")
  end

  def test_stop_with_a_dead_worker_reports_the_loss_without_waiting
    logger = RecordingLogger.new
    @shutdown_dispatcher = Rubik::Kernel::Dispatcher.new(logger: logger)
    @shutdown_dispatcher.worker_thread.kill
    @shutdown_dispatcher.worker_thread.join
    5.times { assert @shutdown_dispatcher.post(:orphaned) }

    started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    refute @shutdown_dispatcher.stop(5.0), "undelivered accepted events must not report a clean stop"
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started_at

    assert_operator elapsed, :<, 1.0, "a dead worker must not cost a full timeout wait"
    assert(logger.warnings.any? { |message| message.include?("abandoned 5 accepted event(s)") },
           "the lost event count must be reported")
  end
end
