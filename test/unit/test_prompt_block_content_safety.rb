# frozen_string_literal: true

require_relative "../test_helper"
require "rubik/prompt/context_compactor"
require "rubik/prompt/emergency_compactor"
require "rubik/repl/pruner/rules"
require "rubik/orchestrator/continuation_manager"
require "rubik/orchestrator/subagent/transcript_formatter"
require "rubik/subagent_contract/goal_ledger/observation_projection"

# Issue #911: block-array content must survive compaction/detection paths as
# its plain-text projection, never as a Ruby inspect string (`to_s` on the
# Array corrupts the row).
class TestPromptBlockContentSafety < Minitest::Test
  def block_content(text, **extra)
    [{ "type" => "text", "text" => text }.merge(extra.transform_keys(&:to_s))]
  end

  # ---------- ContextCompactor ----------

  def test_prune_projects_block_content_to_text
    history = [{ role: "tool", tool_call_id: "c1", content: block_content("A" * 2_000) }]

    Rubik::Prompt::ContextCompactor.prune_intermediate_tool_results(
      history, preserve_first_n: 0, preserve_last_n: 0, max_chars: 100
    )

    content = history[0][:content]
    assert_kind_of String, content
    refute_includes content, "=>"
    refute_includes content, '"type"'
  end

  def test_prune_leaves_short_block_content_as_blocks
    content = block_content("short")
    history = [{ role: "tool", tool_call_id: "c1", content: content }]

    Rubik::Prompt::ContextCompactor.prune_intermediate_tool_results(
      history, preserve_first_n: 0, preserve_last_n: 0, max_chars: 100
    )

    assert_equal content, history[0][:content]
  end

  def test_prune_reduces_a_large_non_text_block_payload
    content = [{ "type" => "text", "text" => "ok" }, { "type" => "image", "data" => "A" * 100_000 }]
    history = [{ role: "tool", tool_call_id: "c1", content: content }]

    Rubik::Prompt::ContextCompactor.prune_intermediate_tool_results(
      history, preserve_first_n: 0, preserve_last_n: 0, max_chars: 100
    )

    assert_kind_of String, history[0][:content]
    refute_includes history[0][:content], "=>"
  end

  def test_prune_reduces_an_image_only_block_payload_to_empty_string
    content = [{ "type" => "image", "data" => "A" * 100_000 }]
    history = [{ role: "tool", tool_call_id: "c1", content: content }]

    Rubik::Prompt::ContextCompactor.prune_intermediate_tool_results(
      history, preserve_first_n: 0, preserve_last_n: 0, max_chars: 100
    )

    assert_equal 1, history.size, "the row survives; only its payload is reduced"
    assert_equal "", history[0][:content]
  end

  def test_trim_oversized_projects_block_content_to_text
    history = [{ role: "assistant", content: block_content("B" * 500) }]

    Rubik::Prompt::ContextCompactor.trim_oversized_messages(history, threshold: 0, min_len: 10)

    content = history[0][:content]
    assert_kind_of String, content
    refute_includes content, "=>"
  end

  def test_trim_reduces_a_large_non_text_block_payload
    content = [{ "type" => "text", "text" => "ok" }, { "type" => "image", "data" => "A" * 100_000 }]
    history = [{ role: "assistant", content: content }]

    Rubik::Prompt::ContextCompactor.trim_oversized_messages(history, threshold: 0, min_len: 10)

    assert_kind_of String, history[0][:content]
    refute_includes history[0][:content], "=>"
  end

  def test_trim_reduces_an_image_only_block_payload_to_empty_string
    content = [{ "type" => "image", "data" => "A" * 100_000 }]
    history = [{ role: "assistant", content: content }]

    Rubik::Prompt::ContextCompactor.trim_oversized_messages(history, threshold: 0, min_len: 10)

    assert_equal 1, history.size, "the row survives; only its payload is reduced"
    assert_equal "", history[0][:content]
  end

  # Issue #918: short block content keeps its original shape outside the
  # prune tier too (trim and emergency only project oversized payloads).
  # threshold: 0 forces trim past its estimate early-break; min_len: 100
  # then excludes the 39-char inspect form via the eligible filter, so
  # idx is nil and the block array is left untouched (not stringified).
  def test_trim_leaves_short_block_content_as_blocks
    content = block_content("short")
    history = [{ role: "assistant", content: content }]

    Rubik::Prompt::ContextCompactor.trim_oversized_messages(history, threshold: 0, min_len: 100)

    assert_same content, history[0][:content]
  end

  def test_emergency_compactor_leaves_short_block_content_as_blocks
    content = block_content("short")
    history = [{ role: "tool", content: content }]

    Rubik::Prompt::EmergencyCompactor.compact!(history)

    assert_same content, history[0][:content]
  end

  # Issue #918: nil / [] / missing content must not crash any tier and
  # the rows pass through untouched.
  def test_compaction_tiers_tolerate_nil_and_empty_content
    history = [
      { role: "tool", tool_call_id: "c1", content: nil },
      { role: "tool", tool_call_id: "c2", content: [] },
      { role: "assistant", content: nil },
      { role: "user" }
    ]

    Rubik::Prompt::ContextCompactor.prune_intermediate_tool_results(
      history, preserve_first_n: 0, preserve_last_n: 0, max_chars: 100
    )
    Rubik::Prompt::ContextCompactor.trim_oversized_messages(history, threshold: 0, min_len: 10)
    Rubik::Prompt::EmergencyCompactor.compact!(history)

    assert_equal 4, history.size, "nil/[] content rows survive every tier"
    assert_nil history[0][:content]
    assert_equal [], history[1][:content]
    assert_nil history[2][:content]
    refute history[3].key?(:content)
  end

  def test_goal_ledger_and_drift_detection_reads_block_text
    assert Rubik::Prompt::ContextCompactor.goal_message?(
      { role: "user", content: block_content("<user_task>do it</user_task>") }
    )
    assert Rubik::Prompt::ContextCompactor.ledger_message?(
      { role: "user", content: block_content('<goal_ledger rev="1">x</goal_ledger>') }
    )
    assert Rubik::Prompt::ContextCompactor.drift_message?(
      { role: "user", content: block_content('<ledger_drift rev="1">x</ledger_drift>') }
    )
  end

  # Issue #918: goal/ledger/drift detection also fires on string-keyed
  # rows carrying block content (JSON-shaped histories).
  def test_goal_detection_reads_string_keyed_block_rows
    assert Rubik::Prompt::ContextCompactor.goal_message?(
      { "role" => "user", "content" => block_content("<user_task>do it</user_task>") }
    )
    assert Rubik::Prompt::ContextCompactor.ledger_message?(
      { "role" => "user", "content" => block_content('<goal_ledger rev="1">x</goal_ledger>') }
    )
    assert Rubik::Prompt::ContextCompactor.drift_message?(
      { "role" => "user", "content" => block_content('<ledger_drift rev="1">x</ledger_drift>') }
    )
  end

  # ---------- EmergencyCompactor ----------

  def test_emergency_compactor_projects_block_content_to_text
    history = [{ role: "tool", content: block_content("Z" * 1_000) }]

    Rubik::Prompt::EmergencyCompactor.compact!(history)

    content = history[0][:content]
    assert_kind_of String, content
    refute_includes content, "=>"
  end

  def test_emergency_compactor_reduces_a_large_non_text_block_payload
    content = [{ "type" => "text", "text" => "ok" }, { "type" => "image", "data" => "A" * 100_000 }]
    history = [{ role: "tool", content: content }]

    Rubik::Prompt::EmergencyCompactor.compact!(history)

    assert_kind_of String, history[0][:content]
    refute_includes history[0][:content], "=>"
  end

  def test_emergency_compactor_reduces_an_image_only_block_payload_to_empty_string
    content = [{ "type" => "image", "data" => "A" * 100_000 }]
    history = [{ role: "tool", content: content }]

    Rubik::Prompt::EmergencyCompactor.compact!(history)

    assert_equal 1, history.size, "the row survives; only its payload is reduced"
    assert_equal "", history[0][:content]
  end

  # ---------- ContinuationManager ----------

  def test_nudge_detection_reads_block_text
    manager = Rubik::Orchestrator::ContinuationManager.new(config: {}, max_auto_continues: 1)
    prefix = Rubik::Orchestrator::ContinuationManager::NUDGE_PREFIXES.first

    row = { role: "user", content: block_content("#{prefix} — keep going") }
    assert manager.continuation_nudge_row?(row)
  end

  # ---------- TranscriptFormatter ----------

  def test_transcript_renders_block_content_in_every_role
    system_out = Rubik::Orchestrator::Subagent::TranscriptFormatter.format_entry(
      role: "system", content: block_content("system block")
    )
    user_out = Rubik::Orchestrator::Subagent::TranscriptFormatter.format_entry(
      role: "user", content: block_content("user block")
    )
    assistant_out = Rubik::Orchestrator::Subagent::TranscriptFormatter.format_entry(
      role: "assistant", content: block_content("assistant block")
    )
    tool_out = Rubik::Orchestrator::Subagent::TranscriptFormatter.format_entry(
      role: "tool", tool_name: "calc", content: block_content("hello block")
    )

    [system_out, user_out, assistant_out, tool_out].each do |out|
      assert_includes out, "block"
      refute_includes out, "=>"
    end
  end

  # Issue #949: junk tool_calls render no [TOOL CALLS] section, never raise.
  def test_transcript_tolerates_junk_tool_calls
    formatter = Rubik::Orchestrator::Subagent::TranscriptFormatter
    [42, "junk", [42, "x", nil]].each do |shape|
      out = formatter.format_entry({ role: "assistant", content: "hi", tool_calls: shape })
      assert_equal "[ASSISTANT]\nhi\n---", out, "shape #{shape.inspect} must render no tool calls"
    end

    mixed = formatter.format_entry(
      { role: "assistant", content: "hi", tool_calls: [42, { "tool" => "calc", "args" => {} }] }
    )
    assert_includes mixed, "[TOOL CALLS]"
    assert_includes mixed, "calc"
    refute_includes mixed, "42"
  end

  # Issue #961: nil/missing/empty render no section; symbol-keyed,
  # frozen, and Hash-subclass entries render the call. Issue #969:
  # malformed-inside and id-only entries render no section (no empty
  # bullet), and a name-only entry renders its name — the transcript
  # probe now matches the pruner brief (tool+name).
  def test_transcript_tool_calls_shape_matrix
    formatter = Rubik::Orchestrator::Subagent::TranscriptFormatter
    assert_equal "[ASSISTANT]\nhi\n---", formatter.format_entry({ role: "assistant", content: "hi" })
    assert_equal "[ASSISTANT]\nhi\n---", formatter.format_entry({ role: "assistant", content: "hi", tool_calls: nil })
    assert_equal "[ASSISTANT]\nhi\n---", formatter.format_entry({ role: "assistant", content: "hi", tool_calls: [] })

    subclass_entry = Class.new(Hash).new
    subclass_entry["tool"] = "calc"
    subclass_entry["args"] = {}
    [{ tool: "calc", args: {} }, { "tool" => "calc", "args" => {} }.freeze, subclass_entry].each do |entry|
      out = formatter.format_entry({ role: "assistant", content: "hi", tool_calls: [entry] })
      assert_includes out, "calc", "entry #{entry.inspect} must render its tool name"
    end

    assert_equal "[ASSISTANT]\nhi\n---", formatter.format_entry({ role: "assistant", content: "hi", tool_calls: [{}] })
    assert_equal "[ASSISTANT]\nhi\n---", formatter.format_entry({ role: "assistant", content: "hi", tool_calls: [{ "id" => "t1" }] })
    assert_includes formatter.format_entry({ role: "assistant", content: "hi", tool_calls: [{ "name" => "calc" }] }), "• calc()",
                    "name-only entries render their name (tool+name probe, aligned with brief)"
  end

  # ---------- ObservationProjection ----------

  def test_observation_tombstone_handles_block_content
    projection = Rubik::Orchestrator::GoalLedger::ObservationProjection::Directive.allocate
    row = { role: "tool", tool_name: "calc", content: block_content("data") }

    assert projection.send(:tombstone!, row, 1)
    assert_includes row[:content], "<absorbed_into_ledger"
    refute projection.send(:tombstone!, row, 2), "a tombstoned string row must be idempotent"
  end

  def test_observation_tombstone_is_idempotent_on_a_block_row
    projection = Rubik::Orchestrator::GoalLedger::ObservationProjection::Directive.allocate
    row = { role: "tool", tool_name: "calc", content: block_content('<absorbed_into_ledger rev="1" />') }

    refute projection.send(:tombstone!, row, 2)
  end

  def test_observation_prune_protects_block_rows_carrying_the_goal
    projection = Rubik::Orchestrator::GoalLedger::ObservationProjection::Directive.allocate
    row = { role: "assistant", content: block_content("<user_task>x</user_task>"), tool_calls: [{ "id" => "1" }] }

    refute projection.send(:prune_banked_assistant!, row)
  end

  def test_observation_prune_keeps_image_only_block_content
    projection = Rubik::Orchestrator::GoalLedger::ObservationProjection::Directive.allocate
    content = [{ "type" => "image", "data" => "A" }]
    row = { role: "assistant", content: content, tool_calls: [{ "id" => "1" }] }

    refute projection.send(:prune_banked_assistant!, row)
    assert_equal content, row[:content]
  end

  # ---------- Pruner::Rules canonical_row ----------

  def test_canonical_row_digest_matches_across_content_dialects
    rules = Rubik::REPL::Pruner::Rules
    string_row = { role: "user", content: "hello" }
    string_keyed = { role: "user", content: [{ "type" => "text", "text" => "hello" }] }
    symbol_keyed = { role: "user", content: [{ type: "text", text: "hello" }] }

    assert_equal "hello", rules.canonical_row(string_row)["content"],
                 "text_of(String) == to_s, so String rows keep their existing digest"
    assert_equal rules.unit_digest([string_row]), rules.unit_digest([string_keyed])
    assert_equal rules.unit_digest([string_row]), rules.unit_digest([symbol_keyed])
  end
end
