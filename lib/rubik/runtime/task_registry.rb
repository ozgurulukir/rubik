# frozen_string_literal: true

require "monitor"

module Rubik
  module Runtime
    # Holds live TaskManagers strongly until they are disposed, so the exit
    # sweep still reaches the children of a manager nobody references (#1010).
    class TaskRegistry
      @instances = []
      @monitor = Monitor.new
      @at_exit_installed = false

      extend Enumerable

      class << self
        def register(manager)
          @monitor.synchronize do
            @instances << manager unless @instances.include?(manager)
            unless @at_exit_installed
              @at_exit_installed = true
              install_exit_hook
            end
          end
        end

        def unregister(manager)
          @monitor.synchronize { @instances.delete(manager) }
        end

        def each(&block)
          snapshot = @monitor.synchronize { @instances.dup }
          return snapshot.each unless block

          snapshot.each(&block)
        end

        # Exercises the same sweep the at_exit hook runs; keeping it a
        # method lets lifecycle tests verify child cleanup deterministically.
        def sweep
          each do |manager|
            manager.kill_all
          rescue StandardError => e
            Rubik::Log.warn(:runtime, "[TaskManager] at_exit kill_all failed: #{e.class}: #{e.message}")
          end
        end

        private

        def install_exit_hook
          at_exit { sweep }
        end
      end
    end
  end
end
