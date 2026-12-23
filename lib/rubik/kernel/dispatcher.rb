# frozen_string_literal: true

require "monitor"
require_relative "../config/secret_policy"
require_relative "drain_registry"
require_relative "event_listener_registry"
require_relative "event_logging"
require_relative "event_payload"
require_relative "event_worker"

module Rubik
  module Kernel
    # Deterministic sequential FIFO event dispatcher with worker queue (Plan 103).
    # Backed by Thread::Queue and a dedicated kworker daemon.
    # Dispatches events sequentially, logs to Dmesg ring buffer, and guarantees
    # subscriber error isolation.
    class Dispatcher
      STOP_MARKER = :__dispatcher_stop__
      DEFAULT_WARN_QUEUE_DEPTH = 1000
      CLOSED = Object.new.freeze

      Event = Struct.new(:name, :payload, :subsystem, :level, :facility_id, keyword_init: true)
      Barrier = Struct.new(:queue)

      attr_reader :dmesg, :worker_thread

      def initialize(dmesg: nil, logger: nil)
        @dmesg = dmesg
        @logger = logger
        @queue = Thread::Queue.new
        @listeners = Rubik::Kernel::EventListenerRegistry.new
        @lock = Monitor.new
        @stopped = false
        @undelivered = 0
        @drains = Rubik::Kernel::DrainRegistry.new
        worker = Rubik::Kernel::EventWorker.new(
          queue: @queue, listeners: @listeners, drains: @drains, logger: @logger,
          dmesg: @dmesg, delivered: method(:event_delivered)
        )
        @worker_thread = Thread.new { worker.run }
        @worker_thread.name = "rubik-kworker" if @worker_thread.respond_to?(:name=)
      end

      def post(event_name, payload = {}, subsystem: :kernel, level: :info, facility_id: nil, **kwargs)
        eff_payload = Rubik::Kernel::EventPayload.normalize(payload, kwargs)

        # Sealing under the stopped flag's lock: a refused post returns
        # false instead of landing behind an already-sealed queue.
        @lock.synchronize do
          return false if @stopped

          @queue.push(
            Event.new(
              name: event_name.to_sym, payload: eff_payload,
              subsystem: subsystem.to_sym, level: level, facility_id: facility_id
            )
          )
          @undelivered += 1
        end

        q_size = @queue.size
        if q_size >= DEFAULT_WARN_QUEUE_DEPTH && (q_size % 500).zero?
          msg = "Dispatcher event queue high watermark reached: #{q_size} pending events"
          @logger&.warn(msg)
          begin
            @dmesg&.log(:kernel, :warn, msg, facility_id: "dispatcher", queue_size: q_size)
          rescue StandardError
            nil
          end
        end

        true
      end

      def subscribe(event_name, context: nil, &block)
        return unless block_given?

        @listeners.subscribe(event_name.to_sym, block)
        context.on_dispose { unsubscribe(event_name, block) } if context.respond_to?(:on_dispose)
        block
      end

      def unsubscribe(event_name_or_listener, listener = nil)
        if listener.nil?
          @listeners.unsubscribe(nil, event_name_or_listener)
        else
          @listeners.unsubscribe(event_name_or_listener.to_sym, listener)
        end
        nil
      end

      def sync_drain(timeout = 2.0)
        return true if Thread.current == @worker_thread
        return false unless worker_alive?

        barrier = Barrier.new(Thread::Queue.new)
        return false unless @drains.register(barrier)

        begin
          @queue.push(barrier)
        rescue ClosedQueueError
          @drains.unregister(barrier)
          return false
        end
        result = barrier.queue.pop(timeout: timeout)
        @drains.unregister(barrier)
        result
      end

      # Returns false when accepted events could not be delivered (#1010).
      def stop(timeout = 2.0)
        barrier = nil
        @lock.synchronize do
          return true if @stopped

          @stopped = true
          # The barrier is queued before the seal: FIFO order makes a clean
          # stop flush every accepted event. A dead worker gets no barrier,
          # so it cannot cost a full timeout wait.
          if worker_alive? && Thread.current != @worker_thread
            barrier = Barrier.new(Thread::Queue.new)
            @drains.register(barrier)
            @queue.push(barrier)
          end
          @queue.push(CLOSED)
        end

        flushed = barrier ? flush_before_seal(barrier, timeout) : worker_alive?
        abandoned = !flushed && @lock.synchronize { @undelivered.positive? }
        abandon_undelivered(timeout) if abandoned

        if @worker_thread && Thread.current != @worker_thread
          begin
            @queue.push(STOP_MARKER)
            @worker_thread.join(timeout)
            @worker_thread.kill if @worker_thread.alive?
          ensure
            @worker_thread = nil
            @queue.close
          end
        end
        !abandoned
      end
      alias dispose stop

      def stopped? = @lock.synchronize { @stopped }
      def alive? = !stopped? && worker_alive?
      def worker_alive? = !@worker_thread.nil? && @worker_thread.alive?
      def subscribers(event_name) = @listeners.subscribers(event_name)
      def all_subscribers = @listeners.all
      def queue_size = @queue.size

      private

      def event_delivered
        @lock.synchronize { @undelivered -= 1 }
      end

      def flush_before_seal(barrier, timeout)
        result = barrier.queue.pop(timeout: timeout)
        @drains.unregister(barrier)
        result
      end

      # Accepted events that can no longer be delivered: fail every waiter
      # and say how many were lost.
      def abandon_undelivered(timeout)
        count = @lock.synchronize { @undelivered }
        @drains.fail_all
        @logger&.warn("Dispatcher shutdown abandoned #{count} accepted event(s) after #{timeout}s")
      end
    end
  end
end
