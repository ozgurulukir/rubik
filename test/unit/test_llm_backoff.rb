# frozen_string_literal: true

require_relative "../test_helper"
require_relative "../../lib/rubik/llm/backoff"
require_relative "../../lib/rubik/llm/client"

# The single retry/backoff policy vocabulary (issue #810 item 1): jitter
# bounds, exponent indexing per variant, Retry-After precedence, caps,
# budget exhaustion, and the on_retry/sleep ordering of the transport gate.
class TestLLMBackoff < Minitest::Test
  def test_jitter_factor_stays_within_the_historical_pm20_bounds
    1_000.times do
      factor = Rubik::LLM::Backoff.jitter_factor
      assert_operator factor, :>=, 0.8, "jitter factor below the ±20% floor"
      assert_operator factor, :<=, 1.2, "jitter factor above the ±20% ceiling"
    end
  end

  def test_jitter_factor_matches_the_historical_expression_bit_for_bit
    [0.0, 0.17, 0.5, 0.83].each do |r|
      Rubik::LLM::Backoff.stub(:rand, r) do
        assert_equal 0.8 + (0.4 * r), Rubik::LLM::Backoff.jitter_factor
      end
    end
  end

  def test_jitter_factor_deterministic_landmarks
    Rubik::LLM::Backoff.stub(:rand, 0.0) do
      assert_equal 0.8, Rubik::LLM::Backoff.jitter_factor
    end
    Rubik::LLM::Backoff.stub(:rand, 0.5) do
      assert_equal 1.0, Rubik::LLM::Backoff.jitter_factor
    end
  end

  def test_jitter_factor_honors_custom_jitter_width
    200.times do
      factor = Rubik::LLM::Backoff.jitter_factor(jitter: 0.5)
      assert_operator factor, :>=, 0.5
      assert_operator factor, :<=, 1.5
    end
    Rubik::LLM::Backoff.stub(:rand, 0.5) do
      assert_equal 1.0, Rubik::LLM::Backoff.jitter_factor(jitter: 0.5)
    end
  end

  # The transport gate (HTTPClient.attempt_backoff_retry) raises 2**retries:
  # the zero-based counter is the exponent index, unchanged from the
  # hand-rolled original.
  def test_delay_transport_variant_exponent_is_zero_based_counter
    Rubik::LLM::Backoff.stub(:rand, 0.5) do # jitter factor exactly 1.0
      assert_equal 0.4, Rubik::LLM::Backoff.delay(base: 0.4, attempt: 0)
      assert_equal 0.8, Rubik::LLM::Backoff.delay(base: 0.4, attempt: 1)
      assert_equal 3.2, Rubik::LLM::Backoff.delay(base: 0.4, attempt: 3)
    end
  end

  # The 429 path (retry_delay_after) and the subagent resilience loop raise
  # 2**(n - 1): one-based counters map to the zero-based exponent index by
  # subtracting 1 at the call site — the deliberate off-by-one asymmetry is
  # preserved, not normalized.
  def test_delay_one_based_counters_pass_attempt_minus_one
    Rubik::LLM::Backoff.stub(:rand, 0.5) do
      assert_equal 2.0, Rubik::LLM::Backoff.delay(base: 2.0, attempt: 1 - 1)
      assert_equal 4.0, Rubik::LLM::Backoff.delay(base: 2.0, attempt: 2 - 1)
      assert_equal 0.5, Rubik::LLM::Backoff.delay(base: 0.5, attempt: 1 - 1)
      assert_equal 1.0, Rubik::LLM::Backoff.delay(base: 0.5, attempt: 2 - 1)
      assert_equal 2.0, Rubik::LLM::Backoff.delay(base: 0.5, attempt: 3 - 1)
    end
  end

  def test_retry_after_hint_precedes_computed_delay_without_jitter
    Rubik::LLM::Backoff.stub(:rand, 1.0) do # maximal jitter would betray any applied jitter
      assert_equal 12.0, Rubik::LLM::Backoff.delay(base: 100.0, attempt: 5, retry_after: 12.0)
    end
  end

  def test_retry_after_zero_hint_is_honored_not_a_fallback
    Rubik::LLM::Backoff.stub(:rand, 1.0) do
      assert_equal 0, Rubik::LLM::Backoff.delay(base: 100.0, attempt: 5, retry_after: 0)
      assert_equal 0.0, Rubik::LLM::Backoff.delay(base: 100.0, attempt: 5, retry_after: 0.0)
    end
  end

  def test_nil_hint_falls_back_to_jittered_exponential
    Rubik::LLM::Backoff.stub(:rand, 0.5) do
      assert_equal 1.0, Rubik::LLM::Backoff.delay(base: 1.0, attempt: 0, retry_after: nil)
    end
  end

  def test_max_delay_caps_computed_and_hint_delays
    Rubik::LLM::Backoff.stub(:rand, 0.5) do
      assert_equal 60, Rubik::LLM::Backoff.delay(base: 100.0, attempt: 5, max_delay: 60)
      assert_equal 7, Rubik::LLM::Backoff.delay(base: 100.0, attempt: 5, max_delay: 7, retry_after: 9999)
    end
  end

  def test_absent_max_delay_leaves_the_delay_uncapped
    Rubik::LLM::Backoff.stub(:rand, 0.0) do
      assert_equal 80.0, Rubik::LLM::Backoff.delay(base: 100.0, attempt: 0)
      assert_equal 81_920.0, Rubik::LLM::Backoff.delay(base: 100.0, attempt: 10)
    end
  end

  def test_attempts_exhausted_at_and_beyond_the_cap
    assert Rubik::LLM::Backoff.attempts_exhausted?(retries: 2, max_retries: 2)
    assert Rubik::LLM::Backoff.attempts_exhausted?(retries: 3, max_retries: 2)
    refute Rubik::LLM::Backoff.attempts_exhausted?(retries: 1, max_retries: 2)
    refute Rubik::LLM::Backoff.attempts_exhausted?(retries: 0, max_retries: 2)
  end

  def test_budget_gate_boundary_exactly_equal_fits
    assert Rubik::LLM::Backoff.over_budget?(elapsed: 119.0, delay: 2.0, max_wall_clock: 120)
    refute Rubik::LLM::Backoff.over_budget?(elapsed: 118.0, delay: 2.0, max_wall_clock: 120)
    refute Rubik::LLM::Backoff.over_budget?(elapsed: 120.0, delay: 0.0, max_wall_clock: 120)
    refute Rubik::LLM::Backoff.over_budget?(elapsed: 0.0, delay: 60.0, max_wall_clock: 60.0)
    assert Rubik::LLM::Backoff.over_budget?(elapsed: 0.0, delay: 60.01, max_wall_clock: 60.0)
  end

  def test_elapsed_since_reads_the_monotonic_clock
    start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    assert_operator Rubik::LLM::Backoff.elapsed_since(start), :>=, 0.0
    assert_in_delta 7.0, Rubik::LLM::Backoff.elapsed_since(start, now: start + 7.0)
  end

  def test_transport_gate_increments_then_notifies_then_sleeps
    events = []
    start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    Rubik::LLM::HTTPClient.stub(:sleep, ->(s) { events << [:sleep, s] }) do
      first = Rubik::LLM::HTTPClient.attempt_backoff_retry(
        retries: 0, max_retries: 2, start_time: start, backoff_base: 0.0,
        max_wall_clock: 120, reason: "HTTP 503",
        on_retry: ->(retries, max, reason) { events << [:on_retry, retries, max, reason] }
      )
      assert_equal 1, first
      second = Rubik::LLM::HTTPClient.attempt_backoff_retry(
        retries: first, max_retries: 2, start_time: start, backoff_base: 0.0,
        max_wall_clock: 120, reason: "Errno::ECONNRESET",
        on_retry: ->(retries, max, reason) { events << [:on_retry, retries, max, reason] }
      )
      assert_equal 2, second
    end
    assert_equal [
      [:on_retry, 1, 2, "HTTP 503"], [:sleep, 0.0],
      [:on_retry, 2, 2, "Errno::ECONNRESET"], [:sleep, 0.0]
    ], events
  end

  def test_transport_gate_returns_nil_when_attempts_exhausted
    slept = []
    start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    Rubik::LLM::HTTPClient.stub(:sleep, ->(s) { slept << s }) do
      result = Rubik::LLM::HTTPClient.attempt_backoff_retry(
        retries: 2, max_retries: 2, start_time: start, backoff_base: 1.0,
        max_wall_clock: 120, reason: "HTTP 503",
        on_retry: ->(_retries, _max, _reason) { flunk("on_retry must not fire when attempts are exhausted") }
      )
      assert_nil result
    end
    assert_empty slept
  end

  def test_transport_gate_returns_nil_when_wall_clock_budget_exhausted
    slept = []
    start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    Rubik::LLM::HTTPClient.stub(:sleep, ->(s) { slept << s }) do
      result = Rubik::LLM::HTTPClient.attempt_backoff_retry(
        retries: 0, max_retries: 5, start_time: start - 119.5, backoff_base: 1.0,
        max_wall_clock: 120, reason: "HTTP 503",
        on_retry: ->(_retries, _max, _reason) { flunk("on_retry must not fire when the wall-clock budget is spent") }
      )
      assert_nil result
    end
    assert_empty slept
  end
end
