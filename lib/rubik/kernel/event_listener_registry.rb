# frozen_string_literal: true

require "monitor"

module Rubik
  module Kernel
    # Thread-safe listener storage extracted from Dispatcher (#1010).
    class EventListenerRegistry
      def initialize
        @listeners = Hash.new { |hash, key| hash[key] = [] }
        @monitor = Monitor.new
      end

      def subscribe(name, block)
        @monitor.synchronize { @listeners[name] << block }
      end

      def unsubscribe(name, listener)
        @monitor.synchronize do
          if name.nil?
            @listeners.each_value { |list| list.delete(listener) } if listener
          elsif listener
            @listeners[name].delete(listener)
          end
        end
      end

      def subscribers(name) = @monitor.synchronize { @listeners[name.to_sym].dup }
      def all = @monitor.synchronize { @listeners.transform_values(&:dup) }
    end
  end
end
