# frozen_string_literal: true

require_relative "../test_helper"

class TestToolCallId < Minitest::Test
  def test_mint_joins_parts_with_the_call_prefix
    assert_equal "call_3_2", Rubik::Orchestrator::ToolCallId.mint(3, 2)
    assert_equal "call_subagent-2_5_3", Rubik::Orchestrator::ToolCallId.mint("subagent-2", 5, 3)
  end

  def test_mint_unique_appends_a_four_digit_suffix
    # Format only — never assert cross-sample uniqueness: rand(1000..9999)
    # over few samples hits the birthday problem and flakes.
    assert_match(/\Acall_3_2_\d{4}\z/, Rubik::Orchestrator::ToolCallId.mint(3, 2, unique: true))
    assert_match(/\Acall_4_\d{4}\z/, Rubik::Orchestrator::ToolCallId.mint(4, unique: true))
  end

  def test_mint_is_byte_compatible_with_the_legacy_step_runner_spelling
    assert_equal "call_subagent-7_3_1", Rubik::Orchestrator::ToolCallId.mint("subagent-7", 3, 1)
  end

  def test_mint_unique_matches_the_legacy_loop_and_executor_shapes
    # call_{step}_{index}_{rand} (Loop) and call_{step}_{rand} (StepExecutor)
    assert_match(/\Acall_12_1_\d{4}\z/, Rubik::Orchestrator::ToolCallId.mint(12, 1, unique: true))
    assert_match(/\Acall_12_\d{4}\z/, Rubik::Orchestrator::ToolCallId.mint(12, unique: true))
  end

  # Issue #893: "" is truthy, so present_id — not a bare || chain — decides
  # whether the mint fallback fires.
  def test_present_id_returns_first_non_empty_id_or_nil
    assert_nil Rubik::Orchestrator::ToolCallId.present_id({ "id" => "" })
    assert_nil Rubik::Orchestrator::ToolCallId.present_id({ id: "" })
    assert_equal "real", Rubik::Orchestrator::ToolCallId.present_id({ "id" => "", id: "real" })
    assert_equal "real", Rubik::Orchestrator::ToolCallId.present_id({ "id" => "real" })
    assert_nil Rubik::Orchestrator::ToolCallId.present_id({})
  end

  def test_present_id_treats_whitespace_only_id_as_missing
    assert_nil Rubik::Orchestrator::ToolCallId.present_id({ "id" => "   " })
    assert_equal "real", Rubik::Orchestrator::ToolCallId.present_id({ "id" => "  ", id: "real" })
    # Issue #978 settles padded semantics as trim (reversing the #893
    # padded-unchanged pin): one normalized id flows to both history
    # rows and replay already trims via extract_call_id.
    assert_equal "real", Rubik::Orchestrator::ToolCallId.present_id({ "id" => "  real  " }),
                 "a padded real id is returned trimmed"
    assert_equal "real", Rubik::Orchestrator::ToolCallId.present_id({ "id" => "\u00A0real\u3000" })
    assert_nil Rubik::Orchestrator::ToolCallId.present_id({ "id" => "\u00A0" })
  end

  # Issue #978: present_id probes tool_call_id/call_id like replay's
  # extract_call_id, so a restored/plugin entry carrying only those
  # spellings keeps its real id at dispatch instead of a minted one.
  def test_present_id_probes_tool_call_id_and_call_id_spellings
    assert_equal "c1", Rubik::Orchestrator::ToolCallId.present_id({ "tool_call_id" => "c1" })
    assert_equal "c2", Rubik::Orchestrator::ToolCallId.present_id({ call_id: "c2" })
    assert_equal "c1", Rubik::Orchestrator::ToolCallId.present_id({ "tool_call_id" => "  c1  " })
    assert_equal "c1", Rubik::Orchestrator::ToolCallId.present_id({ "tool_call_id" => " ", "id" => "c1" }),
                 "a blank tool_call_id falls through to id"
    assert_equal "tc", Rubik::Orchestrator::ToolCallId.present_id({ "tool_call_id" => "tc", "id" => "plain" }),
                 "tool_call_id wins over id, mirroring extract_call_id precedence"
    assert_equal "cc", Rubik::Orchestrator::ToolCallId.present_id({ "call_id" => "cc", "id" => "i" }),
                 "call_id wins over id, mirroring extract_call_id precedence"
    assert_equal "tc", Rubik::Orchestrator::ToolCallId.present_id({ "tool_call_id" => "tc", "call_id" => "cc" }),
                 "tool_call_id wins over call_id, mirroring extract_call_id precedence"
    assert_equal "sym", Rubik::Orchestrator::ToolCallId.present_id({ "id" => "str", id: "sym" }),
                 "symbol twin wins over string twin within one spelling"
    assert_nil Rubik::Orchestrator::ToolCallId.present_id(nil)
    assert_nil Rubik::Orchestrator::ToolCallId.present_id("c1")
  end

  # Issue #978: a non-scalar id counts as missing and falls through to
  # the next spelling instead of stringifying into a garbage history id.
  def test_present_id_falls_through_non_scalar_id_to_next_spelling
    assert_equal "c1", Rubik::Orchestrator::ToolCallId.present_id({ "tool_call_id" => [], "id" => "c1" })
    assert_equal "c1", Rubik::Orchestrator::ToolCallId.present_id({ "id" => [], "tool_call_id" => "c1" })
    assert_equal "c1", Rubik::Orchestrator::ToolCallId.present_id({ "id" => {}, "tool_call_id" => "c1" })
    assert_equal "c1", Rubik::Orchestrator::ToolCallId.present_id({ "id" => true, "tool_call_id" => "c1" })
    assert_nil Rubik::Orchestrator::ToolCallId.present_id({ "id" => [], "tool_call_id" => [] })
    assert_equal "123", Rubik::Orchestrator::ToolCallId.present_id({ "id" => 123 }),
                 "numeric ids stringify like the wire edge"
  end

  def test_present_id_treats_invalid_encoding_id_as_missing
    invalid = "x\xFF".dup.force_encoding("UTF-8")

    assert_nil Rubik::Orchestrator::ToolCallId.present_id({ "id" => invalid })
    assert_equal "c1", Rubik::Orchestrator::ToolCallId.present_id({ "id" => invalid, "tool_call_id" => "c1" })

    interior_invalid = "a\xFFb".dup.force_encoding("UTF-8")

    assert_nil Rubik::Orchestrator::ToolCallId.present_id({ "id" => interior_invalid })
    assert_equal "c1", Rubik::Orchestrator::ToolCallId.present_id({ "tool_call_id" => interior_invalid, "id" => "c1" })
  end
end
