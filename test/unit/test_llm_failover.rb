# frozen_string_literal: true

require_relative "../test_helper"
require "openssl"
require "rubik/llm/failover_provider"
require "rubik/llm/circuit_breaker"
require "rubik/llm/profiles"

# Issue #890: failover only on transient errors after the retry budget,
# never mid-stream, never on permanent errors; breaker-open skips.
class TestLLMFailover < Minitest::Test
  class FakeProvider < Rubik::LLM::BaseProvider
    attr_reader :calls, :received_opts, :name, :model

    def initialize(behavior, name: nil, model: nil, capabilities: nil)
      super()
      @behavior = behavior
      @calls = 0
      @received_opts = []
      @name = name
      @model = model
      @capabilities = capabilities
    end

    def flavor = @name

    def stream_chat(_messages, opts = {}, &block)
      @calls += 1
      @received_opts << opts
      case @behavior
      when :transient then raise Rubik::LLM::ClientError.new("boom", transient: true)
      when :permanent then raise Rubik::LLM::ClientError.new("bad request", transient: false)
      when :transient_stdlib then raise Errno::ECONNRESET, "connection reset by peer"
      when :nontransient_stdlib then raise ArgumentError, "bad argument"
      when :interrupt then raise Interrupt
      when :interrupt_once
        raise Interrupt if @calls == 1

        block.call(Rubik::LLM::Chunk.new(text_delta: "ok", done: true))
        nil
      # Issue #1382/#587: mirror streaming.rb's wrap of a consumer callback
      # failure in StreamCallbackError (never a provider fault).
      when :callback_error
        begin
          block.call(Rubik::LLM::Chunk.new(text_delta: "partial"))
        rescue StandardError => e
          raise Rubik::LLM::StreamCallbackError, "Streaming callback failed: #{e.class}: #{e.message}"
        end
      # Issue #1382: a plain Enumerator drains through FailoverProvider's own
      # delivery loop (not the provider's callback path).
      when :enumerator
        Enumerator.new do |y|
          y << Rubik::LLM::Chunk.new(text_delta: "partial")
          y << Rubik::LLM::Chunk.new(text_delta: "end", done: true)
        end
      when :enumerator_provider_error
        Enumerator.new do |y|
          y << Rubik::LLM::Chunk.new(text_delta: "partial")
          raise Rubik::LLM::ClientError.new("provider cut", transient: true)
        end
      when :mid_stream
        block.call(Rubik::LLM::Chunk.new(text_delta: "partial"))
        raise Rubik::LLM::ClientError.new("cut", transient: true)
      # Issue #1381: streaming.rb wraps Net::ReadTimeout in a non-transient
      # ClientError (deliberate client policy); the timeout survives only
      # as the exception cause.
      when :stream_read_timeout then raise_wrapped(Net::ReadTimeout.new("x"))
      when :stream_read_timeout_after_chunk
        block.call(Rubik::LLM::Chunk.new(text_delta: "partial"))
        raise_wrapped(Net::ReadTimeout.new("x"))
      # Issue #1388: TLS handshake failures take the same wrap path, so the
      # SSLError must survive as the cause too.
      when :stream_ssl_error then raise_wrapped(OpenSSL::SSL::SSLError.new("certificate verify failed"))
      when :stream_ssl_error_after_chunk
        block.call(Rubik::LLM::Chunk.new(text_delta: "partial"))
        raise_wrapped(OpenSSL::SSL::SSLError.new("certificate verify failed"))
      when :stream_nontransient_cause then raise_wrapped(ArgumentError.new("bad request"))
      else
        block.call(Rubik::LLM::Chunk.new(text_delta: "ok", done: true))
        nil
      end
    end

    def complete(_messages, opts = {})
      @calls += 1
      @received_opts << opts
      raise Rubik::LLM::ClientError.new("boom", transient: true) if @behavior == :transient
      raise Rubik::LLM::ClientError.new("bad request", transient: false) if @behavior == :permanent
      raise Errno::ECONNRESET, "connection reset by peer" if @behavior == :transient_stdlib
      raise ArgumentError, "bad argument" if @behavior == :nontransient_stdlib
      raise Interrupt if @behavior == :interrupt

      if @behavior == :interrupt_once
        raise Interrupt if @calls == 1

        return Rubik::LLM::Response.new(text: "ok")
      end
      raise Rubik::LLM::StreamCallbackError, "Streaming callback failed: RuntimeError: consumer blew up" if @behavior == :callback_error

      raise_wrapped(Net::ReadTimeout.new("x")) if @behavior == :stream_read_timeout
      raise_wrapped(OpenSSL::SSL::SSLError.new("certificate verify failed")) if @behavior == :stream_ssl_error

      Rubik::LLM::Response.new(text: "ok")
    end

    private

    # Re-raising from a rescue of `cause` makes Ruby attach it as the
    # wrapper's #cause, mirroring streaming.rb's wrap site.
    def raise_wrapped(cause)
      raise cause
    rescue StandardError
      raise Rubik::LLM::ClientError, "Network error during stream: #{cause.message}"
    end
  end

  def build(primary_behavior, fallback_behavior = :ok, threshold: 3, cooldown_seconds: 300, clock: nil)
    breaker = Rubik::LLM::CircuitBreaker.new(threshold: threshold, cooldown_seconds: cooldown_seconds, clock: clock)
    primary = FakeProvider.new(primary_behavior)
    fallback = FakeProvider.new(fallback_behavior)
    decorator = Rubik::LLM::FailoverProvider.new(
      primary: primary, primary_key: "primary",
      fallbacks: [["fallback", fallback]], circuit_breaker: breaker
    )
    [decorator, primary, fallback, breaker]
  end

  # Issue #966: primary/fallback attempt keys go through
  # ProviderKey.normalize at construction (trim + downcase, encoding-safe).
  def test_attempt_keys_are_normalized_at_construction
    breaker = Rubik::LLM::CircuitBreaker.new
    decorator = Rubik::LLM::FailoverProvider.new(
      primary: FakeProvider.new(:ok), primary_key: " OpenAI/GPT-4o ",
      fallbacks: [[" Ollama/llama3 ", FakeProvider.new(:ok)]], circuit_breaker: breaker
    )

    assert_equal "openai/gpt-4o", decorator.primary_key
    assert_equal ["ollama/llama3"], decorator.fallback_keys
  end

  # Issue #972: invalid-encoding and blank attempt keys normalize to ""
  # at construction instead of raising on downcase.
  def test_attempt_keys_invalid_and_blank_normalize_to_empty
    breaker = Rubik::LLM::CircuitBreaker.new
    invalid = "OpenAI\xFF".dup.force_encoding("UTF-8")
    decorator = Rubik::LLM::FailoverProvider.new(
      primary: FakeProvider.new(:ok), primary_key: invalid,
      fallbacks: [[invalid.dup, FakeProvider.new(:ok)]], circuit_breaker: breaker
    )

    assert_equal "", decorator.primary_key
    assert_equal [""], decorator.fallback_keys

    blank = Rubik::LLM::FailoverProvider.new(
      primary: FakeProvider.new(:ok), primary_key: "   ",
      fallbacks: [["\u00A0", FakeProvider.new(:ok)]], circuit_breaker: breaker
    )

    assert_equal "", blank.primary_key
    assert_equal [""], blank.fallback_keys
  end

  # Issue #973: FailoverProvider#name returns the canonical provider
  # spelling, never the primary's raw padded name.
  def test_name_normalizes_padded_primary_name
    breaker = Rubik::LLM::CircuitBreaker.new
    decorator = Rubik::LLM::FailoverProvider.new(
      primary: FakeProvider.new(:ok, name: " Custom "), primary_key: "primary",
      circuit_breaker: breaker
    )

    assert_equal "custom", decorator.name
  end

  # Issue #973: a blank, invalid-encoding, or absent primary name falls
  # back to the already-normalized primary_key.
  def test_name_falls_back_to_primary_key_when_primary_name_unusable
    breaker = Rubik::LLM::CircuitBreaker.new
    invalid = "Custom\xFF".dup.force_encoding("UTF-8")

    ["   ", invalid, nil].each do |raw_name|
      decorator = Rubik::LLM::FailoverProvider.new(
        primary: FakeProvider.new(:ok, name: raw_name), primary_key: " Primary ",
        circuit_breaker: breaker
      )
      assert_equal "primary", decorator.name, "primary name #{raw_name.inspect} must fall back to primary_key"
    end

    nameless = Rubik::LLM::FailoverProvider.new(
      primary: Object.new, primary_key: " Primary ", circuit_breaker: breaker
    )
    assert_equal "primary", nameless.name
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

  # Issue #1381: a non-transient ClientError whose cause is a stream read
  # timeout fails over before any chunk, and counts toward the breaker.
  def test_stream_read_timeout_cause_fails_over_before_any_chunk
    decorator, primary, fallback, breaker = build(:stream_read_timeout)
    chunks = []
    decorator.stream_chat([{ role: "user", content: "hi" }]) { |c| chunks << c }

    assert_equal 1, primary.calls
    assert_equal 1, fallback.calls
    assert_equal "ok", chunks.map(&:text_delta).compact.join
    assert_equal 1, breaker.stats["primary"][:count]
  end

  def test_complete_fails_over_on_stream_read_timeout_cause
    decorator, _primary, fallback, breaker = build(:stream_read_timeout)
    res = decorator.complete([{ role: "user", content: "hi" }])

    assert_equal "ok", res.text
    assert_equal 1, fallback.calls
    assert_equal 1, breaker.stats["primary"][:count]
  end

  # Issue #1381: the delivered guard still wins -- a chunk already reached
  # the consumer, so the same wrapped timeout must not switch providers.
  def test_stream_read_timeout_cause_after_chunk_never_switches
    decorator, _primary, fallback, = build(:stream_read_timeout_after_chunk)
    chunks = []
    assert_raises(Rubik::LLM::ClientError) do
      decorator.stream_chat([{ role: "user", content: "hi" }]) { |c| chunks << c }
    end
    assert_equal 0, fallback.calls, "a failure after delivery must not restart on another provider"
    assert_equal "partial", chunks.first.text_delta
  end

  # Issue #1388: a wrapped TLS/SSL handshake error is a transport hiccup:
  # fail over before any chunk and count it toward the breaker.
  def test_stream_ssl_error_cause_fails_over_before_any_chunk
    decorator, primary, fallback, breaker = build(:stream_ssl_error)
    chunks = []
    decorator.stream_chat([{ role: "user", content: "hi" }]) { |c| chunks << c }

    assert_equal 1, primary.calls
    assert_equal 1, fallback.calls
    assert_equal "ok", chunks.map(&:text_delta).compact.join
    assert_equal 1, breaker.stats["primary"][:count]
  end

  def test_complete_fails_over_on_stream_ssl_error_cause
    decorator, _primary, fallback, breaker = build(:stream_ssl_error)
    res = decorator.complete([{ role: "user", content: "hi" }])

    assert_equal "ok", res.text
    assert_equal 1, fallback.calls
    assert_equal 1, breaker.stats["primary"][:count]
  end

  # Delivered-guard regression, not SSL classification: a delivered chunk forbids switching providers regardless of cause.
  def test_stream_ssl_error_cause_after_chunk_never_switches
    decorator, _primary, fallback, = build(:stream_ssl_error_after_chunk)
    chunks = []
    assert_raises(Rubik::LLM::ClientError) do
      decorator.stream_chat([{ role: "user", content: "hi" }]) { |c| chunks << c }
    end
    assert_equal 0, fallback.calls, "a failure after delivery must not restart on another provider"
    assert_equal "partial", chunks.first.text_delta
  end

  # Issue #1381: a non-transient cause leaves classification unchanged --
  # a permanent primary error still never fails over.
  def test_non_transient_cause_never_fails_over
    decorator, _primary, fallback, breaker = build(:stream_nontransient_cause)
    error = assert_raises(Rubik::LLM::ClientError) do
      decorator.stream_chat([{ role: "user", content: "hi" }]) { |_c| nil }
    end

    assert_equal 0, fallback.calls
    assert_instance_of ArgumentError, error.cause
    assert_empty breaker.stats, "non-transient errors must not trip the breaker"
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

  def test_fallback_attempt_does_not_receive_primary_routed_opts
    decorator, primary, fallback, = build(:transient)
    opts = { model: "gpt-5", context_limit: 999, max_tokens: 111, max_output_tokens: 222, num_ctx: 333, temperature: 0.5 }
    decorator.complete([{ role: "user", content: "hi" }], opts)

    assert_equal "gpt-5", primary.received_opts.first[:model]
    fallback_opts = fallback.received_opts.first
    refute fallback_opts.key?(:model), "primary's routed model must not leak into the fallback attempt"
    refute fallback_opts.key?(:context_limit)
    refute fallback_opts.key?(:max_tokens)
    refute fallback_opts.key?(:max_output_tokens)
    refute fallback_opts.key?(:num_ctx)
    assert_equal 0.5, fallback_opts[:temperature]
    assert_equal "gpt-5", opts[:model], "per-attempt dup must leave the caller's opts untouched"
  end

  # Issue #1125: fallback attempts must not inherit primary endpoint, key,
  # capabilities, or headers (symbol or string keys).
  def test_fallback_attempt_drops_primary_credentials_and_endpoint
    decorator, primary, fallback, = build(:transient)
    opts = {
      endpoint: "https://primary.example/v1",
      "endpoint" => "https://primary-str.example/v1",
      api_key: "sk-primary-secret",
      "api_key" => "sk-primary-str-secret",
      capabilities: :primary_caps,
      "capabilities" => :primary_str_caps,
      headers: { "Authorization" => "Bearer sk-primary-secret" },
      "headers" => { "x-api-key" => "sk-primary-str-secret" },
      temperature: 0.2
    }
    decorator.complete([{ role: "user", content: "hi" }], opts)

    assert_equal "https://primary.example/v1", primary.received_opts.first[:endpoint]
    fallback_opts = fallback.received_opts.first
    [:endpoint, :api_key, :capabilities, :headers].each do |key|
      refute fallback_opts.key?(key), "primary #{key.inspect} must not leak into fallback"
      refute fallback_opts.key?(key.to_s), "primary #{key.to_s.inspect} must not leak into fallback"
    end
    assert_equal 0.2, fallback_opts[:temperature]
    assert_equal "sk-primary-secret", opts[:api_key], "caller opts must remain untouched"
  end

  # Issue #1008: the primary's :max_completion_tokens is re-expressed under
  # the target provider's declared wire name, for every supported spelling.
  def test_fallback_normalizes_output_limit_to_target_token_param
    ["max_tokens", "max_output_tokens"].each do |token_param|
      breaker = Rubik::LLM::CircuitBreaker.new(threshold: 3)
      primary = FakeProvider.new(:transient)
      fallback = FakeProvider.new(:ok, capabilities: Rubik::LLM::Capabilities.new(token_param: token_param))
      decorator = Rubik::LLM::FailoverProvider.new(
        primary: primary, primary_key: "primary",
        fallbacks: [["fallback", fallback]], circuit_breaker: breaker
      )

      decorator.complete([{ role: "user", content: "hi" }], { max_completion_tokens: 1_234 })

      opts = fallback.received_opts.fetch(0)
      assert_equal 1_234, opts[token_param.to_sym], "target #{token_param} must carry the explicit limit"
      refute opts.key?(:max_completion_tokens), "primary spelling must not reach the fallback"
      refute opts.key?("max_completion_tokens"), "string spelling must not reach the fallback"
    end
  end

  # Both spellings may arrive from different middleware layers; neither may
  # survive into the fallback's wire options (#1008).
  def test_fallback_drops_both_spellings_of_primary_limit
    breaker = Rubik::LLM::CircuitBreaker.new(threshold: 3)
    fallback = FakeProvider.new(:ok)
    decorator = Rubik::LLM::FailoverProvider.new(
      primary: FakeProvider.new(:transient), primary_key: "primary",
      fallbacks: [["fallback", fallback]], circuit_breaker: breaker
    )

    decorator.complete([{ role: "user", content: "hi" }],
                       { max_completion_tokens: 1_234, "max_completion_tokens" => 5_678 })

    opts = fallback.received_opts.fetch(0)
    assert_equal 1_234, opts[:max_tokens], "symbol spelling wins when both are present"
    refute opts.key?(:max_completion_tokens)
    refute opts.key?("max_completion_tokens"), "string spelling must be deleted even after a symbol hit"
  end

  def test_transient_standard_error_fails_over
    decorator, _primary, fallback, breaker = build(:transient_stdlib)
    res = decorator.complete([{ role: "user", content: "hi" }])

    assert_equal "ok", res.text
    assert_equal 1, fallback.calls
    assert_equal 1, breaker.stats["primary"][:count]
  end

  def test_non_transient_standard_error_propagates_without_failover
    decorator, _primary, fallback, breaker = build(:nontransient_stdlib)
    assert_raises(ArgumentError) do
      decorator.complete([{ role: "user", content: "hi" }])
    end

    assert_equal 0, fallback.calls
    assert_empty breaker.stats, "non-transient errors must not trip the breaker"
  end

  def test_interrupt_propagates_without_failover
    decorator, _primary, fallback, = build(:interrupt)
    assert_raises(Interrupt) do
      decorator.complete([{ role: "user", content: "hi" }])
    end

    assert_equal 0, fallback.calls
  end

  def test_identity_stays_with_primary_after_fallback_success
    breaker = Rubik::LLM::CircuitBreaker.new(threshold: 3)
    primary = FakeProvider.new(:transient, name: "primary-name", model: "primary-model", capabilities: :primary_caps)
    fallback = FakeProvider.new(:ok, name: "fallback-name", model: "fallback-model", capabilities: :fallback_caps)
    decorator = Rubik::LLM::FailoverProvider.new(
      primary: primary, primary_key: "primary",
      fallbacks: [["fallback", fallback]], circuit_breaker: breaker
    )

    decorator.complete([{ role: "user", content: "hi" }])

    assert_equal "primary-name", decorator.name
    assert_equal "primary-model", decorator.model
    assert_equal :primary_caps, decorator.capabilities
    assert_equal "primary-name", decorator.flavor
  end

  def test_same_provider_different_model_fallback_attempted_after_primary_failure
    breaker = Rubik::LLM::CircuitBreaker.new(threshold: 1)
    primary = FakeProvider.new(:transient)
    fallback = FakeProvider.new(:ok)
    decorator = Rubik::LLM::FailoverProvider.new(
      primary: primary, primary_key: "openai/gpt-5",
      fallbacks: [["openai/gpt-4", fallback]], circuit_breaker: breaker
    )

    res = decorator.complete([{ role: "user", content: "hi" }])

    assert_equal "ok", res.text
    assert_equal 1, fallback.calls
    assert breaker.open?("openai/gpt-5")
  end

  def test_registry_wraps_routed_provider_when_fallback_configured
    config = Rubik::Config.new(root_dir: Dir.mktmpdir, home_dir: Dir.mktmpdir)
    config.set("llm.fallback", ["ollama/llama3"])
    registry = Rubik::LLM::Registry.new(config)

    routed = registry.get_for({ "provider" => "openai", "name" => "gpt-5" })
    assert_instance_of Rubik::LLM::FailoverProvider, routed
    assert_equal ["ollama/llama3"], routed.fallback_keys
    assert_equal "openai/gpt-5", routed.primary_key
  end

  def test_registry_without_fallback_returns_bare_provider
    config = Rubik::Config.new(root_dir: Dir.mktmpdir, home_dir: Dir.mktmpdir)
    registry = Rubik::LLM::Registry.new(config)

    routed = registry.get_for({ "provider" => "openai", "name" => "gpt-5" })
    refute_instance_of Rubik::LLM::FailoverProvider, routed
  end

  def test_registry_dedupes_self_fallback
    config = Rubik::Config.new(root_dir: Dir.mktmpdir, home_dir: Dir.mktmpdir)
    config.set("llm.fallback", ["openai/gpt-5"])
    registry = Rubik::LLM::Registry.new(config)

    routed = registry.get_for({ "provider" => "openai", "name" => "gpt-5" })
    refute_instance_of Rubik::LLM::FailoverProvider, routed,
                       "a fallback equal to the primary must be deduped to a single attempt"
  end

  def test_registry_dedupes_duplicate_fallback_entries
    config = Rubik::Config.new(root_dir: Dir.mktmpdir, home_dir: Dir.mktmpdir)
    config.set("llm.fallback", ["ollama/llama3", "ollama/llama3", "openai/gpt-4"])
    registry = Rubik::LLM::Registry.new(config)

    routed = registry.get_for({ "provider" => "openai", "name" => "gpt-5" })
    assert_equal ["ollama/llama3", "openai/gpt-4"], routed.fallback_keys
  end

  def test_registry_warns_and_drops_unknown_fallback_entries
    config = Rubik::Config.new(root_dir: Dir.mktmpdir, home_dir: Dir.mktmpdir)
    config.set("llm.fallback", ["nope-provider/some-model", "also-bad", "/no-provider"])
    registry = Rubik::LLM::Registry.new(config)

    warnings = []
    routed = nil
    Rubik::Log.stub(:warn, ->(channel, msg) { warnings << [channel, msg] }) do
      routed = registry.get_for({ "provider" => "openai", "name" => "gpt-5" })
    end

    refute_instance_of Rubik::LLM::FailoverProvider, routed
    assert_equal 3, warnings.size
    assert(warnings.all? { |channel, _msg| channel == :llm })
    assert(warnings.any? { |_channel, msg| msg.include?("nope-provider/some-model") })
    assert(warnings.any? { |_channel, msg| msg.include?("also-bad") })
    assert(warnings.any? { |_channel, msg| msg.include?("/no-provider") && msg.include?("malformed") })
  end

  # Issue #917: the switch log must not claim the next attempt will run
  # when its breaker is open and it will be skipped.
  def test_switch_log_does_not_claim_open_breaker_fallback_will_run
    decorator, _primary, fallback, breaker = build(:transient, :ok, threshold: 1)
    breaker.record_failure("fallback")

    warnings = []
    error = nil
    Rubik::Log.stub(:warn, ->(channel, msg) { warnings << [channel, msg] }) do
      error = assert_raises(Rubik::LLM::ClientError) do
        decorator.complete([{ role: "user", content: "hi" }])
      end
    end

    assert_equal "boom", error.message
    assert_equal 0, fallback.calls
    switch_lines = warnings.map(&:last).select { |msg| msg.include?("failed transiently") }
    assert_equal 1, switch_lines.size
    assert_includes switch_lines.first, "following attempt in chain: 'fallback' (skipped if its circuit is open)"
    refute_includes switch_lines.first, "next in chain"
  end

  def test_breaker_rebuilt_after_load_from_config
    config = Rubik::Config.new(root_dir: Dir.mktmpdir, home_dir: Dir.mktmpdir)
    config.set("llm.breaker.threshold", 3)
    registry = Rubik::LLM::Registry.new(config)
    first = registry.circuit_breaker
    assert_equal 3, first.threshold

    reloaded = Rubik::Config.new(root_dir: Dir.mktmpdir, home_dir: Dir.mktmpdir)
    reloaded.set("llm.breaker.threshold", 7)
    registry.load_from_config(reloaded)

    refute_same first, registry.circuit_breaker
    assert_equal 7, registry.circuit_breaker.threshold
  end

  # Breaker doubles that hide the capability must still get the failure signal (#1008).
  class CapabilityHiddenBreaker
    attr_reader :events

    def initialize
      @events = []
    end

    def open?(_key) = false
    def record_success(key) = @events << [:success, key]
    def record_failure(key) = @events << [:failure, key]
    def record_permanent_failure(key) = @events << [:permanent, key]

    def respond_to?(name, ...)
      return false if name == :record_permanent_failure

      super
    end
  end

  def test_permanent_failure_is_recorded_without_capability_probe
    breaker = CapabilityHiddenBreaker.new
    decorator = Rubik::LLM::FailoverProvider.new(
      primary: FakeProvider.new(:transient), primary_key: "primary",
      fallbacks: [["fallback", FakeProvider.new(:nontransient_stdlib)]], circuit_breaker: breaker
    )

    assert_raises(ArgumentError) { decorator.complete([{ role: "user", content: "hi" }]) }
    assert_includes breaker.events, [:permanent, "fallback"]
  end

  # Issue #1382: a consumer chunk callback error (#587) is not a provider
  # failure -- during a half-open trial it must release the slot without
  # reopening the circuit for a full cooldown.
  def test_stream_callback_error_during_half_open_trial_does_not_reopen
    now = 1_000.0
    decorator, _primary, fallback, breaker = build(:callback_error, threshold: 1, cooldown_seconds: 10, clock: -> { now })
    breaker.record_failure("primary")
    failed_at = now
    now += 11

    assert_raises(Rubik::LLM::StreamCallbackError) do
      decorator.stream_chat([{ role: "user", content: "hi" }]) { |_chunk| raise "consumer blew up" }
    end

    stat = breaker.stats["primary"]
    assert_equal :half_open, stat[:state], "consumer fault must not reopen the circuit"
    refute stat[:trial_in_flight], "the claimed trial must be released"
    assert_equal 0, stat[:count], "the consumer fault is not counted against the provider"
    assert_equal failed_at, stat[:last_failure_at], "cooldown anchor is unchanged"
    assert_equal 0, fallback.calls, "consumer fault never fails over"

    refute breaker.open?("primary"), "the next open? claims a fresh trial immediately"
    assert breaker.stats["primary"][:trial_in_flight]
  end

  # BaseProvider#complete routes through stream_chat, so a callback fault can
  # surface here too; the complete path must skip provider attribution as well.
  def test_complete_callback_error_during_half_open_trial_does_not_reopen
    now = 1_000.0
    decorator, _primary, fallback, breaker = build(:callback_error, threshold: 1, cooldown_seconds: 10, clock: -> { now })
    breaker.record_failure("primary")
    now += 11

    assert_raises(Rubik::LLM::StreamCallbackError) do
      decorator.complete([{ role: "user", content: "hi" }])
    end

    stat = breaker.stats["primary"]
    assert_equal :half_open, stat[:state]
    refute stat[:trial_in_flight]
    assert_equal 0, stat[:count]
    assert_equal 0, fallback.calls
    refute breaker.open?("primary"), "a fresh trial is available immediately"
  end

  # Interrupt is not a StandardError: without an ensure release it wedges the
  # half-open trial for a full cooldown.
  def test_interrupt_during_half_open_trial_releases_slot_immediately
    now = 1_000.0
    decorator, primary, fallback, breaker = build(:interrupt_once, threshold: 1, cooldown_seconds: 10, clock: -> { now })
    breaker.record_failure("primary")
    now += 11

    assert_raises(Interrupt) do
      decorator.stream_chat([{ role: "user", content: "hi" }]) { |_chunk| nil }
    end

    stat = breaker.stats["primary"]
    assert_equal :half_open, stat[:state]
    refute stat[:trial_in_flight]
    assert_equal 0, stat[:count]
    assert_equal 0, fallback.calls

    chunks = []
    decorator.stream_chat([{ role: "user", content: "hi" }]) { |chunk| chunks << chunk }
    assert_equal "ok", chunks.map(&:text_delta).compact.join, "the next caller is allowed through with no time advance"
    assert_equal 2, primary.calls
    assert_nil breaker.stats["primary"], "trial success closes the circuit"
  end

  def test_complete_interrupt_during_half_open_trial_releases_slot_immediately
    now = 1_000.0
    decorator, primary, _fallback, breaker = build(:interrupt_once, threshold: 1, cooldown_seconds: 10, clock: -> { now })
    breaker.record_failure("primary")
    now += 11

    assert_raises(Interrupt) { decorator.complete([{ role: "user", content: "hi" }]) }
    assert_equal :half_open, breaker.stats["primary"][:state]
    refute breaker.stats["primary"][:trial_in_flight]

    assert_equal "ok", decorator.complete([{ role: "user", content: "hi" }]).text
    assert_equal 2, primary.calls
    assert_nil breaker.stats["primary"]
  end

  # Issue #1382/#587: a consumer raise while draining a plain Enumerator must
  # be wrapped as StreamCallbackError, never attributed as a provider failure.
  def test_drain_consumer_error_during_half_open_trial_does_not_reopen
    now = 1_000.0
    decorator, primary, fallback, breaker = build(:enumerator, threshold: 1, cooldown_seconds: 10, clock: -> { now })
    breaker.record_failure("primary")
    failed_at = now
    now += 11

    error = assert_raises(Rubik::LLM::StreamCallbackError) do
      decorator.stream_chat([{ role: "user", content: "hi" }]) do |chunk|
        raise "consumer blew up" if chunk.text_delta == "partial"
      end
    end
    assert_includes error.message, "consumer blew up"

    stat = breaker.stats["primary"]
    assert_equal :half_open, stat[:state]
    refute stat[:trial_in_flight]
    assert_equal 0, stat[:count]
    assert_equal failed_at, stat[:last_failure_at]
    assert_equal 1, primary.calls
    assert_equal 0, fallback.calls, "a consumer fault never fails over"

    refute breaker.open?("primary"), "the next caller claims a fresh trial immediately"
  end

  def test_drain_consumer_error_in_closed_state_leaves_count_unchanged
    decorator, _primary, fallback, breaker = build(:enumerator, threshold: 3)
    breaker.record_failure("primary")

    assert_raises(Rubik::LLM::StreamCallbackError) do
      decorator.stream_chat([{ role: "user", content: "hi" }]) { |_chunk| raise "consumer blew up" }
    end

    stat = breaker.stats["primary"]
    assert_equal :closed, stat[:state]
    assert_equal 1, stat[:count], "the consumer fault is not counted against the provider"
    assert_equal 0, fallback.calls
    refute breaker.open?("primary")
  end

  # Provider errors raised by the Enumerator's own iteration must keep their
  # class (only block.call in the drain is wrapped).
  def test_drain_provider_error_keeps_its_class
    decorator, _primary, fallback, breaker = build(:enumerator_provider_error, threshold: 3)
    chunks = []

    error = assert_raises(Rubik::LLM::ClientError) do
      decorator.stream_chat([{ role: "user", content: "hi" }]) { |chunk| chunks << chunk }
    end
    assert_equal "provider cut", error.message
    refute error.is_a?(Rubik::LLM::StreamCallbackError)
    assert_equal ["partial"], chunks.map(&:text_delta)
    assert_equal 0, fallback.calls, "no failover after a chunk was delivered"
    assert_equal 1, breaker.stats["primary"][:count]
  end

  # #1008 regression pins: genuine provider failures during the trial still
  # reopen immediately for a fresh cooldown.
  def test_transient_failure_during_half_open_trial_reopens
    now = 1_000.0
    decorator, _primary, fallback, breaker = build(:transient, threshold: 1, cooldown_seconds: 10, clock: -> { now })
    breaker.record_failure("primary")
    now += 11

    assert_equal "ok", decorator.complete([{ role: "user", content: "hi" }]).text, "fails over to the fallback"
    stat = breaker.stats["primary"]
    assert_equal :open, stat[:state]
    assert_equal 1, stat[:count]
    assert_equal now, stat[:last_failure_at], "cooldown restarts from the failed trial"
    assert breaker.open?("primary")

    now += 10
    assert breaker.open?("primary"), "the failed trial must not shorten the fresh cooldown"
    now += 1
    refute breaker.open?("primary"), "a new trial is granted after the fresh cooldown"
    assert_equal 1, fallback.calls
  end

  def test_permanent_failure_during_half_open_trial_reopens
    now = 1_000.0
    decorator, _primary, fallback, breaker = build(:permanent, threshold: 1, cooldown_seconds: 10, clock: -> { now })
    breaker.record_failure("primary")
    now += 11

    assert_raises(Rubik::LLM::ClientError) { decorator.complete([{ role: "user", content: "hi" }]) }
    stat = breaker.stats["primary"]
    assert_equal :open, stat[:state]
    assert_equal 1, stat[:count]
    assert_equal now, stat[:last_failure_at]
    assert breaker.open?("primary")
    assert_equal 0, fallback.calls, "permanent primary error never fails over"
  end
end
