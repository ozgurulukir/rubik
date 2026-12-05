# frozen_string_literal: true

module Rubik
  module LLM
    # The single retry/backoff policy vocabulary for every Rubik network call
    # (issue #810 item 1). The jittered-exponential arithmetic used to be
    # hand-rolled in three places with drifting exponents: the transport
    # retry gate (`HTTPClient.attempt_backoff_retry`), the 429 Retry-After
    # path (`HTTPClient.retry_delay_after`), and the subagent resilience loop
    # (`Orchestrator::Subagent::Resilience.retry_transient`). This module
    # owns the shared PRIMITIVES only — each call site keeps its own control
    # flow (a `next`ing loop, a returning retry counter, a block-call seam),
    # its own config resolution, and its own on_retry arity.
    #
    # Behavior-preservation notes (deliberate, do NOT "normalize"):
    # - Exponent indexing differs per site. The transport gate raises
    #   `2**retries` (zero-based counter); the 429 path and the resilience
    #   loop raise `2**(n - 1)` (one-based counters). `attempt:` is therefore
    #   the ZERO-BASED exponent index; one-based callers subtract 1.
    # - The jitter distribution is the SAME everywhere (±20%:
    #   `0.8 + 0.4 * rand`); one helper generates it.
    # - Sleeping stays at the call sites: suites stub `HTTPClient.sleep`,
    #   and the resilience loop must sleep under its own gate semantics.
    module Backoff
      # ±20% multiplicative jitter de-synchronizes concurrent clients
      # hammering the same endpoint — the one distribution all three former
      # sites shared.
      DEFAULT_JITTER = 0.2

      module_function

      # Multiplicative jitter factor in [1 - jitter, 1 + jitter]. With the
      # default 0.2 this is bit-identical to the historical
      # `0.8 + (0.4 * rand)` expression for every rand draw.
      def jitter_factor(jitter: DEFAULT_JITTER)
        (1.0 - jitter) + ((2.0 * jitter) * rand)
      end

      # Jittered exponential delay: `base * (2**attempt) * jitter_factor`,
      # with `attempt` the zero-based exponent index.
      #
      # `retry_after:` (a parsed Retry-After hint in seconds) takes
      # precedence over the computed delay and is honored EXACTLY — no
      # jitter, no exponent arithmetic (the server knows its own window).
      # A parseable hint of 0 keeps the delay at 0, exactly like the
      # historical truthiness check it replaces; only nil falls back.
      #
      # `max_delay:` clamps the result into [0, max_delay] (nil = uncapped,
      # for sites that carry no cap of their own).
      def delay(base:, attempt:, jitter: DEFAULT_JITTER, max_delay: nil, retry_after: nil)
        raw = if retry_after.nil?
                base * (2**attempt) * jitter_factor(jitter: jitter)
              else
                retry_after
              end
        max_delay ? raw.clamp(0, max_delay) : raw
      end

      # Attempt-gate primitive: true when the retry counter is spent
      # (`retries < max_retries` was the continue condition at both client
      # sites; this is its exact negation).
      def attempts_exhausted?(retries:, max_retries:)
        retries >= max_retries
      end

      # Monotonic elapsed seconds since `start_time` (a
      # `Process.clock_gettime(Process::CLOCK_MONOTONIC)` reading). `now:`
      # exists for deterministic budget tests.
      def elapsed_since(start_time, now: nil)
        (now || Process.clock_gettime(Process::CLOCK_MONOTONIC)) - start_time
      end

      # Wall-clock budget gate: the delay must still fit the budget to be
      # worth sleeping. Takes the ALREADY-COMPUTED delay because both former
      # client sites check the budget only after the attempts gate and the
      # delay computation (evaluation order preserved: attempts → elapsed →
      # delay → budget). Boundary: exactly-equal fits (not over budget).
      def over_budget?(elapsed:, delay:, max_wall_clock:)
        elapsed + delay > max_wall_clock
      end
    end
  end
end
