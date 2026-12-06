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
end
