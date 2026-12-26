# frozen_string_literal: true

module Rubik
  module Concurrency
    class EventLoop
      # I/O interest registration, nonblocking read/write hooks, IO.select
      # dispatch, closed-IO pruning, and self-pipe wakeups for EventLoop.
      module IoInterest
        # io_wait hook: interests is a READABLE/WRITABLE mask. The resume value
        # is the ready-event mask (0 when the timeout elapsed — falsy, which is
        # what IO#wait_readable reports to callers like Net::HTTP).
        def wait_io(io, interests, timeout)
          fiber = ::Fiber.current
          gen = (@gen[fiber] += 1)
          slot = (@io_waiters[io] ||= { read: {}, write: {} })
          slot[:read][fiber] = gen if interests.anybits?(READABLE)
          slot[:write][fiber] = gen if interests.anybits?(WRITABLE)
          @timers.add(monotonic + timeout, fiber, 0, gen) unless timeout.nil?
          value = ::Fiber.yield
          raise value if value.is_a?(::Exception)

          value
        end

        # A zero minimum means one nonblocking attempt: return -errno to
        # the VM instead of parking here, so read_nonblock preserves the
        # caller's subsequent IO#wait_readable deadline (e.g. Net::HTTP).
        # Fiber.blocking prevents the primitive from re-entering this hook.
        def read_io(io, buffer, minimum = 0, offset = 0)
          transferred = 0
          capacity = buffer.size - offset
          return 0 if capacity.zero?

          loop do
            chunk = ::Fiber.blocking { io.read_nonblock(capacity - transferred, exception: false) }
            case chunk
            when :wait_readable, :wait_writable
              return transferred.positive? ? transferred : -Errno::EAGAIN::Errno if transferred >= minimum

              wait_io(io, chunk == :wait_readable ? READABLE : WRITABLE, nil)
            when nil then return transferred
            else
              buffer.set_string(chunk, offset + transferred)
              transferred += chunk.bytesize
              return transferred if transferred >= minimum || transferred == capacity
            end
          end
        rescue SystemCallError => e
          -e.errno
        end

        def write_io(io, buffer, minimum = 0, offset = 0)
          transferred = 0
          capacity = buffer.size - offset
          return 0 if capacity.zero?

          loop do
            data = buffer.get_string(offset + transferred, capacity - transferred)
            written = ::Fiber.blocking { io.write_nonblock(data, exception: false) }
            if written.is_a?(::Integer)
              transferred += written
              return transferred if transferred >= minimum || transferred == capacity
            else
              return transferred.positive? ? transferred : -Errno::EAGAIN::Errno if transferred >= minimum

              wait_io(io, written == :wait_readable ? READABLE : WRITABLE, nil)
            end
          end
        rescue SystemCallError => e
          -e.errno
        end

        private

        def select_or_wait
          read_set = @io_waiters.each_with_object([]) do |(io, slot), acc|
            acc << io unless slot[:read].empty?
          end
          write_set = @io_waiters.each_with_object([]) do |(io, slot), acc|
            acc << io unless slot[:write].empty?
          end
          read_set << @wake_read
          timeout = @timers.next_gap(monotonic)

          ready = safe_select(read_set, write_set, timeout)
          return if ready == :retry

          drain_wake_pipe
          if ready
            ready_read, ready_write = ready
            dispatch_ready(ready_read, ready_write)
          end
          fire_due_timers
        end

        # A closed io among the watched sets makes IO.select raise; prune the
        # offender and let the caller loop again (sentinel :retry). When
        # nothing is prunable the loop would spin hot forever — fail loud and
        # let the boundary's raise policy surface it instead.
        def safe_select(read_set, write_set, timeout)
          ::IO.select(read_set, write_set, nil, timeout)
        rescue IOError, Errno::EBADF, Errno::EINVAL => e
          pruned = prune_closed_ios((read_set + write_set).uniq)
          return :retry if pruned.positive?

          Rubik::Log.warn(:concurrency, "io_select failed with nothing prunable (#{e.class}: #{e.message}; " \
                                        "watching #{read_set.size + write_set.size} ios)")
          raise Error, "event loop io_select failed: #{e.class}: #{e.message}"
        end

        def dispatch_ready(ready_read, ready_write)
          ready_read.each { |io| wake_io(io, READABLE) }
          ready_write.each { |io| wake_io(io, WRITABLE) }
        end

        def wake_io(io, events)
          slot = @io_waiters[io]
          return unless slot

          waiters = {}
          waiters.merge!(slot[:read]) if events.anybits?(READABLE)
          waiters.merge!(slot[:write]) if events.anybits?(WRITABLE)
          waiters.each do |fiber, gen|
            if @gen[fiber] != gen
              # Stale interest (the fiber timed out or moved on): remove it so
              # a never-ready io cannot keep the loop from draining.
              slot[:read].delete(fiber)
              slot[:write].delete(fiber)
              next
            end

            # Drop both interest directions for this fiber; if it waits again
            # it re-registers with a fresh generation.
            slot[:read].delete(fiber)
            slot[:write].delete(fiber)
            push(fiber, value: events, generation: gen)
          end
          @io_waiters.delete(io) if slot[:read].empty? && slot[:write].empty?
        end

        def drop_io_interest(fiber)
          @io_waiters.each do |io, slot|
            next unless slot[:read].key?(fiber) || slot[:write].key?(fiber)

            slot[:read].delete(fiber)
            slot[:write].delete(fiber)
            @io_waiters.delete(io) if slot[:read].empty? && slot[:write].empty?
          end
        end

        # Removes closed ios from the interest registry, waking their waiting
        # fibers with a 0 mask (their next nonblocking attempt sees the truth).
        # Returns the number of ios pruned.
        def prune_closed_ios(ios)
          pruned = 0
          ios.each do |io|
            next unless io.closed?

            slot = @io_waiters.delete(io)
            next unless slot

            slot[:read].merge(slot[:write]).each do |fiber, gen|
              push(fiber, value: 0, generation: gen)
            end
            pruned += 1
          end
          pruned
        end

        def drain_wake_pipe
          nil while @wake_read.read_nonblock(4096, exception: false).is_a?(String)
        rescue IOError, Errno::EBADF
          nil
        end

        def kick
          @wake_write.write_nonblock(".", exception: false)
        rescue StandardError
          nil # pipe full (a wake byte is already pending) or closing
        end
      end
    end
  end
end
