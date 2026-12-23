# frozen_string_literal: true

require "monitor"

require_relative "../errors"

# Opt-in failure isolation for tool execution (G19): after `threshold`
# consecutive failures of the same tool, short-circuit further calls for a
# cooldown instead of burning agent steps on a wedged backend. Disabled by
# default — synchronous execution is the agent loop's design; this only
# stops repeated futile calls once the operator turns it on.
module Rubik
  module Orchestrator
    class ToolCircuitBreaker
      # Raised by the StepExecutor when a call is refused; the executor's
      # normal rescue converts it into a failed tool result so the loop
      # plumbing (events, history) is reused untouched.
      class CircuitOpenError < Rubik::Error; end

      STATES = [:closed, :open, :half_open].freeze
      DEFAULT_THRESHOLD = 5
      DEFAULT_COOLDOWN_SECONDS = 60.0

      def initialize(threshold: DEFAULT_THRESHOLD, cooldown_seconds: DEFAULT_COOLDOWN_SECONDS)
        @threshold = coerce_threshold(threshold)
        @cooldown_seconds = coerce_cooldown(cooldown_seconds)
        @monitor = Monitor.new
        @tools = {} # name -> { failures:, opened_at:, probing: }
      end

      def state(tool_name)
        @monitor.synchronize { circuit(tool_name)[:state] }
      end

      def allow?(tool_name)
        @monitor.synchronize do
          circuit = circuit(tool_name)
          case circuit[:state]
          when :open
            return false unless cooldown_elapsed?(circuit)

            # Cooldown elapsed: enter half-open state and grant single probe
            circuit[:state] = :half_open
            circuit[:probing] = true
            circuit[:opened_at] = now
            true
          when :half_open
            if circuit[:probing]
              # Probe is currently in flight. If probe wedged past cooldown,
              # allow a new probe to prevent permanent deadlock.
              if cooldown_elapsed?(circuit)
                circuit[:opened_at] = now
                true
              else
                false
              end
            else
              circuit[:probing] = true
              circuit[:opened_at] = now
              true
            end
          else
            true
          end
        end
      end

      def record_success(tool_name)
        @monitor.synchronize do
          @tools.delete(tool_name.to_s)
        end
      end

      def record_failure(tool_name)
        @monitor.synchronize do
          circuit = circuit(tool_name)
          if circuit[:state] == :half_open
            # probe failed: reopen for another full cooldown
            circuit[:opened_at] = now
            circuit[:probing] = false
            circuit[:state] = :open
          else
            circuit[:failures] += 1
            circuit[:state] = :open if circuit[:failures] >= @threshold
            circuit[:opened_at] = now if circuit[:state] == :open && circuit[:opened_at].nil?
          end
        end
      end

      private

      def circuit(tool_name)
        @tools[tool_name.to_s] ||= { failures: 0, opened_at: nil, probing: false, state: :closed }
      end

      def cooldown_elapsed?(circuit)
        circuit[:opened_at] && (now - circuit[:opened_at]) >= @cooldown_seconds
      end

      def coerce_threshold(raw)
        return DEFAULT_THRESHOLD if raw.nil? || raw == true || raw == false

        val = Integer(raw)
        val >= 1 ? val : DEFAULT_THRESHOLD
      rescue ArgumentError, TypeError
        DEFAULT_THRESHOLD
      end

      def coerce_cooldown(raw)
        return DEFAULT_COOLDOWN_SECONDS if raw.nil? || raw == true || raw == false

        val = Float(raw)
        val.finite? && val >= 0.0 ? val : DEFAULT_COOLDOWN_SECONDS
      rescue ArgumentError, TypeError
        DEFAULT_COOLDOWN_SECONDS
      end

      def now
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end
    end
  end
end
