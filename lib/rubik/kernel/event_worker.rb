# frozen_string_literal: true

module Rubik
  module Kernel
    # Worker loop for Dispatcher, extracted under the #1010 module cap.
    # Keeps accepted events FIFO and isolates subscriber failures.
    class EventWorker
      def initialize(queue:, listeners:, drains:, logger:, dmesg:, delivered:)
        @queue = queue
        @listeners = listeners
        @drains = drains
        @logger = logger
        @dmesg = dmesg
        @delivered = delivered
      end

      def run
        loop do
          item = @queue.pop
          break if item.equal?(Rubik::Kernel::Dispatcher::CLOSED) || item == Rubik::Kernel::Dispatcher::STOP_MARKER

          if item.is_a?(Rubik::Kernel::Dispatcher::Barrier)
            item.queue.push(true)
            next
          end

          begin
            dispatch_event(item)
          ensure
            @delivered.call
          end
        rescue SystemExit, NoMemoryError
          raise
        rescue ::Exception => e # rubocop:disable Lint/RescueException -- keep kworker alive on listener/dispatch faults
          @logger&.error("Dispatcher worker error: #{e.class}: #{e.message}")
        end
      ensure
        @drains.fail_all
      end

      private

      def dispatch_event(event)
        Rubik::Kernel::EventLogging.log_event(@dmesg, event, @logger)
        @listeners.subscribers(event.name).each { |listener| invoke_listener(listener, event) }
      end

      def invoke_listener(listener, event)
        listener.arity.zero? ? listener.call : listener.call(event.payload)
      rescue SystemExit, NoMemoryError
        raise
      rescue ::Exception => e # rubocop:disable Lint/RescueException -- isolate subscriber faults including non-StandardError
        safe_msg = Rubik::Security::Redactor.redact(e.message.to_s)
        begin
          @dmesg&.log(:kernel, :err, "Subscriber error on #{event.name}: #{e.class}: #{safe_msg}")
        rescue StandardError
          nil
        end
        @logger&.error("EventBus subscriber error on event '#{event.name}': #{e.class}: #{safe_msg}")
      end
    end
  end
end
