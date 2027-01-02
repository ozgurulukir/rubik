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

  # Issue #1382: an exit that records no outcome (Interrupt, consumer fault)
  # must hand the claimed trial back without reopening or penalizing count.
  def test_release_trial_frees_the_half_open_slot_without_reopening
    now = 1_000.0
    breaker = Rubik::LLM::CircuitBreaker.new(threshold: 1, cooldown_seconds: 10, clock: -> { now })
    breaker.record_failure("openai")
    failed_at = now

    now += 11
    tokens = []
    refute breaker.open?("openai") { |token| tokens << token }, "first caller claims the trial"
    assert_equal [1], tokens

    breaker.release_trial("openai", tokens.first)
    stat = breaker.stats["openai"]
    assert_equal :half_open, stat[:state]
    refute stat[:trial_in_flight]
    assert_nil stat[:trial_started_at]
    assert_equal 0, stat[:count], "count is untouched"
    assert_equal failed_at, stat[:last_failure_at], "cooldown anchor is untouched"
    assert_nil stat[:trial_token]

    refute breaker.open?("openai") { |token| tokens << token }, "next caller claims a fresh trial immediately"
    assert_equal [1, 2], tokens, "each claim gets a distinct token"
    assert breaker.stats["openai"][:trial_in_flight]
  end

  def test_release_trial_is_noop_in_closed_and_open_states
    now = 1_000.0
    breaker = Rubik::LLM::CircuitBreaker.new(threshold: 1, cooldown_seconds: 10, clock: -> { now })
    breaker.release_trial("openai")
    assert_empty breaker.stats

    breaker.record_failure("openai")
    before = breaker.stats["openai"]
    breaker.release_trial("openai")
    assert_equal before, breaker.stats["openai"], "an :open stat must not be altered"
    assert breaker.open?("openai")
  end

  def test_stale_claim_token_cannot_release_a_newer_trial
    now = 1_000.0
    breaker = Rubik::LLM::CircuitBreaker.new(threshold: 1, cooldown_seconds: 10, clock: -> { now })
    breaker.record_failure("openai")
    now += 11

    first_token = nil
    refute breaker.open?("openai") { |token| first_token = token }
    breaker.release_trial("openai", first_token)

    second_token = nil
    refute breaker.open?("openai") { |token| second_token = token }
    refute_equal first_token, second_token

    breaker.release_trial("openai", first_token)
    assert breaker.stats["openai"][:trial_in_flight], "a stale caller must not release another attempt's trial"
    assert_equal second_token, breaker.stats["openai"][:trial_token]

    breaker.release_trial("openai", second_token)
    refute breaker.stats["openai"][:trial_in_flight]
  end

  def test_nil_or_bogus_token_cannot_release_in_flight_trial
    now = 1_000.0
    breaker = Rubik::LLM::CircuitBreaker.new(threshold: 1, cooldown_seconds: 10, clock: -> { now })
    breaker.record_failure("openai")
    now += 11

    token = nil
    refute breaker.open?("openai") { |claimed| token = claimed }

    breaker.release_trial("openai")
    assert breaker.stats["openai"][:trial_in_flight], "a token-less release must be a no-op"
    assert_equal token, breaker.stats["openai"][:trial_token]

    breaker.release_trial("openai", token + 999)
    assert breaker.stats["openai"][:trial_in_flight], "an unmatched token must be a no-op"
    assert_equal token, breaker.stats["openai"][:trial_token]

    breaker.release_trial("openai", token)
    refute breaker.stats["openai"][:trial_in_flight]
  end

  def test_open_yields_token_outside_monitor_with_trial_reserved
    now = 1_000.0
    breaker = Rubik::LLM::CircuitBreaker.new(threshold: 1, cooldown_seconds: 10, clock: -> { now })
    breaker.record_failure("openai")
    now += 11

    entered = Queue.new
    proceed = Queue.new
    token = nil
    caller = Thread.new do
      breaker.open?("openai") do |claimed|
        token = claimed
        entered << true
        proceed.pop
      end
    end
    entered.pop
    begin
      concurrent = Thread.new { breaker.stats }
      assert concurrent.join(1), "the claim block must run outside the monitor"
      assert concurrent.value["openai"][:trial_in_flight]
      assert_equal token, concurrent.value["openai"][:trial_token]
      assert breaker.open?("openai"), "a concurrent caller sees the reserved trial as in flight"
    ensure
      proceed << true
      caller.join(1)
    end
    refute caller.value
  end

  def test_open_releases_trial_when_claim_block_raises
    now = 1_000.0
    breaker = Rubik::LLM::CircuitBreaker.new(threshold: 1, cooldown_seconds: 10, clock: -> { now })
    breaker.record_failure("openai")
    now += 11

    error = assert_raises(RuntimeError) do
      breaker.open?("openai") { |token| raise "consumer blew up: #{token}" }
    end
    assert_equal "consumer blew up: 1", error.message, "the block receives the claim token"
    stat = breaker.stats["openai"]
    assert_equal :half_open, stat[:state]
    refute stat[:trial_in_flight]
    assert_nil stat[:trial_token]

    tokens = []
    refute breaker.open?("openai") { |token| tokens << token }
    assert_equal [2], tokens, "the next caller claims a fresh distinct token"
  end

  def test_open_releases_trial_when_claim_block_raises_interrupt
    now = 1_000.0
    breaker = Rubik::LLM::CircuitBreaker.new(threshold: 1, cooldown_seconds: 10, clock: -> { now })
    breaker.record_failure("openai")
    now += 11

    assert_raises(Interrupt) { breaker.open?("openai") { |_token| raise Interrupt } }
    stat = breaker.stats["openai"]
    assert_equal :half_open, stat[:state]
    refute stat[:trial_in_flight]
    assert_nil stat[:trial_token]

    token = nil
    refute breaker.open?("openai") { |claimed| token = claimed }
    assert_equal 2, token
  end

  def test_wedged_trial_reclaim_releases_only_the_new_token
    now = 1_000.0
    breaker = Rubik::LLM::CircuitBreaker.new(threshold: 1, cooldown_seconds: 10, clock: -> { now })
    breaker.record_failure("openai")
    now += 11

    first_token = nil
    refute breaker.open?("openai") { |token| first_token = token }, "A claims the trial"
    assert_equal 1, first_token
    assert_equal first_token, breaker.stats["openai"][:trial_token]

    now += 11
    second_token = nil
    refute breaker.open?("openai") { |token| second_token = token }, "B reclaims the wedged trial"
    assert_equal 2, second_token
    assert_equal second_token, breaker.stats["openai"][:trial_token]
    assert breaker.stats["openai"][:trial_in_flight]

    breaker.release_trial("openai", first_token)
    assert breaker.stats["openai"][:trial_in_flight], "A's stale release must not clear B's trial"
    assert_equal second_token, breaker.stats["openai"][:trial_token]

    breaker.release_trial("openai", second_token)
    refute breaker.stats["openai"][:trial_in_flight]
    assert_nil breaker.stats["openai"][:trial_token]
  end
end
