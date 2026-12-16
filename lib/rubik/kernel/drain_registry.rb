# frozen_string_literal: true

require "monitor"

module Rubik
  module Kernel
    # Tracks in-flight sync_drain barriers so shutdown can explicitly fail
    # every waiter when the worker cannot finish the accepted queue (#1010).
    class DrainRegistry
      def initialize
        @monitor = Monitor.new
        @barriers = []
      end

      def register(barrier)
        @monitor.synchronize do
          return false if @closed

          @barriers << barrier
          true
        end
      end

      def unregister(barrier)
        @monitor.synchronize { @barriers.delete(barrier) }
      end

      def fail_all
        @monitor.synchronize do
          @closed = true
          @barriers.each { |barrier| barrier.queue.push(false) }
          @barriers.clear
        end
      end
    end
  end
end
