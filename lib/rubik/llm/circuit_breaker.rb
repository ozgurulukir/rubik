# frozen_string_literal: true

require "monitor"

module Rubik
  module LLM
    # Per-provider circuit breaker (issue #890), modeled on the LSP
    # breaker (3 consecutive transient failures, 300 s cooldown) — a new
    # class because llm/ must not require lsp/ or orchestrator/
    # (architectural boundary). Keyed by provider key; a success resets
    # the consecutive-failure count. Thread-safe behind its own Monitor.
    class CircuitBreaker
      DEFAULT_THRESHOLD = 3
      DEFAULT_COOLDOWN_SECONDS = 300

      attr_reader :threshold, :cooldown_seconds

      def initialize(threshold: DEFAULT_THRESHOLD, cooldown_seconds: DEFAULT_COOLDOWN_SECONDS, clock: nil)
        @threshold = threshold.to_i.positive? ? threshold.to_i : DEFAULT_THRESHOLD
        @cooldown_seconds = cooldown_seconds.to_i >= 0 ? cooldown_seconds.to_i : DEFAULT_COOLDOWN_SECONDS
        @clock = clock
        @monitor = Monitor.new
        @stats = {}
      end

      def open?(key)
        k = key.to_s.downcase
        @monitor.synchronize do
          stat = @stats[k]
          next false unless stat && stat[:open]

          if stat[:last_failure_at] && (monotonic_now - stat[:last_failure_at] > @cooldown_seconds)
            stat[:open] = false
            stat[:count] = 0
            false
          else
            true
          end
        end
      end

      def record_failure(key)
        k = key.to_s.downcase
        @monitor.synchronize do
          stat = (@stats[k] ||= { count: 0, last_failure_at: nil, open: false })
          stat[:count] += 1
          stat[:last_failure_at] = monotonic_now
          stat[:open] = true if stat[:count] >= @threshold
        end
      end

      def record_success(key)
        @monitor.synchronize { @stats.delete(key.to_s.downcase) }
      end

      def reset!(key)
        record_success(key)
      end

      # Live stats ({count:, open:}) for status reporting/tests.
      def stats
        @monitor.synchronize { @stats.transform_values(&:dup) }
      end

      private

      def monotonic_now
        @clock ? @clock.call : Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end
    end
  end
end
