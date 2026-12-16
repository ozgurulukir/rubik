# frozen_string_literal: true

require "monitor"
require_relative "provider_key"

module Rubik
  module LLM
    # Per-provider circuit breaker (issue #890), modeled on the LSP
    # breaker (3 consecutive transient failures, 300 s cooldown) — a new
    # class because llm/ must not require lsp/ or orchestrator/
    # (architectural boundary). Keyed by provider/model attempt key; a
    # success resets the consecutive-failure count. Thread-safe behind
    # its own Monitor.
    #
    # Half-open is single-probe (modeled on
    # Orchestrator::ToolCircuitBreaker): after the cooldown the first
    # caller transitions the circuit to :half_open and claims the sole
    # trial slot; concurrent callers still see open? == true. A trial
    # success closes the circuit (stat deleted), a trial failure
    # re-opens it immediately for a full cooldown instead of needing a
    # fresh threshold of failures. A permanent error from a trial is
    # recorded as a failure too (#1008): leaving the trial unrecorded
    # wedges the breaker for the full cooldown even though the probe
    # already produced a definitive (non-transient) result. Interrupt
    # and other non-StandardErrors still propagate without a record.
    # A trial abandoned without any recorded outcome wedges only until
    # another cooldown elapses from the trial start, when a new probe
    # is granted.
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

      # Gate check with a side effect in :open: the first caller past
      # the cooldown claims the single half-open trial and is allowed
      # through (false); everyone else sees true until that trial
      # records success (closed) or failure (re-opened).
      def open?(key)
        k = ProviderKey.normalize(key)
        @monitor.synchronize do
          stat = @stats[k]
          next false unless stat

          case stat[:state]
          when :half_open then half_open_open?(stat)
          when :open then cooldown_elapsed?(stat) ? claim_trial(stat) : true
          else false
          end
        end
      end

      # #1008: a definitive non-transient failure is still a trial
      # outcome. Without it, a permanent error during a half-open trial
      # leaves trial_in_flight set and the breaker wedged for the full
      # cooldown. Routes through the same reopen path as transient
      # failures, which is why threshold/cooldown behavior stays intact.
      def record_permanent_failure(key)
        k = ProviderKey.normalize(key)
        @monitor.synchronize do
          stat = @stats[k]
          reopen(stat) if stat && stat[:state] == :half_open
        end
      end

      def record_failure(key)
        k = ProviderKey.normalize(key)
        @monitor.synchronize do
          stat = (@stats[k] ||= new_stat)
          if stat[:state] == :half_open
            reopen(stat)
          else
            stat[:count] += 1
            stat[:last_failure_at] = monotonic_now
            if stat[:count] >= @threshold
              stat[:state] = :open
              stat[:open] = true
            end
          end
        end
      end

      def record_success(key)
        @monitor.synchronize { @stats.delete(ProviderKey.normalize(key)) }
      end

      def reset!(key)
        record_success(key)
      end

      # Live stats ({count:, open:, state:, trial_in_flight:}) for
      # status reporting/tests.
      def stats
        @monitor.synchronize { @stats.transform_values(&:dup) }
      end

      private

      def new_stat
        { count: 0, last_failure_at: nil, open: false, state: :closed, trial_in_flight: false, trial_started_at: nil }
      end

      def half_open_open?(stat)
        return true if stat[:trial_in_flight] && !trial_wedged?(stat)

        claim_trial(stat)
      end

      # Transition/claim the sole trial slot; returns false (allowed).
      def claim_trial(stat)
        stat[:state] = :half_open
        stat[:open] = false
        stat[:trial_in_flight] = true
        stat[:trial_started_at] = monotonic_now
        stat[:count] = 0
        false
      end

      def reopen(stat)
        stat[:state] = :open
        stat[:open] = true
        stat[:trial_in_flight] = false
        stat[:trial_started_at] = nil
        stat[:count] = @threshold
        stat[:last_failure_at] = monotonic_now
      end

      def cooldown_elapsed?(stat)
        stat[:last_failure_at] && (monotonic_now - stat[:last_failure_at] > @cooldown_seconds)
      end

      def trial_wedged?(stat)
        stat[:trial_started_at] && (monotonic_now - stat[:trial_started_at] > @cooldown_seconds)
      end

      def monotonic_now
        @clock ? @clock.call : Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end
    end
  end
end
