# frozen_string_literal: true

require "monitor"

module Rubik
  module Runtime
    # Process-wide strong registry of live TaskManagers (issue #1010).
    # A WeakMap let a manager be collected before the at_exit sweep, leaving
    # its child processes orphaned. Managers are held strongly until they
    # are explicitly disposed, at which point they deregister and release
    # the reference; the at_exit hook therefore reaches every manager that
    # still owns children.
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
