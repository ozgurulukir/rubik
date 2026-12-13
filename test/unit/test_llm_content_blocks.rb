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
    assert_equal({ "type" => "document", "source" => { "type" => "text", "data" => "attached notes" } }, blocks[2])
  end

  def test_conversation_rows_preserve_and_escape_block_arrays
    row = Rubik::Prompt::ConversationRows.sanitize_dialogue_turn(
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
end
