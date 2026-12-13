# frozen_string_literal: true

require_relative "../test_helper"
require "rubik/orchestrator/tool_history"

# Pins the canonical tool-result history row (agent-turn-executor plan,
# Phase 1; issue #127 added the structured command-outcome fields):
# one writer, one canonical shape, no drift between channels.
class TestToolHistory < Minitest::Test
  def test_tool_row_carries_exactly_the_canonical_fields
    history = []
    Rubik::Orchestrator::ToolHistory.write(
      history, tool_call_id: "call_1_2", tool_name: "read_file",
               status: :ok, duration_ms: 12.5, content: "<result>ok</result>"
    )

    assert_equal 1, history.size
    row = history.first
    assert_equal ["role", "tool_call_id", "tool_name", "status", "duration_ms", "content", "exit_code", "metadata"].sort,
                 row.keys.map(&:to_s).sort
    assert_equal "tool", row[:role]
    assert_equal "call_1_2", row[:tool_call_id]
    assert_equal "read_file", row[:tool_name]
    assert_equal :ok, row[:status]
    assert_equal 12.5, row[:duration_ms]
    assert_equal "<result>ok</result>", row[:content]
    assert_nil row[:exit_code], "tools without a process outcome leave the exit code nil"
    assert_equal({}, row[:metadata])
  end

  def test_structured_command_outcome_rides_the_canonical_row
    history = []
    row = Rubik::Orchestrator::ToolHistory.write(
      history, tool_call_id: "call_x", tool_name: "run_command",
               status: :error, duration_ms: 0.0, content: "[EXIT 3] boom",
               exit_code: 3, metadata: { "executed" => true, "timed_out" => false }
    )

    assert_same history.first, row
    assert_equal 3, row[:exit_code]
    assert_equal({ "executed" => true, "timed_out" => false }, row[:metadata])
    assert_equal Rubik::Orchestrator::ToolHistory::ROW_KEYS,
                 [:role, :tool_call_id, :tool_name, :status, :duration_ms, :content, :exit_code, :metadata]
  end

  # Idempotence guard: a second write for an already-paired call_id is a
  # no-op returning the existing row — double dispatch must never mint a
  # duplicate function_call_output (strict gateways 400 the whole history).
  def test_duplicate_write_for_same_call_id_is_noop
    history = []
    first = Rubik::Orchestrator::ToolHistory.write(
      history, tool_call_id: "call_dup", tool_name: "read_file",
               status: :ok, duration_ms: 1.0, content: "first"
    )
    second = Rubik::Orchestrator::ToolHistory.write(
      history, tool_call_id: "call_dup", tool_name: "read_file",
               status: :error, duration_ms: 2.0, content: "second-must-not-land"
    )

    assert_equal 1, history.size
    assert_same first, second
    assert_equal "first", history.first[:content]
    assert_equal :ok, history.first[:status]
  end

  def test_distinct_call_ids_both_append
    history = []
    Rubik::Orchestrator::ToolHistory.write(
      history, tool_call_id: "call_a", tool_name: "read_file",
               status: :ok, duration_ms: 1.0, content: "a"
    )
    Rubik::Orchestrator::ToolHistory.write(
      history, tool_call_id: "call_b", tool_name: "grep_search",
               status: :ok, duration_ms: 1.0, content: "b"
    )

    assert_equal 2, history.size
  end

  def test_nil_and_empty_call_ids_keep_always_append_behavior
    history = []
    2.times do
      Rubik::Orchestrator::ToolHistory.write(
        history, tool_call_id: nil, tool_name: "read_file",
                 status: :ok, duration_ms: 1.0, content: "anon"
      )
    end

    assert_equal 2, history.size, "id-less rows cannot be duplicates by construction"
  end

  def test_string_keyed_existing_row_blocks_duplicate_write
    history = [{ "role" => "tool", "tool_call_id" => "call_str", "content" => "restored" }]
    row = Rubik::Orchestrator::ToolHistory.write(
      history, tool_call_id: "call_str", tool_name: "read_file",
               status: :ok, duration_ms: 1.0, content: "must-not-land"
    )

    assert_equal 1, history.size
    assert_same history.first, row
  end
end
