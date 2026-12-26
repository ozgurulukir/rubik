# frozen_string_literal: true

require_relative "../test_helper"
require "rubik/text/token_estimator"
require "rubik/llm/token_estimator"

class TestTokenEstimator < Minitest::Test
  def test_llm_shim_aliases_text_token_estimator
    assert_same Rubik::Text::TokenEstimator, Rubik::LLM::TokenEstimator
    assert_equal 3.8, Rubik::Text::TokenEstimator::CHARS_PER_TOKEN
    assert_equal Rubik::Text::TokenEstimator::CHARS_PER_TOKEN, Rubik::LLM::TokenEstimator::CHARS_PER_TOKEN
  end

  def test_estimate_text_exact_integer_math
    assert_equal 0, Rubik::Text::TokenEstimator.estimate_text(nil)
    assert_equal 0, Rubik::Text::TokenEstimator.estimate_text("")
    assert_equal 1, Rubik::Text::TokenEstimator.estimate_text("a")
    assert_equal 1, Rubik::Text::TokenEstimator.estimate_text("abc")
    assert_equal 2, Rubik::Text::TokenEstimator.estimate_text("abcd")
    assert_equal 3, Rubik::Text::TokenEstimator.estimate_text("a" * 10)
    assert_equal Rubik::Text::TokenEstimator.estimate_text("hello world"),
                 Rubik::LLM::TokenEstimator.estimate_text("hello world")
  end

  def test_estimate_message_and_history
    msg = {
      role: "assistant",
      content: "checking files",
      tool_calls: [{ id: "tc_1", name: "read_file", arguments: { path: "README.md" } }],
      tool_call_id: "tc_1",
      tool_name: "read_file"
    }

    expected = Rubik::Text::TokenEstimator.estimate_message(msg)
    assert_operator expected, :>, 4
    assert_equal expected, Rubik::LLM::TokenEstimator.estimate_message(msg)
    assert_equal expected, Rubik::Text::TokenEstimator.estimate_history([msg])
    assert_equal 0, Rubik::Text::TokenEstimator.estimate_history(nil)
    assert_equal 0, Rubik::Text::TokenEstimator.estimate_message("not a row")
  end

  def test_estimate_tool_schemas_and_serialize_for_estimation
    schemas = [{ name: "read_file", description: "Read a file" }]
    tokens = Rubik::Text::TokenEstimator.estimate_tool_schemas(schemas)
    assert_operator tokens, :>, 0
    assert_equal tokens, Rubik::LLM::TokenEstimator.estimate_tool_schemas(schemas)
    assert_equal 0, Rubik::Text::TokenEstimator.estimate_tool_schemas([])
    assert_equal 0, Rubik::Text::TokenEstimator.estimate_tool_schemas(nil)
    assert_equal "plain", Rubik::Text::TokenEstimator.serialize_for_estimation("plain")
  end
end
