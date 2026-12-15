# frozen_string_literal: true

require_relative "../test_helper"
require "rubik/llm/formatter"
require "rubik/llm/message_shapes"

# Issue #950: the pure message-shape helpers moved from BaseFormatter to
# MessageShapes; the BaseFormatter class methods delegate, so both
# spellings must behave identically on junk shapes.
class TestLLMMessageShapes < Minitest::Test
  Shapes = Rubik::LLM::MessageShapes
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
end
