# frozen_string_literal: true

require_relative "../test_helper"
require_relative "../../lib/rubik/orchestrator/continuation_manager"

class TestOrchestratorContinuationManager < Minitest::Test
  def setup
    @manager = Rubik::Orchestrator::ContinuationManager.new(max_auto_continues: 3)
  end

  def test_enabled_by_default
    assert @manager.enabled?
  end

  def test_disabled_by_config
    disabled_mgr = Rubik::Orchestrator::ContinuationManager.new(config: { "llm" => { "auto_continue_on_length" => false } })
    refute disabled_mgr.enabled?
  end

  def test_truncation_detection
    assert @manager.truncation?("length")
    assert @manager.truncation?("LENGTH")
    assert @manager.truncation?("max_tokens")
    assert @manager.truncation?("MAX_TOKENS")
    refute @manager.truncation?("stop")
    refute @manager.truncation?("end_turn")
    refute @manager.truncation?(nil)
  end

  def test_classify_truncation_scenarios
    # 1. Thinking exhausted: no tools, empty text
    assert_equal :thinking_exhausted, @manager.classify_truncation("", [])
    assert_equal :thinking_exhausted, @manager.classify_truncation("   ", [])

    # 2. Text truncated: no tools, non-empty text
    assert_equal :text_truncated, @manager.classify_truncation("def foo\n  bar = 1", [])

    # 3. Tool truncated: tool calls present (partial or broken)
    assert_equal :tool_truncated, @manager.classify_truncation("", [{ "tool" => "read_file" }])
  end

  def test_handle_truncation_thinking_exhausted
    action = @manager.handle_truncation(
      finish_reason: "length",
      text_resp: "",
      tool_calls: [],
      max_tokens: 4096
    )

    assert action[:continue]
    assert_equal :thinking_exhausted, action[:scenario]
    assert_includes action[:nudge], "thinking process reached the output token limit"
    assert_equal 1, @manager.auto_continue_count
    assert_equal 1, action[:step_event][:count]
    assert_equal 3, action[:step_event][:max]
  end

  def test_handle_truncation_text_truncated_buffers_and_nudges
    action = @manager.handle_truncation(
      finish_reason: "length",
      text_resp: "Part 1 of the answer...",
      tool_calls: [],
      max_tokens: 4096
    )

    assert action[:continue]
    assert_equal :text_truncated, action[:scenario]
    assert_equal "Part 1 of the answer...", @manager.continuation_buffer
    assert_includes action[:nudge], "Continue directly and seamlessly"
  end

  # Issue #595-1 follow-up: absorb matches only rows anchored to their own
  # continuation nudge — an unrelated earlier assistant row that coincidentally
  # repeats a partial verbatim must survive.
  def test_absorb_partial_rows_spares_unrelated_identical_assistant_row
    @manager.handle_truncation(
      finish_reason: "length",
      text_resp: "dup content",
      tool_calls: [],
      max_tokens: 4096
    )

    history = [
      { role: "assistant", content: "dup content" },
      { role: "user", content: "an unrelated later user row" },
      { role: "assistant", content: "dup content" },
      { role: "user", content: "Your previous response was cut off because it reached the output token limit. Continue." }
    ]
    @manager.absorb_partial_rows!(history)

    assert_equal 1, history.count { |r| r.is_a?(Hash) && r[:content] == "dup content" },
                 "only the nudge-anchored partial row is absorbed"
    assert_equal "an unrelated later user row", history[1][:content], "history keeps its shape"
  end

  # Issue #1008: two nudge-anchored rows with identical content — the
  # second is a legitimate model repeat, not the recorded partial.
  def test_absorb_partial_rows_keeps_legitimate_content_equal_repeat
    @manager.handle_truncation(finish_reason: "length", text_resp: "same text", tool_calls: [], max_tokens: 4096)

    nudge = "Your previous response was cut off because it reached the output token limit. Continue."
    history = [
      { role: "assistant", content: "same text" },
      { role: "user", content: nudge },
      { role: "assistant", content: "same text" },
      { role: "user", content: nudge }
    ]
    @manager.absorb_partial_rows!(history)

    assert_equal [{ role: "assistant", content: "same text" }, { role: "user", content: nudge }], history,
                 "only one of two content-equal partial+nudge pairs may be absorbed"
  end

  def test_tool_truncation_buffers_text_written_before_the_cut_off_call
    action = @manager.handle_truncation(
      finish_reason: "length",
      text_resp: "Partial report before the tool ",
      tool_calls: [{ "tool" => "read_file" }],
      max_tokens: 4096
    )

    assert_equal :tool_truncated, action[:scenario]
    assert_equal "Partial report before the tool ", action[:partial_text]
    assert_equal "Partial report before the tool ", @manager.continuation_buffer,
                 "text before a cut-off tool call must survive for the stitch (issue #678)"
  end

  def test_absorb_partial_rows_removes_the_anchored_nudge_rows
    @manager.handle_truncation(
      finish_reason: "length", text_resp: "first chunk ", tool_calls: [], max_tokens: 4096
    )
    @manager.handle_truncation(
      finish_reason: "length", text_resp: "second chunk ", tool_calls: [], max_tokens: 4096
    )
    history = [
      { role: "assistant", content: "first chunk " },
      { role: "user", content: "Your previous response was cut off because it reached the output token limit. Continue." },
      { role: "assistant", content: "second chunk " },
      { role: "user", content: "Your previous response was cut off because it reached the output token limit. Continue." }
    ]

    @manager.absorb_partial_rows!(history)

    assert_empty history, "both partial rows AND their consumed nudges are absorbed (issue #678)"
  end

  # Issue #918: absorb matching reads block-array content on both the
  # partial row and its anchoring nudge; unanchored duplicates survive.
  def test_absorb_partial_rows_matches_block_content
    @manager.handle_truncation(
      finish_reason: "length", text_resp: "keep me", tool_calls: [], max_tokens: 4096
    )
    history = [
      { role: "assistant", content: [{ "type" => "text", "text" => "keep me" }] },
      { role: "user",
        content: [{ "type" => "text",
                    "text" => "Your previous response was cut off because it reached the output token limit. Continue." }] },
      { role: "assistant", content: "keep me" }
    ]

    @manager.absorb_partial_rows!(history)

    assert_equal [{ role: "assistant", content: "keep me" }], history,
                 "only the nudge-anchored block partial (and its nudge) is absorbed"
  end

  # Issue #959: junk-only tool_calls carry no calls, so the anchored
  # partial row still absorbs; a valid Hash entry keeps it.
  def test_absorb_partial_rows_treats_junk_tool_calls_as_no_calls
    [42, [], [42, "x", nil]].each do |shape|
      manager = Rubik::Orchestrator::ContinuationManager.new
      manager.handle_truncation(finish_reason: "length", text_resp: "partial", tool_calls: [], max_tokens: 4096)
      history = [
        { role: "assistant", content: "partial", tool_calls: shape },
        { role: "user", content: "Your previous response was cut off because it reached the output token limit. Continue." }
      ]
      manager.absorb_partial_rows!(history)
      assert_empty history, "shape #{shape.inspect} must absorb like no tool_calls"
    end

    manager = Rubik::Orchestrator::ContinuationManager.new
    manager.handle_truncation(finish_reason: "length", text_resp: "partial", tool_calls: [], max_tokens: 4096)
    history = [
      { role: "assistant", content: "partial", tool_calls: [{ "id" => "c1", "tool" => "read_file", "args" => {} }, 42] },
      { role: "user", content: "Your previous response was cut off because it reached the output token limit. Continue." }
    ]
    manager.absorb_partial_rows!(history)
    assert_equal 2, history.size, "a valid Hash entry among junk keeps the partial row"
  end

  def test_stitch_and_reset
    @manager.handle_truncation(
      finish_reason: "length",
      text_resp: "First half of text ",
      tool_calls: [],
      max_tokens: 4096
    )

    stitched = @manager.stitch_and_reset("and second half.")
    assert_equal "First half of text and second half.", stitched
    assert_equal 0, @manager.auto_continue_count
    assert_empty @manager.continuation_buffer
  end

  def test_reset_strikes_preserves_the_continuation_buffer
    @manager.handle_truncation(
      finish_reason: "length", text_resp: "thinking cut off", tool_calls: [], max_tokens: 4096
    )
    @manager.handle_truncation(
      finish_reason: "length", text_resp: "partial text ", tool_calls: [], max_tokens: 4096
    )
    assert_equal 2, @manager.auto_continue_count

    @manager.reset_strikes!

    assert_equal 0, @manager.auto_continue_count, "successful turns close the consecutive truncation chain (#549)"
    assert_equal "thinking cut offpartial text ", @manager.continuation_buffer, "the partial answer must survive a strike reset"
  end

  def test_ceiling_enforcement_aborts_with_diagnostic
    3.times do |i|
      action = @manager.handle_truncation(
        finish_reason: "length",
        text_resp: "chunk #{i}",
        tool_calls: [],
        max_tokens: 4096
      )
      assert action[:continue]
    end

    # 4th truncation exceeds max_auto_continues (3)
    exceeded = @manager.handle_truncation(
      finish_reason: "length",
      text_resp: "chunk 4",
      tool_calls: [],
      max_tokens: 4096
    )

    refute exceeded[:continue]
    assert_includes exceeded[:error], "3 automatic continue attempts were exhausted, so it was stopped"
    assert_includes exceeded[:error], "!config set llm.default_max_output_tokens 8192"
  end

  def test_disabled_auto_continue_returns_diagnostic_immediately
    disabled_mgr = Rubik::Orchestrator::ContinuationManager.new(
      config: { "llm" => { "auto_continue_on_length" => false } }
    )

    res = disabled_mgr.handle_truncation(
      finish_reason: "length",
      text_resp: "",
      tool_calls: [],
      max_tokens: 2048
    )

    refute res[:continue]
    assert_includes res[:error], "reached the maximum token limit (max_output_tokens: 2048) and was cut off before completion"
    assert_includes res[:error], "!config set llm.default_max_output_tokens 4096"
  end
end
