# frozen_string_literal: true

require_relative "../test_helper"
require "rubik/llm/failover_provider"
require "rubik/llm/circuit_breaker"
require "rubik/llm/provider"

# Issue #890: failover only on transient errors after the retry budget,
# never mid-stream, never on permanent errors; breaker-open skips.
class TestLLMFailover < Minitest::Test
  class FakeProvider < Rubik::LLM::BaseProvider
    attr_reader :calls

    def initialize(behavior)
      super()
      @behavior = behavior
      @calls = 0
    end

    def stream_chat(_messages, _opts = {}, &block)
      @calls += 1
      case @behavior
      when :transient then raise Rubik::LLM::ClientError.new("boom", transient: true)
      when :permanent then raise Rubik::LLM::ClientError.new("bad request", transient: false)
      when :mid_stream
        block.call(Rubik::LLM::Chunk.new(text_delta: "partial"))
        raise Rubik::LLM::ClientError.new("cut", transient: true)
      else
        block.call(Rubik::LLM::Chunk.new(text_delta: "ok", done: true))
        nil
      end
    end

    def complete(_messages, _opts = {})
      @calls += 1
      raise Rubik::LLM::ClientError.new("boom", transient: true) if @behavior == :transient

      Rubik::LLM::Response.new(text: "ok")
    end
  end

  def build(primary_behavior, fallback_behavior = :ok, threshold: 3)
    breaker = Rubik::LLM::CircuitBreaker.new(threshold: threshold)
    primary = FakeProvider.new(primary_behavior)
    fallback = FakeProvider.new(fallback_behavior)
    decorator = Rubik::LLM::FailoverProvider.new(
      primary: primary, primary_key: "primary",
      fallbacks: [["fallback", fallback]], circuit_breaker: breaker
    )
    [decorator, primary, fallback, breaker]
  end

  def test_transient_failure_fails_over_before_any_chunk
    decorator, primary, fallback, = build(:transient)
    chunks = []
    decorator.stream_chat([{ role: "user", content: "hi" }]) { |c| chunks << c }

    assert_equal 1, primary.calls
    assert_equal 1, fallback.calls
    assert_equal "ok", chunks.map(&:text_delta).compact.join
  end

  def test_permanent_error_never_fails_over
    decorator, _primary, fallback, = build(:permanent)
    assert_raises(Rubik::LLM::ClientError) do
      decorator.stream_chat([{ role: "user", content: "hi" }]) { |_c| nil }
    end
    assert_equal 0, fallback.calls
  end

  def test_mid_stream_failure_never_switches
    decorator, _primary, fallback, = build(:mid_stream)
    chunks = []
    assert_raises(Rubik::LLM::ClientError) do
      decorator.stream_chat([{ role: "user", content: "hi" }]) { |c| chunks << c }
    end
    assert_equal 0, fallback.calls, "a failure after delivery must not restart on another provider"
    assert_equal "partial", chunks.first.text_delta
  end

  def test_open_breaker_skips_primary
    decorator, primary, fallback, breaker = build(:ok, :ok, threshold: 1)
    breaker.record_failure("primary")

    chunks = []
    decorator.stream_chat([{ role: "user", content: "hi" }]) { |c| chunks << c }

    assert_equal 0, primary.calls
    assert_equal 1, fallback.calls
    assert_equal "ok", chunks.map(&:text_delta).compact.join
  end

  def test_complete_fails_over_on_transient
    decorator, = build(:transient)
    res = decorator.complete([{ role: "user", content: "hi" }])
    assert_equal "ok", res.text
  end

  def test_registry_wraps_routed_provider_when_fallback_configured
    config = Rubik::Config.new(root_dir: Dir.mktmpdir, home_dir: Dir.mktmpdir)
    config.set("llm.fallback", ["ollama/llama3"])
    registry = Rubik::LLM::Registry.new(config)

    routed = registry.get_for({ "provider" => "openai", "name" => "gpt-5" })
    assert_instance_of Rubik::LLM::FailoverProvider, routed
    assert_equal ["ollama"], routed.fallback_keys
  end

  def test_registry_without_fallback_returns_bare_provider
    config = Rubik::Config.new(root_dir: Dir.mktmpdir, home_dir: Dir.mktmpdir)
    registry = Rubik::LLM::Registry.new(config)

    routed = registry.get_for({ "provider" => "openai", "name" => "gpt-5" })
    refute_instance_of Rubik::LLM::FailoverProvider, routed
  end
end
