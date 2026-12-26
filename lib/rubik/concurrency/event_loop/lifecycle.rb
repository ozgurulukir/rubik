# frozen_string_literal: true

module Rubik
  module Concurrency
    class EventLoop
      # Fiber spawning, reactor run/drain loop, batch dispatch, and idempotent
      # shutdown teardown for EventLoop.
      module Lifecycle
        # Scheduler.fiber hook (Ruby 4.0): we create the fiber. Errors from the
        # block never escape into the reactor — they are captured per spawn
        # ordinal and raised by the boundary after the drain (K7), including
        # Interrupt-level deaths so teardown can finish cleanly first.
        def spawn_fiber(&block)
          @next_ordinal += 1
          ordinal = @next_ordinal
          fiber = nil
          fiber = ::Fiber.new(blocking: false) do
            block.call
          rescue ::Exception => e # rubocop:disable Lint/RescueException -- boundary re-raises after drain
            @spawn_errors << [ordinal, e]
          ensure
            @live.delete(fiber)
          end
          @live[fiber] = true
          push(fiber, value: nil)
          fiber
        end

        # Runs the boundary body as a fiber and drains everything it spawned.
        # Returns [body_result, body_error]; spawned-fiber errors live in
        # #spawn_errors for the boundary to raise after the fact.
        def run(&body)
          @loop_thread = ::Thread.current
          result = nil
          body_error = nil
          runner = nil
          runner = ::Fiber.new(blocking: false) do
            result = body.call
          rescue ::Exception => e # rubocop:disable Lint/RescueException -- re-raised by Boundary after drain
            body_error = e
          end
          @live[runner] = true
          push(runner, value: nil)
          run_until_drained
          [result, body_error]
        ensure
          @live.delete(runner) if runner
        end

        def run_until_drained
          @loop_thread = ::Thread.current
          until idle?
            run_batch
            break if idle?

            select_or_wait
          end
        end

        def idle?
          @mutex.synchronize { @runnable.empty? && @parked.empty? } &&
            @timers.empty? && @io_waiters.empty?
        end

        # Idempotent teardown. Never raises (mirrors Platform::IoDrain):
        # stops the DNS pool, joins process-wait threads with a bounded
        # timeout, kills stragglers, closes the self-pipe, and reports any
        # pending work left behind by an abandoned drain instead of hiding it.
        def shutdown
          waiters = nil
          @mutex.synchronize do
            return if @closed

            @closed = true
            waiters = @waiter_threads.dup
            @waiter_threads.clear
          end
          @dns_pool&.shutdown
          waiters.each do |thread|
            thread.join(0.1)
            thread.kill if thread.alive?
          rescue StandardError
            nil
          end
          leak = nil
          @mutex.synchronize do
            leak = { runnable: @runnable.size, parked: @parked.size, timers: @timers.size,
                     io_waiters: @io_waiters.size, live: @live.size }
          end
          Rubik::Log.warn(:concurrency, "event loop closed with pending work: #{leak.inspect}") if leak.values.sum.positive?
          [@wake_read, @wake_write].each do |io|
            io.close unless io.closed?
          rescue StandardError
            nil
          end
        end

        private

        def run_batch
          while (item = @mutex.synchronize { @runnable.shift })
            fiber, value, generation = item
            next if generation && @gen[fiber] != generation

            # A resumed fiber is definitionally no longer parked; dropping the
            # registration here keeps interrupt-style wakes from leaking parks.
            # Bumping the park generation invalidates every OTHER outstanding
            # registration the fiber still holds (io_wait timeout timer, io
            # interests) so dead entries cannot gate draining.
            @mutex.synchronize { @parked.delete(fiber) }
            @gen[fiber] += 1
            drop_io_interest(fiber)
            begin
              fiber.resume(value)
            rescue ::FiberError
              nil # stale wakeup for a finished fiber
            rescue StandardError => e
              # A failure of the resume machinery itself (not the fiber's block
              # — those are captured in spawn_fiber): record it so the
              # boundary's raise policy surfaces it instead of only a log line.
              Rubik::Log.warn(:concurrency, "fiber resume failed: #{e.class}: #{e.message} @ #{(e.backtrace || []).first}")
              @spawn_errors << [@next_ordinal += 1, e]
            end
          end
        end
      end
    end
  end
end
