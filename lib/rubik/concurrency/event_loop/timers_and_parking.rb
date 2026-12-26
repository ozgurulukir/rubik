# frozen_string_literal: true

module Rubik
  module Concurrency
    class EventLoop
      # Timer scheduling, sticky deadline timeouts, fiber parking, interrupts,
      # and foreign waiter tracking for EventLoop.
      module TimersAndParking
        def interrupt(fiber, exception = Interrupted)
          exc =
            if exception.is_a?(::Exception)
              exception
            elsif exception.is_a?(::Class)
              exception.new("fiber interrupted")
            else
              Interrupted.new("fiber interrupted")
            end
          push(fiber, value: exc)
        end

        def track_waiter(thread)
          @mutex.synchronize { @waiter_threads << thread unless @closed }
        end

        def nap(duration)
          park_fiber { |fiber, gen| @timers.add(monotonic + duration, fiber, true, gen) }
          true
        end

        # block-hook: park the current fiber on a blocker (Mutex, CV, Thread).
        # Returns truthy when unparked, false when the timeout elapsed. A
        # timeout of 0 still registers a timer (fires immediately) — truthiness
        # guards would park join(0)/wait(0) polls forever.
        def park(_blocker, timeout = nil)
          value = park_fiber do |fiber, gen|
            @mutex.synchronize { @parked[fiber] = gen }
            @timers.add(monotonic + timeout, fiber, :timeout, gen) unless timeout.nil?
          end
          value == :timeout ? false : value
        end

        # Fiber-native Timeout.timeout body (see concurrency/fiber_timeout.rb):
        # runs the block inline and delivers the deadline exception through
        # the interrupt path at the fiber's current park. The :sticky
        # generation means re-parks during the timed operation never stale
        # the deadline (a Net open spans many io waits); the ensure cancels
        # the timer and retracts an already-fired, still-queued delivery, so
        # a deadline that loses the race against block completion can never
        # leak into a later operation.
        def fiber_timeout(sec, exception_class, message)
          fiber = ::Fiber.current
          error = (exception_class || ::Timeout::Error).new(message || "execution expired")
          timer = @timers.add(monotonic + sec, fiber, error, STICKY)
          begin
            yield
          ensure
            @timers.cancel(timer)
            discard_queued(fiber, error)
          end
        end

        private

        # Shared park sequence: bump the generation (invalidating older stale
        # wakeups), register the caller's timers, yield, and either re-raise a
        # delivered exception or return the resume value.
        def park_fiber
          fiber = ::Fiber.current
          gen = (@gen[fiber] += 1)
          yield fiber, gen
          value = ::Fiber.yield
          raise value if value.is_a?(::Exception)

          value
        end

        def fire_due_timers
          @timers.fire_due!(monotonic) do |fiber, value, gen|
            next if gen != STICKY && @gen[fiber] != gen # stale: fiber moved on after registering

            drop_io_interest(fiber)
            push(fiber, value: value, generation: gen == STICKY ? nil : gen)
          end
        end

        # Retract a queued resume: a deadline that fired while its fiber was
        # running (mid-operation) sits in @runnable until the next pop —
        # without retraction, the block's completion would leave the
        # exception aimed at the fiber's NEXT park (the watchdog-leak shape,
        # in miniature). Same-thread ordering makes this airtight: the entry
        # can only be consumed by a resume that delivers it into the timed
        # block, and then the ensure's cancel finds nothing to retract.
        def discard_queued(fiber, value)
          @mutex.synchronize do
            @runnable.reject! { |(queued_fiber, queued_value)| queued_fiber.equal?(fiber) && queued_value.equal?(value) }
          end
          nil
        end

        def monotonic
          ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
        end
      end
    end
  end
end
