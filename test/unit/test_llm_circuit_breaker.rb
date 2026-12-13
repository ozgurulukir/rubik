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

  def test_half_opens_after_cooldown
    now = 1_000.0
    breaker = Rubik::LLM::CircuitBreaker.new(threshold: 1, cooldown_seconds: 60, clock: -> { now })
    breaker.record_failure("openai")
    assert breaker.open?("openai")

    now += 61
    refute breaker.open?("openai")
  end
end
