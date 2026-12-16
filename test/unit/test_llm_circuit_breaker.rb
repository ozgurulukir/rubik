# frozen_string_literal: true

require_relative "../test_helper"
require "rubik/llm/circuit_breaker"

# Issue #890: per-provider circuit breaker (3 transient failures / 300 s).
class TestLLMCircuitBreaker < Minitest::Test
  def test_opens_after_threshold_consecutive_failures
    breaker = Rubik::LLM::CircuitBreaker.new(threshold: 3, cooldown_seconds: 300)

    refute breaker.open?("openai")
    2.times { breaker.record_failure("openai") }
    refute breaker.open?("openai")
    breaker.record_failure("openai")
    assert breaker.open?("openai")
    refute breaker.open?("anthropic"), "breakers are keyed per provider"
  end

  def test_success_resets_the_count
    breaker = Rubik::LLM::CircuitBreaker.new(threshold: 2)
    breaker.record_failure("openai")
    breaker.record_success("openai")
    breaker.record_failure("openai")

    refute breaker.open?("openai")
  end

  # Issue #966: attempt keys go through ProviderKey.normalize, so padded
  # spellings share one bucket and garbage encodings never raise.
  def test_padded_keys_share_one_bucket
    breaker = Rubik::LLM::CircuitBreaker.new(threshold: 1)
    breaker.record_failure(" OpenAI/GPT-4o ")

    assert breaker.open?("openai/gpt-4o")
    breaker.record_success(" OPENAI/gpt-4o")
    refute breaker.open?("openai/gpt-4o")
  end

  def test_invalid_encoding_key_does_not_raise
    breaker = Rubik::LLM::CircuitBreaker.new(threshold: 1)
    invalid = "openai/\xFF".dup.force_encoding("UTF-8")

    breaker.record_failure(invalid)
    assert breaker.open?(invalid)
    breaker.record_success(invalid)
    refute breaker.open?(invalid)
  end

  def test_half_opens_after_cooldown
    now = 1_000.0
    breaker = Rubik::LLM::CircuitBreaker.new(threshold: 1, cooldown_seconds: 60, clock: -> { now })
    breaker.record_failure("openai")
    assert breaker.open?("openai")

    now += 61
    refute breaker.open?("openai")
  end

  def test_half_open_allows_single_trial_and_success_closes
    now = 1_000.0
    breaker = Rubik::LLM::CircuitBreaker.new(threshold: 1, cooldown_seconds: 60, clock: -> { now })
    breaker.record_failure("openai")

    now += 61
    refute breaker.open?("openai"), "first caller after cooldown claims the sole trial"
    assert breaker.open?("openai"), "concurrent callers during the trial must see the circuit open"
    assert_equal :half_open, breaker.stats["openai"][:state]
    assert breaker.stats["openai"][:trial_in_flight]

    breaker.record_success("openai")
    refute breaker.open?("openai")
    assert_nil breaker.stats["openai"]
  end

  # Issue #917: cooldown_seconds: 0 compares with strict >, so the
  # circuit is still open at the exact failure instant and only
  # elapses once any positive time has passed.
  def test_zero_cooldown_still_open_at_exact_failure_instant
    now = 1_000.0
    breaker = Rubik::LLM::CircuitBreaker.new(threshold: 1, cooldown_seconds: 0, clock: -> { now })
    breaker.record_failure("openai")

    assert breaker.open?("openai"), "0 > 0 is false: still open at the same monotonic instant"

    now += 0.001
    refute breaker.open?("openai"), "any positive elapsed time exceeds a zero cooldown"
  end

  # Issue #1008: a permanent error during a half-open trial is a definitive
  # outcome — reopen from that instant, not from the abandoned trial start.
  def test_permanent_error_during_half_open_reopens_with_reset_cooldown
    now = 1_000.0
    breaker = Rubik::LLM::CircuitBreaker.new(threshold: 1, cooldown_seconds: 60, clock: -> { now })
    breaker.record_failure("openai")
    assert breaker.open?("openai")

    now += 61
    refute breaker.open?("openai"), "cooldown elapsed: one trial is granted"
    assert_equal :half_open, breaker.stats["openai"][:state]

    now += 5
    breaker.record_permanent_failure("openai")
    stat = breaker.stats["openai"]
    assert_equal :open, stat[:state]
    refute stat[:trial_in_flight]
    assert_equal now, stat[:last_failure_at], "cooldown restarts from the permanent error"
    assert breaker.open?("openai"), "the breaker is open immediately again"

    now += 60
    assert breaker.open?("openai"), "the abandoned trial must not shorten the fresh cooldown"
    now += 1
    refute breaker.open?("openai"), "a new trial is granted after the reset cooldown"
  end

  def test_failed_trial_reopens_immediately_without_full_threshold
    now = 1_000.0
    breaker = Rubik::LLM::CircuitBreaker.new(threshold: 3, cooldown_seconds: 60, clock: -> { now })
    3.times { breaker.record_failure("openai") }
    assert breaker.open?("openai")

    now += 61
    refute breaker.open?("openai"), "cooldown elapsed: one trial is allowed"
    breaker.record_failure("openai")

    assert breaker.open?("openai"), "a failed trial re-opens immediately, no fresh threshold needed"
    assert_equal :open, breaker.stats["openai"][:state]

    now += 61
    refute breaker.open?("openai"), "the re-opened circuit half-opens again after a full cooldown"
  end
end
