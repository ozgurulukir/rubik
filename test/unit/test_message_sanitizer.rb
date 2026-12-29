# frozen_string_literal: true

require_relative "../test_helper"
require "rubik/llm/message_sanitizer"

# Plan 61 D-6: strict endpoints (Anthropic Messages API) reject histories
# with consecutive same-role turns. Failed/legacy/compacted histories can
# produce them — the sanitizer folds them before they reach the wire.
class TestMessageSanitizer < Minitest::Test
  def test_consecutive_users_are_merged
    msgs = [
      { role: "user", content: "first question" },
      { role: "user", content: "follow-up detail" }
    ]
    out = Rubik::LLM::MessageSanitizer.normalize(msgs)
    assert_equal 1, out.size
    assert_equal "user", out[0][:role]
    assert_includes out[0][:content], "first question"
    assert_includes out[0][:content], "follow-up detail"
  end

  def test_alternating_roles_pass_through_unchanged
    msgs = [
      { role: "user", content: "q1" },
      { role: "assistant", content: "a1" },
      { role: "user", content: "q2" },
      { role: "assistant", content: "a2" }
    ]
    out = Rubik::LLM::MessageSanitizer.normalize(msgs)
    assert_equal 4, out.size
    assert_equal(["user", "assistant", "user", "assistant"], out.map { |m| m[:role] })
  end

  def test_tool_results_are_never_merged
    msgs = [
      { role: "assistant", content: nil,
        tool_calls: [{ "id" => "c1", "tool" => "read_file", "args" => {} },
                     { "id" => "c2", "tool" => "read_file", "args" => {} }] },
      { role: "tool", tool_call_id: "c1", content: "result-1" },
      { role: "tool", tool_call_id: "c2", content: "result-2" }
    ]
    out = Rubik::LLM::MessageSanitizer.normalize(msgs)
    assert_equal 3, out.size
    assert_equal "c1", out[1][:tool_call_id]
    assert_equal "c2", out[2][:tool_call_id]
  end

  def test_assistant_with_tool_calls_starts_fresh_unit
    msgs = [
      { role: "assistant", content: "working" },
      { role: "assistant", content: nil, tool_calls: [{ "id" => "c1", "tool" => "grep_search", "args" => {} }] }
    ]
    out = Rubik::LLM::MessageSanitizer.normalize(msgs)
    assert_equal(["assistant", "assistant", "tool"], out.map { |m| m[:role] }, "a tool_call assistant must not be folded into the previous assistant")
    assert_equal "grep_search", out[1][:tool_calls].first["tool"]
    assert_equal "c1", out[2][:tool_call_id]
    assert_equal Rubik::Text::HistoryWindow::INTERRUPTED_TOOL_RESULT_CONTENT, out[2][:content]
  end

  # Duplicate function_call_output repair: a second tool row for the same
  # call_id (double dispatch, replayed turn, restored poisoned history)
  # 400s strict gateways — the sanitizer keeps the first row only.
  def test_duplicate_tool_results_for_same_call_id_are_dropped
    msgs = [
      { role: "assistant", content: nil, tool_calls: [{ "id" => "c1", "tool" => "read_file", "args" => {} }] },
      { role: "tool", tool_call_id: "c1", content: "result-1" },
      { role: "tool", tool_call_id: "c1", content: "result-1-duplicate" }
    ]
    out = Rubik::LLM::MessageSanitizer.normalize(msgs)
    assert_equal 2, out.size
    assert_equal "result-1", out[1][:content], "first outcome wins; the duplicate never reaches the wire"
  end

  # Issue #975: a tool_call_id-only entry is tool-bearing like an
  # id-only entry — the pair survives normalize (no manufactured
  # orphan result) and the id claims seen exactly once, so a later
  # duplicate row drops.
  def test_tool_call_id_only_pair_survives_and_duplicate_row_drops
    msgs = [
      { role: "assistant", content: "", tool_calls: [{ "tool_call_id" => "c1", "args" => {} }] },
      { role: "tool", tool_call_id: "c1", content: "result-1" },
      { role: "assistant", content: nil, tool_calls: [{ "tool_call_id" => "c1", "args" => {} }] }
    ]
    out = Rubik::LLM::MessageSanitizer.normalize(msgs)
    assert_equal(["assistant", "tool"], out.map { |m| m[:role] })
    assert_equal [{ "tool_call_id" => "c1", "args" => {} }], out[0][:tool_calls]
  end

  def test_duplicate_tool_calls_in_one_assistant_row_are_dropped
    msgs = [
      { role: "assistant", content: nil,
        tool_calls: [
          { "id" => "c1", "tool" => "read_file", "args" => {} },
          { "id" => "c1", "tool" => "read_file", "args" => {} }
        ] },
      { role: "tool", tool_call_id: "c1", content: "result-1" }
    ]
    out = Rubik::LLM::MessageSanitizer.normalize(msgs)
    assert_equal 2, out.size
    assert_equal 1, out[0][:tool_calls].size
  end

  def test_fully_duplicate_assistant_row_is_dropped_without_content_loss
    msgs = [
      { role: "assistant", content: nil, tool_calls: [{ "id" => "c1", "tool" => "read_file", "args" => {} }] },
      { role: "tool", tool_call_id: "c1", content: "result-1" },
      { role: "assistant", content: nil, tool_calls: [{ "id" => "c1", "tool" => "read_file", "args" => {} }] }
    ]
    out = Rubik::LLM::MessageSanitizer.normalize(msgs)
    assert_equal(["assistant", "tool"], out.map { |m| m[:role] })
  end

  def test_assistant_row_with_content_survives_duplicate_call_drop
    msgs = [
      { role: "assistant", content: nil, tool_calls: [{ "id" => "c1", "tool" => "read_file", "args" => {} }] },
      { role: "tool", tool_call_id: "c1", content: "result-1" },
      { role: "assistant", content: "still speaking",
        tool_calls: [{ "id" => "c1", "tool" => "read_file", "args" => {} }] }
    ]
    out = Rubik::LLM::MessageSanitizer.normalize(msgs)
    assert_equal 3, out.size
    assert_equal "still speaking", out[2][:content]
    refute out[2].key?(:tool_calls), "the duplicate call is stripped; the spoken content survives"
  end

  def test_tool_results_without_ids_are_never_dropped
    msgs = [
      { role: "assistant", content: nil, tool_calls: [{ "tool" => "t1" }, { "tool" => "t2" }] },
      { role: "tool", content: "anon-1" },
      { role: "tool", content: "anon-2" }
    ]
    out = Rubik::LLM::MessageSanitizer.normalize(msgs)
    assert_equal 3, out.size, "id-less results cannot be duplicates; dropping them would lose outcomes"
  end

  # Issue #923: whitespace-only ids are missing ids, not a shared
  # identity — results carrying them must never dedupe against each other.
  def test_tool_results_with_whitespace_ids_are_never_dropped
    msgs = [
      { role: "assistant", content: nil, tool_calls: [{ "tool" => "t1" }, { "tool" => "t2" }] },
      { role: "tool", tool_call_id: "   ", content: "anon-1" },
      { role: "tool", tool_call_id: "   ", content: "anon-2" }
    ]
    out = Rubik::LLM::MessageSanitizer.normalize(msgs)
    assert_equal 3, out.size, "blank ids cannot be duplicates; dropping them would lose outcomes"
  end

  # Issue #923: a blank tool_call_id spelling must fall through to a
  # real call_id on the same row, or the row dedupes on nothing while
  # the formatters resolve it to the real id downstream.
  def test_tool_result_with_blank_tool_call_id_dedupes_on_call_id
    msgs = [
      { role: "assistant", content: nil, tool_calls: [{ "id" => "c1", "tool" => "read_file" }] },
      { role: "tool", tool_call_id: "   ", call_id: "c1", content: "result-1" },
      { role: "tool", tool_call_id: "c1", content: "result-1-duplicate" }
    ]
    out = Rubik::LLM::MessageSanitizer.normalize(msgs)
    assert_equal 2, out.size, "the second row answers the same call and must be dropped"
    assert_equal "result-1", out[1][:content]
  end

  # PR #926 review: dual-twin spellings on one row — the blank symbol
  # spelling must fall through per-spelling to the real string spelling,
  # so a later row answering that id is the duplicate that drops.
  def test_tool_result_with_dual_twin_blank_and_real_tool_call_id_dedupes_on_the_real_spelling
    msgs = [
      { role: "assistant", content: nil, tool_calls: [{ "id" => "c1", "tool" => "read_file" }] },
      { role: "tool", tool_call_id: "   ", "tool_call_id" => "c1", content: "result-1" },
      { role: "tool", tool_call_id: "c1", content: "result-1-duplicate" }
    ]
    out = Rubik::LLM::MessageSanitizer.normalize(msgs)
    assert_equal 2, out.size, "the second row answers the same call and must be dropped"
    assert_equal "result-1", out[1][:content]
  end

  # PR #926 review: id-only tool rows (no tool_call_id/call_id spelling)
  # dedupe on id, the last spelling in the formatter order.
  def test_tool_results_with_only_an_id_dedupe_on_that_id
    msgs = [
      { role: "assistant", content: nil, tool_calls: [{ "id" => "c1", "tool" => "read_file" }] },
      { role: "tool", id: "c1", content: "result-1" },
      { role: "tool", id: "c1", content: "result-1-duplicate" }
    ]
    out = Rubik::LLM::MessageSanitizer.normalize(msgs)
    assert_equal 2, out.size, "the second row answers the same call and must be dropped"
    assert_equal "result-1", out[1][:content]
  end

  # Issue #1296: orphan tool results lacking an active assistant(tool_calls)
  # block or carrying a mismatched explicit id must be dropped.
  def test_orphan_tool_results_are_dropped_after_non_tool_call_rows
    msgs = [
      { role: "tool", tool_call_id: "c0", content: "leading orphan" },
      { role: "user", content: "hello" },
      { role: "tool", tool_call_id: "c1", content: "after user" },
      { role: "system", content: "notice" },
      { role: "tool", tool_call_id: "c2", content: "after system" },
      { role: "assistant", content: "plain reply" },
      { role: "tool", tool_call_id: "c3", content: "after plain assistant" }
    ]
    out = Rubik::LLM::MessageSanitizer.normalize(msgs)
    assert_equal(["user", "system", "assistant"], out.map { |m| m[:role] })
  end

  def test_mismatched_explicit_tool_result_id_is_dropped_and_does_not_poison_later_pair
    msgs = [
      { role: "tool", tool_call_id: "c2", content: "orphan before pair" },
      { role: "assistant", content: nil, tool_calls: [{ "id" => "c1", "tool" => "read_file" }] },
      { role: "tool", tool_call_id: "c1", content: "matched-1" },
      { role: "tool", tool_call_id: "c9", content: "mismatched" },
      { role: "assistant", content: nil, tool_calls: [{ "id" => "c2", "tool" => "read_file" }] },
      { role: "tool", tool_call_id: "c2", content: "matched-2" }
    ]
    out = Rubik::LLM::MessageSanitizer.normalize(msgs)
    assert_equal(["assistant", "tool", "assistant", "tool"], out.map { |m| m[:role] })
    assert_equal(["matched-1", "matched-2"], out.select { |m| m[:role] == "tool" }.map { |m| m[:content] })
  end

  def test_tool_results_after_deduped_away_assistant_calls_are_dropped
    msgs = [
      { role: "assistant", content: nil, tool_calls: [{ "id" => "c1", "tool" => "read_file" }] },
      { role: "tool", tool_call_id: "c1", content: "result-1" },
      { role: "assistant", content: nil, tool_calls: [{ "id" => "c1", "tool" => "read_file" }] },
      { role: "tool", tool_call_id: "c2", content: "orphan after dropped assistant" }
    ]
    out = Rubik::LLM::MessageSanitizer.normalize(msgs)
    assert_equal(["assistant", "tool"], out.map { |m| m[:role] })
    assert_equal "result-1", out[1][:content]
  end

  # PR #926 review: blank ids never dedupe on the assistant side either —
  # two whitespace-only tool_calls in one row are two distinct calls.
  def test_assistant_tool_calls_with_whitespace_ids_are_never_deduped
    msgs = [
      { role: "assistant", content: nil,
        tool_calls: [
          { "id" => "   ", "tool" => "read_file", "args" => {} },
          { "id" => "   ", "tool" => "read_file", "args" => {} }
        ] }
    ]
    out = Rubik::LLM::MessageSanitizer.normalize(msgs)
    assert_equal(["assistant", "tool", "tool"], out.map { |m| m[:role] })
    assert_equal 2, out[0][:tool_calls].size, "blank ids cannot be duplicates; both calls must survive"
    assert(out[1..].all? { |m| !m.key?(:tool_call_id) && m[:content] == Rubik::Text::HistoryWindow::INTERRUPTED_TOOL_RESULT_CONTENT })
  end

  # PR #926 review: padded and bare spellings of one id are the same id
  # on the assistant side — the second entry drops, the first wins.
  def test_assistant_tool_calls_with_padded_ids_dedupe_on_the_stripped_id
    msgs = [
      { role: "assistant", content: nil,
        tool_calls: [
          { "id" => " c1 ", "tool" => "read_file", "args" => {} },
          { "id" => "c1", "tool" => "read_file", "args" => {} }
        ] }
    ]
    out = Rubik::LLM::MessageSanitizer.normalize(msgs)
    assert_equal(["assistant", "tool"], out.map { |m| m[:role] })
    assert_equal 1, out[0][:tool_calls].size
    assert_equal " c1 ", out[0][:tool_calls].first["id"], "the first claim wins verbatim"
    assert_equal "c1", out[1][:tool_call_id]
  end

  # PR #926 review: when spellings disagree, the sanitizer resolves the
  # id in formatter order (tool_call_id before id) — A and C are distinct
  # calls even though both rows also carry id B, so both survive.
  def test_assistant_tool_calls_with_disagreeing_id_spellings_are_both_kept
    msgs = [
      { role: "assistant", content: nil,
        tool_calls: [
          { "id" => "B", "tool_call_id" => "A", "tool" => "read_file", "args" => {} },
          { "id" => "B", "tool_call_id" => "C", "tool" => "read_file", "args" => {} }
        ] }
    ]
    out = Rubik::LLM::MessageSanitizer.normalize(msgs)
    assert_equal(["assistant", "tool", "tool"], out.map { |m| m[:role] })
    assert_equal ["A", "C"], out[0][:tool_calls].map { |tc| tc["tool_call_id"] },
                 "formatter order resolves A vs C; neither call is a duplicate"
    assert_equal(["A", "C"], out[1..].map { |m| m[:tool_call_id] })
  end

  def test_dangling_trailing_user_is_left_untouched
    msgs = [{ role: "user", content: "unanswered question" }]
    out = Rubik::LLM::MessageSanitizer.normalize(msgs)
    assert_equal 1, out.size, "dangling user turns are request-time normal; never auto-completed here"
  end

  def test_string_keyed_messages_are_supported
    msgs = [
      { "role" => "user", "content" => "one" },
      { "role" => "user", "content" => "two" }
    ]
    out = Rubik::LLM::MessageSanitizer.normalize(msgs)
    assert_equal 1, out.size
    assert_equal "one\n\ntwo", out[0]["content"]
  end

  def test_nil_and_empty_input
    assert_empty Rubik::LLM::MessageSanitizer.normalize(nil)
    assert_empty Rubik::LLM::MessageSanitizer.normalize([])
  end

  # Issue #634: a rejected message used to be logged via msg.inspect, exposing
  # full prompts and tool arguments even in debug mode.
  def test_rejected_message_log_only_reports_class_and_short_preview
    prompt_tail = "DISTINCTIVE_PROMPT_TAIL_7c2e"
    secret = "sk-#{'a' * 30}"
    rejected = "api_key=#{secret} " + ("prefix " * 40) + prompt_tail
    old = ENV.fetch("RUBIK_DEBUG", nil)
    ENV["RUBIK_DEBUG"] = "1"

    _out, err = capture_io do
      Rubik::LLM::MessageSanitizer.normalize([rejected, { role: "user", content: "ok" }])
    end

    assert_includes err, "class=String"
    refute_includes err, prompt_tail
    refute_includes err, secret
    assert_includes err, Rubik::Security::Redactor::MASK_STRING
    assert_operator err.lines.first.to_s.length, :<, 200
  ensure
    ENV["RUBIK_DEBUG"] = old
  end

  # Issue #938: junk tool-call entries are dropped before formatters see
  # them; valid entries in the same row survive verbatim.
  def test_junk_tool_call_entries_are_dropped_without_losing_valid_calls
    msgs = [
      { role: "assistant", content: nil,
        tool_calls: ["junk", nil, { "id" => "c1", "tool" => "read_file", "args" => {} }] }
    ]
    out = Rubik::LLM::MessageSanitizer.normalize(msgs)
    assert_equal(["assistant", "tool"], out.map { |m| m[:role] })
    assert_equal 1, out[0][:tool_calls].size
    assert_equal "c1", out[0][:tool_calls].first["id"]
    assert_equal "c1", out[1][:tool_call_id]
  end

  # Issue #938: a row whose tool_calls hold only junk and no content is
  # dropped entirely rather than sent as an empty shell.
  def test_junk_only_assistant_row_is_dropped
    msgs = [
      { role: "assistant", content: nil, tool_calls: ["junk", nil] },
      { role: "user", content: "hi" }
    ]
    out = Rubik::LLM::MessageSanitizer.normalize(msgs)
    assert_equal(["user"], out.map { |m| m[:role] })
  end

  # Issue #938: a non-Array tool_calls value is dropped; content survives.
  def test_non_array_tool_calls_value_is_dropped_with_content_preserved
    msgs = [{ role: "assistant", content: "hi", tool_calls: "junk" }]
    out = Rubik::LLM::MessageSanitizer.normalize(msgs)
    assert_equal 1, out.size
    assert_equal "hi", out[0][:content]
    refute out[0].key?(:tool_calls)
  end

  # Issue #938: non-Array top-level history is tolerated like the
  # formatters do; a bare Hash is a one-row history.
  def test_non_array_history_is_tolerated
    assert_empty Rubik::LLM::MessageSanitizer.normalize("junk")
    out = Rubik::LLM::MessageSanitizer.normalize({ role: "user", content: "hi" })
    assert_equal 1, out.size
    assert_equal "user", out[0][:role]
  end

  # Issue #938 follow-up: a reasoning-only assistant row with junk tool_calls
  # survives sanitizing because formatters replay restorable reasoning blocks;
  # only the tool_calls key is dropped.
  def test_junk_tool_calls_row_with_restorable_reasoning_blocks_survives
    thinking = { "type" => "thinking", "thinking" => "step", "signature" => "sig-1" }
    msgs = [
      { role: "assistant", content: nil, tool_calls: ["junk", nil], reasoning_blocks: [thinking] },
      { role: "user", content: "hi" }
    ]

    out = Rubik::LLM::MessageSanitizer.normalize(msgs)
    assert_equal(["assistant", "user"], out.map { |m| m[:role] })
    assert_equal [thinking], out[0][:reasoning_blocks]
    refute out[0].key?(:tool_calls)

    unsigned = { "type" => "thinking", "thinking" => "step", "signature" => "" }
    dropped = Rubik::LLM::MessageSanitizer.normalize(
      [{ role: "assistant", content: "", tool_calls: ["junk"], reasoning_blocks: [unsigned] }]
    )
    assert_empty dropped
  end

  def test_rejected_message_preview_escapes_control_characters
    evil = Object.new
    evil.define_singleton_method(:inspect) { "ok\n[WARN] forged \e[31mred\e[0m" }
    old = ENV.fetch("RUBIK_DEBUG", nil)
    ENV["RUBIK_DEBUG"] = "1"

    _out, err = capture_io do
      Rubik::LLM::MessageSanitizer.normalize([evil, { role: "user", content: "ok" }])
    end

    assert_equal 1, err.lines.size, "a crafted inspect must not forge extra log lines"
    refute_includes err, "\e[31m"
    assert_includes err, "?"
  ensure
    ENV["RUBIK_DEBUG"] = old
  end

  # Issue #1136: consecutive same-role merges accumulate linearly and keep
  # exact join semantics for strings, block arrays, and mixed content.
  def test_linear_merge_of_many_same_role_messages
    msgs = Array.new(200) { |i| { role: "user", content: "part-#{i}" } }
    out = Rubik::LLM::MessageSanitizer.normalize(msgs)
    assert_equal 1, out.size
    expected = Array.new(200) { |i| "part-#{i}" }.join("\n\n")
    assert_equal expected, out[0][:content]
  end

  def test_linear_merge_string_then_block_array_preserves_order
    msgs = [
      { role: "user", content: "alpha" },
      { role: "user", content: "beta" },
      { role: "user", content: [{ "type" => "text", "text" => "gamma" }] }
    ]
    out = Rubik::LLM::MessageSanitizer.normalize(msgs)
    assert_equal 1, out.size
    assert_kind_of Array, out[0][:content]
    texts = out[0][:content].map { |b| b["text"] }
    assert_equal ["alpha\n\nbeta", "gamma"], texts
  end

  # Issue #1302: unanswered assistant tool_calls (single, partial parallel,
  # full parallel, trailing or non-trailing) receive deterministic interrupted
  # tool results so strict providers never see an orphaned call_id.
  def test_unanswered_single_tool_call_is_paired_and_idempotent
    msgs = [
      { role: "user", content: "read a.rb" },
      { role: "assistant", content: "checking", tool_calls: [{ id: "c1", tool: "read_file", args: {} }] }
    ]
    out = Rubik::LLM::MessageSanitizer.normalize(msgs)

    assert_equal(["user", "assistant", "tool"], out.map { |m| m[:role] })
    assert_equal "checking", out[1][:content]
    assert_equal "c1", out[2][:tool_call_id]
    assert_equal "read_file", out[2][:tool_name]
    assert_equal :error, out[2][:status]
    assert_equal Rubik::Text::HistoryWindow::INTERRUPTED_TOOL_RESULT_CONTENT, out[2][:content]
    assert_equal out, Rubik::LLM::MessageSanitizer.normalize(out), "normalize must be idempotent"
  end

  def test_partial_parallel_tool_batch_synthesizes_only_missing_results
    msgs = [
      { role: "user", content: "run two" },
      { role: "assistant", content: nil,
        tool_calls: [{ "id" => "c1", "tool" => "read_file" }, { "id" => "c2", "tool" => "run_tests" }] },
      { role: "tool", tool_call_id: "c1", tool_name: "read_file", content: "file-data" }
    ]
    out = Rubik::LLM::MessageSanitizer.normalize(msgs)

    assert_equal(["user", "assistant", "tool", "tool"], out.map { |m| m[:role] })
    assert_equal(["c1", "c2"], out[2..].map { |m| m[:tool_call_id] })
    assert_equal "file-data", out[2][:content]
    assert_equal "run_tests", out[3][:tool_name]
    assert_equal :error, out[3][:status]
    assert_equal out, Rubik::LLM::MessageSanitizer.normalize(out)
  end

  def test_full_unanswered_parallel_tool_batch_preserves_call_order
    msgs = [
      { role: "assistant", content: nil,
        tool_calls: [{ id: "c1", tool: "t1" }, { id: "c2", tool: "t2" }, { id: "c3", tool: "t3" }] }
    ]
    out = Rubik::LLM::MessageSanitizer.normalize(msgs)

    assert_equal(["assistant", "tool", "tool", "tool"], out.map { |m| m[:role] })
    assert_equal(["c1", "c2", "c3"], out[1..].map { |m| m[:tool_call_id] })
    assert_equal(["t1", "t2", "t3"], out[1..].map { |m| m[:tool_name] })
  end

  def test_non_trailing_incomplete_tool_unit_is_closed_before_next_turn
    thinking = { "type" => "thinking", "thinking" => "step", "signature" => "sig-1" }
    msgs = [
      { role: "user", content: "task" },
      { role: "assistant", content: nil, reasoning_blocks: [thinking],
        tool_calls: [{ id: "c1", tool: "t1" }, { id: "c2", tool: "t2" }] },
      { role: "tool", tool_call_id: "c1", content: "ok-1" },
      { role: "user", content: "<turn_resumed reason=\"llm_error_recovery\" />" }
    ]
    out = Rubik::LLM::MessageSanitizer.normalize(msgs)

    assert_equal(["user", "assistant", "tool", "tool", "user"], out.map { |m| m[:role] })
    assert_equal [thinking], out[1][:reasoning_blocks]
    assert_equal(["c1", "c2"], out[2..3].map { |m| m[:tool_call_id] })
    assert_equal "<turn_resumed reason=\"llm_error_recovery\" />", out[4][:content]
  end

  def test_incomplete_unit_flushes_before_deduped_duplicate_assistant_and_drops_late_result
    msgs = [
      { role: "assistant", content: nil, tool_calls: [{ id: "c1", tool: "t1" }] },
      { role: "assistant", content: nil, tool_calls: [{ id: "c1", tool: "t1" }] },
      { role: "tool", tool_call_id: "c1", content: "late" }
    ]
    out = Rubik::LLM::MessageSanitizer.normalize(msgs)

    assert_equal(["assistant", "tool"], out.map { |m| m[:role] })
    assert_equal "c1", out[1][:tool_call_id]
    assert_equal :error, out[1][:status]
  end

  def test_mixed_idful_and_idless_calls_pair_fifo_without_duplicate_ids
    msgs = [
      { role: "assistant", content: nil,
        tool_calls: [{ "id" => "c1", "tool" => "t1" }, { "tool" => "t2" }] },
      { role: "tool", content: "anon-for-first-slot" }
    ]
    out = Rubik::LLM::MessageSanitizer.normalize(msgs)

    assert_equal(["assistant", "tool", "tool"], out.map { |m| m[:role] })
    assert_equal "anon-for-first-slot", out[1][:content]
    refute out[2].key?(:tool_call_id), "synthetic row for id-less slot must stay id-less for FIFO pairing"
    assert_equal "t2", out[2][:tool_name]
  end

  def test_extra_idless_tool_row_beyond_call_count_is_dropped
    msgs = [
      { role: "assistant", content: nil, tool_calls: [{ "tool" => "t1" }] },
      { role: "tool", content: "first" },
      { role: "tool", content: "extra-orphan" }
    ]
    out = Rubik::LLM::MessageSanitizer.normalize(msgs)

    assert_equal(["assistant", "tool"], out.map { |m| m[:role] })
    assert_equal "first", out[1][:content]
  end

  def test_symbol_and_string_key_id_spellings_match_and_synthesize_consistently
    msgs = [
      { "role" => "assistant", "content" => nil,
        "tool_calls" => [{ "call_id" => "c1", "name" => "alpha" }, { id: "c2", tool: "beta" }] },
      { role: "tool", tool_call_id: "c1", content: "alpha-ok" }
    ]
    out = Rubik::LLM::MessageSanitizer.normalize(msgs)

    assert_equal(["assistant", "tool", "tool"], out.map { |m| m[:role] || m["role"] })
    assert_equal "alpha-ok", out[1][:content]
    assert_equal "c2", out[2][:tool_call_id]
    assert_equal "beta", out[2][:tool_name]
  end

  def test_mismatched_explicit_result_does_not_satisfy_idless_call
    msgs = [
      { role: "assistant", content: nil, tool_calls: [{ "tool" => "t1" }] },
      { role: "tool", tool_call_id: "wrong", content: "orphan" }
    ]
    out = Rubik::LLM::MessageSanitizer.normalize(msgs)

    assert_equal(["assistant", "tool"], out.map { |m| m[:role] })
    refute out[1].key?(:tool_call_id)
    assert_equal :error, out[1][:status]
  end
end
