# frozen_string_literal: true

require_relative "../test_helper"

# Issue #889 commit 1: content blocks (String or typed block Array) survive
# sanitizing/merging and translate per dialect at the formatter edge.
class TestLLMContentBlocks < Minitest::Test
  IMAGE_BLOCKS = [
    { "type" => "text", "text" => "look" },
    { "type" => "image", "url" => "https://example.com/cat.png" },
    { "type" => "document", "text" => "attached notes" }
  ].freeze

  def test_sanitizer_merge_preserves_blocks_unchanged
    messages = [
      { role: "user", content: [{ "type" => "text", "text" => "first" }] },
      { role: "user", content: IMAGE_BLOCKS }
    ]
    normalized = Rubik::LLM::MessageSanitizer.normalize(messages)

    assert_equal 1, normalized.size
    content = normalized.first[:content] || normalized.first["content"]
    assert_kind_of Array, content, "merged block content must stay an Array, never a to_s inspect string"
    assert_equal({ "type" => "text", "text" => "first" }, content[0])
    assert_equal IMAGE_BLOCKS, content[1..]
  end

  def test_openai_formatter_translates_blocks
    formatted = Rubik::LLM::OpenAIFormatter.new.format_messages([{ role: "user", content: IMAGE_BLOCKS }])
    blocks = formatted.first["content"]

    assert_equal({ "type" => "text", "text" => "look" }, blocks[0])
    assert_equal({ "type" => "image_url", "image_url" => { "url" => "https://example.com/cat.png" } }, blocks[1])
    assert_equal({ "type" => "text", "text" => "attached notes" }, blocks[2])
  end

  def test_anthropic_formatter_translates_blocks
    formatted = Rubik::LLM::AnthropicFormatter.new.format_messages([{ role: "user", content: IMAGE_BLOCKS }])
    blocks = formatted.first["content"]

    assert_equal({ "type" => "image", "source" => { "type" => "url", "url" => "https://example.com/cat.png" } }, blocks[1])
    assert_equal({ "type" => "document", "source" => { "type" => "text", "media_type" => "text/plain", "data" => "attached notes" } }, blocks[2])
  end

  def test_conversation_rows_preserve_and_escape_block_arrays
    row = Rubik::Text::ConversationRows.sanitize_dialogue_turn(
      { role: "user", content: [{ "type" => "text", "text" => "a <b> tag" }, { "type" => "image", "url" => "u" }] }
    )

    assert_kind_of Array, row[:content]
    assert_equal "a &lt;b&gt; tag", row[:content][0]["text"]
    assert_equal({ "type" => "image", "url" => "u" }, row[:content][1])
  end

  def test_empty_array_assistant_row_is_a_shell
    formatted = Rubik::LLM::OpenAIFormatter.new.format_messages([{ role: "assistant", content: [] }])
    assert_empty formatted
  end

  # Issue #889 commit 2: tool controls map per dialect, gated by profile.
  def test_openai_tool_choice_and_parallel_map_when_supported
    provider = Rubik::LLM::OpenAICompatibleProvider.new(
      name: "openai", endpoint: "https://api.openai.com/v1", model: "gpt-5", dialect: "openai"
    )
    payload = provider.send(:build_payload, "gpt-5", [], {
                              tools: [{ name: "calc", description: "d", parameters: {}, strict: true }],
                              tool_choice: { name: "calc" }, parallel_tool_calls: false
                            })

    assert_equal({ "type" => "function", "function" => { "name" => "calc" } }, payload[:tool_choice])
    assert_equal false, payload[:parallel_tool_calls]
    assert_equal true, payload[:tools].first[:function][:strict] || payload[:tools].first["function"]["strict"]
  end

  def test_tool_controls_omitted_when_profile_lacks_support
    provider = Rubik::LLM::OpenAICompatibleProvider.new(
      name: "custom", endpoint: "http://localhost:8000/v1", model: "m"
    )
    payload = provider.send(:build_payload, "m", [], { tool_choice: "required", parallel_tool_calls: true })

    refute payload.key?(:tool_choice)
    refute payload.key?(:parallel_tool_calls)
  end

  # Issue #889 commit 3: structured output mapping + capability-missing error.
  def test_openai_response_schema_maps_to_response_format
    provider = Rubik::LLM::OpenAICompatibleProvider.new(
      name: "openai", endpoint: "https://api.openai.com/v1", model: "gpt-5", dialect: "openai"
    )
    schema = { "type" => "object", "properties" => { "x" => { "type" => "integer" } } }
    payload = provider.send(:build_payload, "gpt-5", [], { response_schema: { name: "answer", schema: schema, strict: true } })

    assert_equal({ type: "json_schema", json_schema: { name: "answer", schema: schema, strict: true } }, payload[:response_format])
  end

  def test_anthropic_response_schema_maps_to_output_config
    provider = Rubik::LLM::AnthropicProvider.new(model: "claude-sonnet-4-6")
    schema = { "type" => "object" }
    payload = provider.send(:build_payload, "claude-sonnet-4-6", [{ role: "user", content: "hi" }], "",
                            { response_schema: schema }, stream: true)

    assert_equal({ type: "json_schema", schema: schema }, payload[:output_config][:format])
    assert_equal "high", payload[:output_config][:effort], "adaptive thinking effort must coexist with format"
  end

  def test_response_schema_raises_when_profile_lacks_support
    provider = Rubik::LLM::OpenAICompatibleProvider.new(
      name: "custom", endpoint: "http://localhost:8000/v1", model: "m"
    )
    error = assert_raises(Rubik::LLM::ClientError) do
      provider.send(:build_payload, "m", [], { response_schema: { "type" => "object" } })
    end

    assert_includes error.message, "Cannot use response_schema because provider 'custom' has no structured-output support"
    assert_includes error.message, "To fix, choose a provider that supports it or remove the option."
  end

  def test_anthropic_tool_choice_maps_per_dialect
    provider = Rubik::LLM::AnthropicProvider.new(model: "claude-sonnet-4-6")
    payload = provider.send(:build_payload, "claude-sonnet-4-6", [{ role: "user", content: "hi" }], "",
                            { tools: [{ name: "calc", description: "d", parameters: {} }], tool_choice: { name: "calc" } }, stream: true)

    assert_equal({ type: "tool", name: "calc" }, payload[:tool_choice])
  end

  # B1/S1/S2/S3: malformed entries never crash translate or reach the wire;
  # Strings wrap as text, unknown types and blank-payload blocks drop.
  def test_translate_normalizes_malformed_entries_for_both_dialects
    content = [
      123, nil, "plain",
      { "type" => "text", "text" => "hi" },
      { type: :image, url: "https://example.com/cat.png" },
      { type: :text, text: "sym" },
      { "type" => "mystery", "x" => 1 },
      { "type" => "image" },
      { "type" => "image", "url" => "  " },
      { "type" => "document" }
    ]

    openai = Rubik::Text::ContentBlocks.translate(content, :openai)
    assert_equal [
      { "type" => "text", "text" => "plain" },
      { "type" => "text", "text" => "hi" },
      { "type" => "image_url", "image_url" => { "url" => "https://example.com/cat.png" } },
      { "type" => "text", "text" => "sym" }
    ], openai

    anthropic = Rubik::Text::ContentBlocks.translate(content, :anthropic)
    assert_equal [
      { "type" => "text", "text" => "plain" },
      { "type" => "text", "text" => "hi" },
      { "type" => "image", "source" => { "type" => "url", "url" => "https://example.com/cat.png" } },
      { "type" => "text", "text" => "sym" }
    ], anthropic
  end

  # B3/S4: base64 data paths — OpenAI document file_data is a data URI
  # (unless already one); Anthropic uses base64 sources.
  def test_base64_image_and_document_data_paths_both_dialects
    image_data = [{ "type" => "image", "data" => "AAA", "media_type" => "image/jpeg" }]
    assert_equal "data:image/jpeg;base64,AAA",
                 Rubik::Text::ContentBlocks.translate(image_data, :openai).first.dig("image_url", "url")
    assert_equal({ "type" => "image", "source" => { "type" => "base64", "media_type" => "image/jpeg", "data" => "AAA" } },
                 Rubik::Text::ContentBlocks.translate(image_data, :anthropic).first)

    already_uri = [{ "type" => "image", "data" => "data:image/png;base64,AAA" }]
    assert_equal "data:image/png;base64,AAA",
                 Rubik::Text::ContentBlocks.translate(already_uri, :openai).first.dig("image_url", "url")

    doc_data = [{ "type" => "document", "data" => "BBB" }]
    assert_equal "data:application/pdf;base64,BBB",
                 Rubik::Text::ContentBlocks.translate(doc_data, :openai).first.dig("file", "file_data")
    assert_equal({ "type" => "document", "source" => { "type" => "base64", "media_type" => "application/pdf", "data" => "BBB" } },
                 Rubik::Text::ContentBlocks.translate(doc_data, :anthropic).first)

    doc_uri = [{ "type" => "document", "data" => "data:application/pdf;base64,BBB" }]
    assert_equal "data:application/pdf;base64,BBB",
                 Rubik::Text::ContentBlocks.translate(doc_uri, :openai).first.dig("file", "file_data")
  end

  def test_ollama_formatter_is_text_only
    formatted = Rubik::LLM::OllamaFormatter.new.format_messages([{ role: "user", content: [*IMAGE_BLOCKS, "plain"] }])

    assert_equal "look\nattached notes\nplain", formatted.first["content"]
    assert_equal "look\nattached notes", Rubik::Text::ContentBlocks.translate(IMAGE_BLOCKS, :ollama)
  end

  # S11: OpenAI tool rows project to text; Anthropic keeps block translation.
  def test_openai_tool_row_uses_text_projection_anthropic_keeps_blocks
    messages = [
      { role: "assistant", content: "", tool_calls: [{ "id" => "c1", "tool" => "t", "args" => {} }] },
      { role: "tool", tool_call_id: "c1", content: IMAGE_BLOCKS }
    ]

    openai = Rubik::LLM::OpenAIFormatter.new.format_messages(messages)
    assert_equal "look\nattached notes", openai.last["content"]

    anthropic = Rubik::LLM::AnthropicFormatter.new.format_messages(messages)
    tool_result = anthropic.last["content"].first
    assert_equal "tool_result", tool_result["type"]
    assert_equal({ "type" => "image_url", "image_url" => { "url" => "https://example.com/cat.png" } },
                 Rubik::Text::ContentBlocks.translate(IMAGE_BLOCKS, :openai)[1])
    assert_equal "image", tool_result["content"][1]["type"]
  end

  def test_tool_choice_string_symbol_and_hash_forms_map
    openai = Rubik::LLM::OpenAICompatibleProvider.new(name: "openai", endpoint: "https://api.openai.com/v1", model: "gpt-5", dialect: "openai")
    tools = [{ name: "calc", description: "d", parameters: {} }]
    assert_equal "auto", openai.send(:build_payload, "gpt-5", [], { tools: tools, tool_choice: "auto" })[:tool_choice]
    assert_equal "required", openai.send(:build_payload, "gpt-5", [], { tools: tools, tool_choice: :required })[:tool_choice]
    assert_equal "none", openai.send(:build_payload, "gpt-5", [], { tools: tools, tool_choice: "none" })[:tool_choice]

    anthropic = Rubik::LLM::AnthropicProvider.new(model: "claude-sonnet-4-6")
    build = ->(choice) { anthropic.send(:build_payload, "claude-sonnet-4-6", [], "", { tools: tools, tool_choice: choice }) }
    assert_equal({ type: "any" }, build.call("any")[:tool_choice])
    assert_equal({ type: "any" }, build.call(:required)[:tool_choice])
    assert_equal({ type: "none" }, build.call("none")[:tool_choice])
    assert_equal({ type: "auto" }, build.call(:auto)[:tool_choice])
  end

  def test_tool_choice_invalid_values_raise_client_error
    openai = Rubik::LLM::OpenAICompatibleProvider.new(name: "openai", endpoint: "https://api.openai.com/v1", model: "gpt-5", dialect: "openai")
    tools = [{ name: "calc", description: "d", parameters: {} }]
    [123, ["calc"], "bogus", "any", {}, { name: "" }, { name: "  " }].each do |bad|
      error = assert_raises(Rubik::LLM::ClientError) do
        openai.send(:build_payload, "gpt-5", [], { tools: tools, tool_choice: bad })
      end
      assert_includes error.message, "Cannot use tool_choice"
      assert_includes error.message, "To fix,"
    end

    anthropic = Rubik::LLM::AnthropicProvider.new(model: "claude-sonnet-4-6")
    [123, ["calc"], "bogus", {}, { name: "" }].each do |bad|
      error = assert_raises(Rubik::LLM::ClientError) do
        anthropic.send(:build_payload, "claude-sonnet-4-6", [], "", { tools: tools, tool_choice: bad })
      end
      assert_includes error.message, "Cannot use tool_choice"
      assert_includes error.message, "To fix,"
    end
  end

  def test_tool_choice_and_parallel_omitted_without_tools_and_anthropic_parallel_never_emitted
    openai = Rubik::LLM::OpenAICompatibleProvider.new(name: "openai", endpoint: "https://api.openai.com/v1", model: "gpt-5", dialect: "openai")
    payload = openai.send(:build_payload, "gpt-5", [], { tool_choice: "required", parallel_tool_calls: true })
    refute payload.key?(:tool_choice)
    refute payload.key?(:parallel_tool_calls)

    anthropic = Rubik::LLM::AnthropicProvider.new(model: "claude-sonnet-4-6")
    tools = [{ name: "calc", description: "d", parameters: {} }]
    no_tools = anthropic.send(:build_payload, "claude-sonnet-4-6", [], "", { tool_choice: "auto" })
    refute no_tools.key?(:tool_choice)

    with_tools = anthropic.send(:build_payload, "claude-sonnet-4-6", [], "", { tools: tools, tool_choice: "auto", parallel_tool_calls: true })
    assert_equal({ type: "auto" }, with_tools[:tool_choice])
    refute with_tools.key?(:parallel_tool_calls), "Anthropic has no parallel_tool_calls equivalent"
  end

  # S8b: resolved schema must be a Hash.
  def test_response_schema_non_hash_and_wrapper_without_schema_raise
    provider = Rubik::LLM::OpenAICompatibleProvider.new(name: "openai", endpoint: "https://api.openai.com/v1", model: "gpt-5", dialect: "openai")
    ["nope", { name: "answer" }, { name: "answer", schema: "nope" }, { schema: 123 }].each do |bad|
      error = assert_raises(Rubik::LLM::ClientError) do
        provider.send(:build_payload, "gpt-5", [], { response_schema: bad })
      end
      assert_includes error.message, "Cannot use response_schema"
      assert_includes error.message, "To fix,"
    end
  end

  def test_anthropic_response_schema_raises_when_profile_lacks_support
    provider = Rubik::LLM::AnthropicProvider.new(model: "claude-sonnet-4-6", dialect: "generic")
    error = assert_raises(Rubik::LLM::ClientError) do
      provider.send(:build_payload, "claude-sonnet-4-6", [], "", { response_schema: { "type" => "object" } })
    end

    assert_includes error.message, "Cannot use response_schema because provider 'anthropic' has no structured-output support"
  end

  # S8a: Ollama always raises for response_schema, even with a
  # structured_output capability override claiming support.
  def test_ollama_response_schema_always_raises
    provider = Rubik::LLM::OllamaProvider.new
    error = assert_raises(Rubik::LLM::ClientError) do
      provider.complete([{ role: "user", content: "hi" }], response_schema: { "type" => "object" })
    end
    assert_includes error.message, "Cannot use response_schema because provider 'ollama' has no structured-output support"

    claiming = Rubik::LLM::OllamaProvider.new(capabilities: Rubik::LLM::Capabilities.new(structured_output: true))
    assert_raises(Rubik::LLM::ClientError) do
      claiming.complete([{ role: "user", content: "hi" }], response_schema: { "type" => "object" })
    end
    assert_raises(Rubik::LLM::ClientError) do
      claiming.stream_chat([{ role: "user", content: "hi" }], { response_schema: { "type" => "object" } }) { |_| }
    end
  end

  # S5: Anthropic system rows with block-array content join as text, never inspect strings.
  def test_anthropic_system_block_rows_use_text_projection
    captured = nil
    impl = lambda do |_endpoint, payload:, **_kw|
      captured = payload
      { "content" => [{ "type" => "text", "text" => "ok" }], "usage" => {} }
    end

    Rubik::LLM::HTTPClient.stub :post_json, impl do
      Rubik::LLM::AnthropicProvider.new(api_key: "k").complete(
        [
          { role: "system", content: [{ "type" => "text", "text" => "sys-a" }, { "type" => "text", "text" => "sys-b" }] },
          { role: "user", content: "hi" }
        ],
        prompt_caching: false
      )
    end

    assert_equal "sys-a\nsys-b", captured[:system]
  end

  # S7: pre-formatted passthrough tools honor top-level strict:true without
  # mutating the caller's hashes.
  def test_passthrough_tools_honor_top_level_strict
    openai_tool = { function: { name: "calc", parameters: {} }, strict: true }
    formatted = Rubik::LLM::OpenAIFormatter.new.format_tools([openai_tool]).first
    assert_equal true, formatted[:function][:strict] || formatted["function"]["strict"]
    refute openai_tool[:function].key?(:strict), "caller's function hash must not be mutated"

    anthropic_tool = { name: "calc", input_schema: { type: "object" }, strict: true }
    formatted = Rubik::LLM::AnthropicFormatter.new.format_tools([anthropic_tool]).first
    assert_equal true, formatted[:strict] || formatted["strict"]

    string_tool = { "input_schema" => { "type" => "object" }, "strict" => true }
    formatted = Rubik::LLM::AnthropicFormatter.new.format_tools([string_tool]).first
    assert_equal true, formatted["strict"]
    assert_equal({ "input_schema" => { "type" => "object" }, "strict" => true }, string_tool)
  end
end
