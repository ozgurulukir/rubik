# frozen_string_literal: true

require_relative "../test_helper"
require "open3"
require "rbconfig"
require "rubik/llm/formatter"
require "rubik/text/message_shapes"

# Issue #950: the pure message-shape helpers moved from BaseFormatter to
# MessageShapes; the BaseFormatter class methods delegate, so both
# spellings must behave identically on junk shapes.
class TestLLMMessageShapes < Minitest::Test
  Shapes = Rubik::Text::MessageShapes
  Base = Rubik::LLM::BaseFormatter

  def test_history_rows_handles_nil_hash_array_and_enumerable_histories
    row = { role: "user", content: "hi" }
    rows = [row, { role: "assistant", content: "yo" }]

    assert_equal [], Shapes.history_rows(nil)
    assert_equal [], Base.history_rows(nil)
    assert_equal [row], Shapes.history_rows(row)
    assert_equal [row], Base.history_rows(row)
    assert_equal rows, Shapes.history_rows(rows)
    assert_equal rows, Base.history_rows(rows)
    # A fresh enumerator per call: each one is consumed exactly once.
    assert_equal rows, Shapes.history_rows(rows.each)
    assert_equal rows, Base.history_rows(rows.each)
    assert_equal [], Shapes.history_rows("junk")
    assert_equal [], Base.history_rows(42)
  end

  def test_valid_tool_calls_drops_non_array_values_and_non_hash_entries
    valid = { "id" => "c1", "tool" => "read_file", "args" => {} }

    assert_equal [], Shapes.valid_tool_calls("junk")
    assert_equal [], Shapes.valid_tool_calls(valid)
    assert_equal [], Shapes.valid_tool_calls(nil)
    assert_equal [valid], Shapes.valid_tool_calls(["junk", nil, valid])
    assert_equal [valid], Base.valid_tool_calls(["junk", nil, valid])
    assert_equal [], Base.valid_tool_calls("junk")
  end

  # Issue #969: history validity additionally requires a non-blank
  # id/tool/name — malformed-inside shells ([{}], args-only) drop, while
  # the wire funnel keeps them (Ollama function.name entries and stream
  # continuations carry no top-level id/tool/name yet).
  def test_history_tool_calls_drops_malformed_inside_entries
    id_only = { "id" => "c1" }
    tool_only = { tool: "calc", args: {} }
    name_only = { "name" => "calc" }
    wire_shaped = { "function" => { "name" => "calc", "arguments" => "{}" } }

    assert_equal [id_only], Shapes.history_tool_calls([id_only])
    assert_equal [tool_only], Shapes.history_tool_calls([tool_only])
    assert_equal [name_only], Shapes.history_tool_calls([name_only])
    assert_equal [id_only], Shapes.history_tool_calls([42, {}, { "args" => {} }, id_only])
    assert_equal [id_only], Base.history_tool_calls([id_only])

    # Issue #975: tool_call_id/call_id are identity spellings too —
    # extract_call_id (formatter + sanitizer dedupe + seeded-seen)
    # already resolves them, so a tool_call_id-only entry counts as
    # tool-bearing exactly like an id-only entry (any-of predicate).
    # Blank identity spellings still drop.
    tool_call_id_only = { "tool_call_id" => "c1", "args" => {} }
    call_id_only = { call_id: "c2", args: {} }
    assert_equal [tool_call_id_only], Shapes.history_tool_calls([tool_call_id_only])
    assert_equal [call_id_only], Shapes.history_tool_calls([call_id_only])
    assert_equal [], Shapes.history_tool_calls([{ "tool_call_id" => "  ", "args" => {} }])
    assert_equal [], Shapes.history_tool_calls([{ "call_id" => nil, "args" => {} }])

    assert_equal [], Shapes.history_tool_calls([{}])
    assert_equal [], Shapes.history_tool_calls([{ "id" => "  ", "tool" => nil, "name" => "" }])
    assert_equal [], Shapes.history_tool_calls("junk")
    assert_equal [], Shapes.history_tool_calls(nil)

    # Wire/history separation pin: the same entry is a valid wire call
    # but not a history call.
    assert_equal [wire_shaped], Shapes.valid_tool_calls([wire_shaped])
    assert_equal [], Shapes.history_tool_calls([wire_shaped])
  end

  def test_tool_definitions_drops_non_hash_entries_and_tolerates_singles
    tool = { name: "calc" }

    capture_io do
      assert_equal [], Shapes.tool_definitions(nil)
      assert_equal [tool], Shapes.tool_definitions(tool)
      assert_equal [tool], Shapes.tool_definitions(["junk", nil, tool])
      assert_equal [], Shapes.tool_definitions("junk")
      assert_equal [tool], Base.tool_definitions(["junk", nil, tool])
      assert_equal [], Base.tool_definitions("junk")
    end
  end

  def test_reasoning_helpers_match_base_formatter_delegations_on_junk_shapes
    thinking = { "type" => "thinking", "signature" => "sig" }
    reasoning = { "type" => "reasoning", "id" => "r1" }
    blocks = [thinking, reasoning, "junk", nil, { "type" => "thinking" }]

    assert_equal [thinking], Shapes.valid_reasoning_blocks(blocks)
    assert_equal [thinking], Base.valid_reasoning_blocks(blocks)
    assert_equal [], Shapes.valid_reasoning_blocks("junk")
    assert_equal [thinking, reasoning], Shapes.restorable_reasoning_blocks(blocks)
    assert_equal [thinking, reasoning], Base.restorable_reasoning_blocks(blocks)
    assert Shapes.valid_reasoning_block?(thinking)
    refute Shapes.valid_reasoning_block?({ "type" => "thinking", "signature" => "" })
    assert Shapes.valid_responses_reasoning_block?(reasoning)
    refute Shapes.valid_responses_reasoning_block?(thinking)
    assert_equal Base.valid_responses_reasoning_block?(reasoning), Shapes.valid_responses_reasoning_block?(reasoning)
  end

  # Issue #955: the standalone-load property is codified — in a fresh
  # process each light consumer loads without BaseFormatter and the
  # body exercises the constants its requires provide, so a dropped
  # or broken require fails here: MessageShapes.tool_definitions
  # reaches Rubik::Log, and MessageSanitizer's normalize and
  # rejection_detail reach Platform, ConversationRows, ContentBlocks,
  # MessageShapes, ToolCallId, and Security::Redactor. (Log.warn inside
  # MessageSanitizer's own merge-failure rescue is not exercised here.)
  def test_message_sanitizer_loads_standalone_without_base_formatter
    assert_standalone_loads("rubik/text/message_sanitizer", <<~RUBY)
      rows = Rubik::Text::MessageSanitizer.normalize([42, { "role" => "assistant", "content" => "hi", "tool_calls" => [42] }])
      abort "unexpected rows: \#{rows.inspect}" unless rows == [{ "role" => "assistant", "content" => "hi" }]
      pair = [{ "role" => "assistant", "content" => "hi", "tool_calls" => [{ "id" => "c1", "tool" => "read_file", "args" => {} }] },
              { "role" => "tool", "content" => "ok", "tool_call_id" => "c1" }]
      normalized = Rubik::Text::MessageSanitizer.normalize(pair)
      abort "unexpected pair: \#{normalized.inspect}" unless normalized == pair
      detail = Rubik::Text::MessageSanitizer.rejection_detail("password=hunter2secret")
      abort "unexpected detail: \#{detail.inspect}" unless detail == "MessageSanitizer: dropping non-hash message (class=String) \\"password=***MASKED***\\""
    RUBY
  end

  def test_message_sanitizer_llm_shim_compatibility
    assert_standalone_loads("rubik/llm/message_sanitizer", <<~RUBY)
      abort "shim mismatch" unless Rubik::LLM::MessageSanitizer.equal?(Rubik::Text::MessageSanitizer)
      rows = Rubik::LLM::MessageSanitizer.normalize([{ "role" => "user", "content" => "a" }, { "role" => "user", "content" => "b" }])
      abort "unexpected rows: \#{rows.inspect}" unless rows == [{ "role" => "user", "content" => "a\\n\\nb" }]
    RUBY
  end

  def test_history_window_loads_standalone_and_llm_shim_compatibility
    assert_standalone_loads("rubik/text/history_window", <<~RUBY)
      history = [{ role: "assistant", content: "old" }, { role: "user", content: "hi" }]
      trimmed = Rubik::Text::HistoryWindow.trim_history_to_budget(history, ceiling: 1000)
      abort "unexpected trimmed: \#{trimmed.inspect}" unless trimmed == [{ role: "user", content: "hi" }]
    RUBY

    assert_standalone_loads("rubik/llm/history_window", <<~RUBY)
      abort "shim mismatch" unless Rubik::LLM::HistoryWindow.equal?(Rubik::Text::HistoryWindow)
      abort "const mismatch" unless Rubik::LLM::HistoryWindow::DEFAULT_MAX_CONVERSATION_ENTRIES == 40
    RUBY
  end

  def test_message_shapes_loads_standalone_without_base_formatter
    assert_standalone_loads("rubik/text/message_shapes", <<~RUBY)
      calls = Rubik::Text::MessageShapes.valid_tool_calls([42, { "id" => "c1" }])
      abort "unexpected calls: \#{calls.inspect}" unless calls == [{ "id" => "c1" }]
      history = Rubik::Text::MessageShapes.history_tool_calls([{}, { "id" => "c1" }])
      abort "unexpected history calls: \#{history.inspect}" unless history == [{ "id" => "c1" }]
      defs = Rubik::Text::MessageShapes.tool_definitions(["junk"])
      abort "unexpected defs: \#{defs.inspect}" unless defs == []
    RUBY
  end

  def test_conversation_rows_loads_standalone_without_base_formatter
    assert_standalone_loads("rubik/text/conversation_rows", <<~RUBY)
      row = Rubik::Text::ConversationRows.sanitize_dialogue_turn({ role: "assistant", content: "hi", tool_calls: [42] })
      abort "unexpected row: \#{row.inspect}" unless row == { role: "assistant", content: "hi" }
    RUBY
  end

  private

  def assert_standalone_loads(feature, body)
    script = <<~RUBY
      require "#{feature}"
      abort "BaseFormatter must stay undefined" if defined?(Rubik::LLM::BaseFormatter)
      #{body}
    RUBY
    _out, err, status = Open3.capture3(RbConfig.ruby, "-Ilib", "-e", script, chdir: File.expand_path("../..", __dir__))

    assert status.success?, "#{feature} is not loadable standalone: #{err}"
  end
end
