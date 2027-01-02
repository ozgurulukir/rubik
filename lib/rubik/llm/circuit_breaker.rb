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
    # fresh threshold of failures. A non-transient error is a definitive trial
    # outcome and reopens immediately; an unrecorded trial wedges until timeout (#1008).
    #
    # A caller that claims a trial receives its unique claim token via the
    # optional block and can hand it back to #release_trial on an exit that
    # records no outcome (interrupt, consumer fault) without releasing a
    # different attempt's trial (#1382).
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
        @trial_sequence = 0
      end

      # Gate check with a side effect in :open: the first caller past
      # the cooldown claims the single half-open trial and is allowed
      # through (false); everyone else sees true until that trial
      # records success (closed) or failure (re-opened). When this call
      # claims a trial, the optional block receives its claim token.
      # The block runs outside the monitor (the claim/mutation inside
      # the monitor must stay cheap); if it raises, the claim is released
      # before the error propagates so the trial cannot wedge.
      def open?(key)
        k = ProviderKey.normalize(key)
        claim_token = nil
        allowed = @monitor.synchronize do
          stat = @stats[k]
          next false unless stat

          case stat[:state]
          when :half_open
            if stat[:trial_in_flight] && !trial_wedged?(stat)
              true
            else
              claim_token = claim_trial(stat)
              false
            end
          when :open
            if cooldown_elapsed?(stat)
              claim_token = claim_trial(stat)
              false
            else
              true
            end
          else
            false
          end
        end

        if claim_token && block_given?
          begin
            yield claim_token
          rescue Exception # rubocop:disable Lint/RescueException -- paired inverse: release claim on Interrupt too, then re-raise
            release_trial(key, claim_token)
            raise
          end
        end
        allowed
      end

      # Release an unrecorded half-open trial without reopening the circuit
      # or changing the failure count, so the next open? claims a fresh trial.
      # Only the matching claim token is released; a nil token is a no-op so
      # a token-less caller cannot clear another attempt's trial. No-op in
      # other states.
      def release_trial(key, token = nil)
        k = ProviderKey.normalize(key)
        @monitor.synchronize do
          stat = @stats[k]
          next unless stat && stat[:state] == :half_open && !token.nil? && stat[:trial_token] == token

          stat[:trial_in_flight] = false
          stat[:trial_started_at] = nil
          stat[:trial_token] = nil
        end
      end

      # Non-transient failures are definitive trial outcomes and use the same
      # reopen path as transient failures (#1008).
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

      # Live stats ({count:, open:, state:, trial_in_flight:, trial_token:}) for
      # status reporting/tests.
      def stats
        @monitor.synchronize { @stats.transform_values(&:dup) }
      end

      private

      def new_stat
        { count: 0, last_failure_at: nil, open: false, state: :closed, trial_in_flight: false, trial_started_at: nil,
          trial_token: nil }
      end

      # Transition/claim the sole trial slot; returns the claim token.
      def claim_trial(stat)
        stat[:state] = :half_open
        stat[:open] = false
        stat[:trial_in_flight] = true
        stat[:trial_started_at] = monotonic_now
        stat[:trial_token] = @trial_sequence += 1
        stat[:count] = 0
        stat[:trial_token]
      end

      def reopen(stat)
        stat[:state] = :open
        stat[:open] = true
        stat[:trial_in_flight] = false
        stat[:trial_started_at] = nil
        stat[:trial_token] = nil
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
