# frozen_string_literal: true

require_relative "../test_helper"

# Concurrency::Worker skeleton mechanics: the timeout branch must never
# report a negative unprocessed count, and must not subtract a STOP marker
# the worker already consumed at the join deadline.
class TestConcurrencyWorker < Minitest::Test
  # Minimal host: the skeleton owns @stopped/@busy, the host owns the
  # monitor, queue, worker handle and log sink — the documented contract.
  class TimeoutHost
    include Rubik::Concurrency::Worker

    attr_reader :warnings

    def initialize
      @monitor = Monitor.new
      @queue = Thread::Queue.new
      @worker = nil
      @stopped = false
      @busy = 0
      @warnings = []
    end

    def start_worker
      @worker = Thread.new { run_worker }
    end

    def worker_max_queue = 100

    def worker_warn(message) = @warnings << message

    def handle_event(_kind, _payload) = nil
  end

  def test_timeout_accounting_never_reports_a_negative_queue
    host = TimeoutHost.new
    host.start_worker
    host.enqueue_event(:noop, {})
    assert host.wait_idle

    Rubik::Concurrency::Join.stub(:thread, :timeout) { host.shutdown }

    warning = host.warnings.find { |w| w.include?("event(s) unprocessed") }
    assert warning, "the timeout branch must report the unprocessed count"
    refute_match(/-\d/, warning, "a consumed STOP must not make the count negative")
    assert_includes warning, "0 event(s) unprocessed"
  ensure
    host&.shutdown unless host&.stopped?
  end

  def test_timeout_accounting_does_not_subtract_an_already_consumed_stop
    host = TimeoutHost.new
    host.instance_variable_set(:@worker, Thread.new { sleep })
    host.enqueue_event(:one, {})
    host.enqueue_event(:two, {})

    captured = nil
    consumed_stop = lambda do |_handle, **|
      host.instance_variable_set(:@stop_consumed, true)
      captured = host.instance_variable_get(:@queue).size
      :timeout
    end
    Rubik::Concurrency::Join.stub(:thread, consumed_stop) { host.shutdown }

    warning = host.warnings.find { |w| w.include?("event(s) unprocessed") }
    assert_includes warning, "#{captured} event(s) unprocessed",
                    "a consumed STOP must not be subtracted from the unprocessed count"
  ensure
    host&.shutdown unless host&.stopped?
  end
end
