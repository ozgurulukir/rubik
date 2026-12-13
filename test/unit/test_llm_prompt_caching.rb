# frozen_string_literal: true

require_relative "../test_helper"

# Issue #810 item 5: prompt-cache breakpoints. Anthropic emits `cache_control`
# on the stable prefix (system + tools) and the newest turn when caching is on;
# providers without support never emit the field, and "off" disables cleanly.
class TestLLMPromptCaching < Minitest::Test
  TOOLS = [{ name: "read_file", description: "read a file", input_schema: { type: "object" } }].freeze

  def anthropic
    Rubik::LLM::AnthropicProvider.new(model: "claude-sonnet-5-5")
  end

  def build(opts = {})
    anthropic.send(:build_payload, "claude-sonnet-5-5", [{ role: "user", content: "hello" }],
                   "SYSTEM PROMPT", opts.merge(tools: TOOLS), stream: false)
  end

  def test_auto_emits_breakpoints_on_system_tools_and_newest_turn
    payload = build

    # System becomes a content-block array carrying a breakpoint.
    assert_kind_of Array, payload[:system]
    assert_equal({ type: "ephemeral" }, payload[:system].first[:cache_control])
    # The last tool carries the breakpoint (Anthropic's documented position).
    assert_equal({ type: "ephemeral" }, payload[:tools].last[:cache_control])
    # The newest message's last block carries the incremental breakpoint.
    last_block = payload[:messages].last["content"].last
    assert_equal({ "type" => "ephemeral" }, last_block["cache_control"])
  end

  def test_off_omits_every_breakpoint_and_keeps_the_bare_system_string
    payload = build(prompt_caching: false)

    assert_equal "SYSTEM PROMPT", payload[:system], "off keeps the byte-identical bare string"
    refute_includes JSON.generate(payload), "cache_control",
                    "no breakpoint may be emitted when caching is off"
  end

  def test_anthropic_declares_support
    assert anthropic.supports_prompt_caching?
  end

  def test_openai_provider_does_not_declare_support_and_emits_nothing
    provider = Rubik::LLM::OpenAICompatibleProvider.new(name: "openai", model: "gpt-4o")
    refute provider.supports_prompt_caching?, "OpenAI has no cache_control field to emit"

    formatted = provider.send(:format_messages, [{ role: "user", content: "hi" }])
    payload = provider.send(:build_payload, "gpt-4o", formatted, { tools: TOOLS })
    refute_includes JSON.generate(payload), "cache_control"
  end

  def test_config_default_is_auto
    home_dir = Dir.mktmpdir("rubik_pc_home")
    config = Rubik::Config.new(root_dir: Dir.mktmpdir("rubik_pc"), home_dir: home_dir)
    assert_equal "auto", config.fetch("llm.prompt_caching")
  ensure
    remove_temp_dir(config.root_dir) if config&.root_dir
    remove_temp_dir(home_dir) if home_dir
  end

  # ------------------------------------------------------------------
  # Issue #827 item 1: a gateway/proxy that does not implement Anthropic's
  # `cache_control` field rejects the whole request with a 4xx naming the
  # field. The provider falls back ONCE without the breakpoints instead of
  # losing the turn; unrelated 4xxs and transient errors keep failing loud.
  # ------------------------------------------------------------------

  CACHE_REJECTION_400 = "HTTP Request failed with code 400: " \
                        '{"type":"error","error":{"type":"invalid_request_error",' \
                        '"message":"extra_forbidden: cache_control"}}'

  def test_complete_falls_back_once_without_cache_control_on_rejection
    calls = []
    impl = lambda do |_endpoint, payload:, **_kw|
      calls << payload
      raise Rubik::LLM::ClientError, CACHE_REJECTION_400 if calls.size == 1

      { "content" => [{ "type" => "text", "text" => "ok" }], "usage" => {} }
    end

    response = Rubik::LLM::HTTPClient.stub :post_json, impl do
      anthropic.complete([{ role: "user", content: "hello" }],
                         api_key: "k", endpoint: "https://gateway.example/v1/messages")
    end

    assert_equal 2, calls.size, "exactly one fallback attempt after the rejected request"
    assert_includes JSON.generate(calls.first), "cache_control", "the first attempt keeps caching on"
    refute_includes JSON.generate(calls.last), "cache_control", "the fallback drops every breakpoint"
    assert_equal "ok", response.text
  end

  def test_complete_does_not_fallback_on_an_unrelated_4xx
    calls = 0
    impl = lambda do |_endpoint, **_kw|
      calls += 1
      raise Rubik::LLM::ClientError, 'HTTP Request failed with code 400: {"error":"model not found"}'
    end

    assert_raises(Rubik::LLM::ClientError) do
      Rubik::LLM::HTTPClient.stub :post_json, impl do
        anthropic.complete([{ role: "user", content: "hello" }], api_key: "k")
      end
    end
    assert_equal 1, calls, "an unrelated 4xx must not consume the fallback"
  end

  def test_complete_does_not_fallback_on_a_transient_error_mentioning_cache_control
    calls = 0
    impl = lambda do |_endpoint, **_kw|
      calls += 1
      raise Rubik::LLM::ClientError.new("HTTP Request failed with code 503: upstream cache_control hiccup", transient: true)
    end

    assert_raises(Rubik::LLM::ClientError) do
      Rubik::LLM::HTTPClient.stub :post_json, impl do
        anthropic.complete([{ role: "user", content: "hello" }], api_key: "k")
      end
    end
    assert_equal 1, calls, "transient errors ride the transport retry budget, not the payload fallback"
  end

  def test_stream_chat_falls_back_once_without_cache_control_on_rejection
    calls = []
    stop = Class.new(StandardError)
    impl = lambda do |_endpoint, payload:, **_kw|
      calls << payload
      raise Rubik::LLM::ClientError, CACHE_REJECTION_400 if calls.size == 1

      raise stop, "second attempt reached"
    end

    assert_raises(stop) do
      Rubik::LLM::HTTPClient.stub :post_stream_json, impl do
        anthropic.stream_chat([{ role: "user", content: "hello" }], api_key: "k") { |_chunk| nil }
      end
    end

    assert_equal 2, calls.size, "the stream re-opens once without the breakpoints"
    assert_includes JSON.generate(calls.first), "cache_control"
    refute_includes JSON.generate(calls.last), "cache_control", "the fallback stream payload drops every breakpoint"
  end

  # Issue #882: an endpoint that keeps naming `cache_control` in a 4xx even
  # for the cache-free fallback payload must not loop forever. Both paths
  # make exactly two requests (original + one fallback), then re-raise.
  def test_complete_raises_after_one_fallback_when_rejection_persists
    calls = []
    impl = lambda do |_endpoint, payload:, **_kw|
      calls << payload
      raise Rubik::LLM::ClientError, CACHE_REJECTION_400
    end

    assert_raises(Rubik::LLM::ClientError) do
      Rubik::LLM::HTTPClient.stub :post_json, impl do
        anthropic.complete([{ role: "user", content: "hello" }], api_key: "k")
      end
    end

    assert_equal 2, calls.size, "exactly one fallback attempt, then the rejection propagates"
    assert_includes JSON.generate(calls.first), "cache_control"
    refute_includes JSON.generate(calls.last), "cache_control", "the fallback payload drops every breakpoint"
  end

  def test_stream_chat_raises_after_one_fallback_when_rejection_persists
    calls = []
    impl = lambda do |_endpoint, payload:, **_kw|
      calls << payload
      raise Rubik::LLM::ClientError, CACHE_REJECTION_400
    end

    assert_raises(Rubik::LLM::ClientError) do
      Rubik::LLM::HTTPClient.stub :post_stream_json, impl do
        anthropic.stream_chat([{ role: "user", content: "hello" }], api_key: "k") { |_chunk| nil }
      end
    end

    assert_equal 2, calls.size, "exactly one fallback attempt, then the rejection propagates"
    assert_includes JSON.generate(calls.first), "cache_control"
    refute_includes JSON.generate(calls.last), "cache_control", "the fallback stream payload drops every breakpoint"
  end

  def test_complete_does_not_fallback_when_caching_was_already_off
    calls = 0
    impl = lambda do |_endpoint, **_kw|
      calls += 1
      raise Rubik::LLM::ClientError, CACHE_REJECTION_400
    end

    assert_raises(Rubik::LLM::ClientError) do
      Rubik::LLM::HTTPClient.stub :post_json, impl do
        anthropic.complete([{ role: "user", content: "hello" }], api_key: "k", prompt_caching: false)
      end
    end
    assert_equal 1, calls, "a cache-free payload has no breakpoint to drop, so no retry is spent"
  end

  def test_stream_chat_does_not_fallback_when_caching_was_already_off
    calls = 0
    impl = lambda do |_endpoint, **_kw|
      calls += 1
      raise Rubik::LLM::ClientError, CACHE_REJECTION_400
    end

    assert_raises(Rubik::LLM::ClientError) do
      Rubik::LLM::HTTPClient.stub :post_stream_json, impl do
        anthropic.stream_chat([{ role: "user", content: "hello" }], api_key: "k", prompt_caching: false) { |_chunk| nil }
      end
    end
    assert_equal 1, calls, "a cache-free stream payload has no breakpoint to drop, so no retry is spent"
  end
end
