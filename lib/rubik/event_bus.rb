# frozen_string_literal: true

require "monitor"
require_relative "log"
require_relative "event_bus/listener_migration"
require_relative "kernel/dispatcher"

module Rubik
  # Event bus facade bridging to Rubik::Kernel::Dispatcher (Plan 103).
  # Provides deterministic FIFO event processing, Dmesg integration, and fault isolation
  # while maintaining 100% backward compatibility for subscribe, unsubscribe, emit, and drain!.
  class EventBus
    attr_reader :dispatcher

    def initialize(dispatcher: nil, logger: Rubik::Log.forwarder(:event_bus))
      @logger = logger
      @dispatcher = dispatcher || Rubik::Kernel::Dispatcher.new(logger: @logger)
      @lock = Monitor.new
    end

    # A hot swap copies every listener once; context inverses are owned by
    # the bus, so they keep targeting whichever dispatcher is current (#1010).
    def dispatcher=(new_dispatcher)
      old_dispatcher = @lock.synchronize do
        current = @dispatcher
        next if current.equal?(new_dispatcher)

        ListenerMigration.migrate(current, new_dispatcher) if current && new_dispatcher
        @dispatcher = new_dispatcher
        current
      end
      old_dispatcher&.stop
    end

    def subscribe(event_name, context: nil, &block)
      listener = @lock.synchronize do
        token = ListenerMigration.registration_token(@dispatcher, event_name, block)
        @dispatcher.subscribe(event_name, &token)
        token
      end
      # One inverse per registration, never one per swap.
      context.on_dispose { unsubscribe(event_name, listener) } if context.respond_to?(:on_dispose)
      listener
    end

    def unsubscribe(event_name, listener)
      @lock.synchronize { @dispatcher&.unsubscribe(event_name, listener) }
    end

    def post(event_name, payload = {}, subsystem: :kernel, level: :info, facility_id: nil, **)
      dispatcher = @lock.synchronize { @dispatcher }
      dispatcher.post(event_name, payload, subsystem: subsystem, level: level, facility_id: facility_id, **)
    end

    def emit(event_name, payload = {}, **)
      return false unless post(event_name, payload, **)

      drain!
    end

    def drain!(timeout = 2.0)
      dispatcher = @lock.synchronize { @dispatcher }
      dispatcher.sync_drain(timeout)
    end

    def stop(timeout = 2.0)
      dispatcher = @lock.synchronize { @dispatcher }
      dispatcher.stop(timeout)
    end
  end
end
