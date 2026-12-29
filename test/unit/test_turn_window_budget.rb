# frozen_string_literal: true

require_relative "../test_helper"
require "stringio"
require "rubik/prompt/context_compactor"

# Plan 61 D-12: the long-lived REPL conversation window is trimmed by a
# token budget (plus an absolute entry cap), not a blind last(20).
class TestTurnWindowBudget < Minitest::Test
  def test_nil_ceiling_applies_only_entry_cap
    hist = build_pairs(3)
    out = Rubik::Prompt::ContextCompactor.trim_history_to_budget(hist, ceiling: nil, max_entries: 4)
    assert_equal 4, out.size, "only the absolute cap may trim when no ceiling is known"
    assert_equal hist.last(4), out
  end

  def test_ceiling_drops_oldest_entries_first
    hist = [
      { role: "user", content: "x" * 2000 },
      { role: "assistant", content: "small" },
      { role: "user", content: "y" * 2000 },
      { role: "assistant", content: "small" },
      { role: "user", content: "fresh question" },
      { role: "assistant", content: "fresh answer" }
    ]
    out = Rubik::Prompt::ContextCompactor.trim_history_to_budget(hist, ceiling: 400, min_entries: 2)
    assert_equal "fresh answer", out.last[:content], "newest pair must always survive"
    refute_equal hist, out
    assert out.size >= 2, "at least one pair survives"
    assert_operator Rubik::LLM::TokenEstimator.estimate_history(out), :<=, 400 + 600,
                    "trimming must approach the ceiling (min-entries floor may hold it above)"
  end

  def test_min_entries_floor_keeps_recent_context
    huge = Array.new(10) { |i| [{ role: "user", content: "z" * 3000 }, { role: "assistant", content: "r#{i}" }] }.flatten
    out = Rubik::Prompt::ContextCompactor.trim_history_to_budget(huge, ceiling: 10, min_entries: 4)
    assert_equal 4, out.size, "trimming stops at the min-entries floor"
  end

  def test_small_histories_pass_through
    hist = [{ role: "user", content: "q" }, { role: "assistant", content: "a" }]
    out = Rubik::Prompt::ContextCompactor.trim_history_to_budget(hist, ceiling: 10_000, max_entries: 40)
    assert_same hist, out
  end

  def test_window_opens_with_a_user_turn
    hist = [
      { role: "assistant", content: "orphan assistant" },
      { role: "user", content: "q" },
      { role: "assistant", content: "a" }
    ]
    out = Rubik::Prompt::ContextCompactor.trim_history_to_budget(hist, ceiling: 10_000)
    assert_equal "user", out.first[:role], "strict providers require the window to open with a user turn"
    assert_equal 2, out.size
  end

  def test_shell_window_trims_to_model_budget
    temp_dir = Dir.mktmpdir("rubik_window")
    temp_home = Dir.mktmpdir("rubik_window_home")
    begin
      config = Rubik::Config.new(root_dir: temp_dir, home_dir: temp_home)
      output = StringIO.new

      provider = Object.new
      provider.define_singleton_method(:complete) do |_msgs, _opts = {}|
        Struct.new(:text, :usage).new("answer", { input_tokens: 2, output_tokens: 2 })
      end
      router = Object.new
      router.define_singleton_method(:route) do |*_a, **_kw|
        { role: "default", model: "mock-1", provider: provider,
          spec: { "provider" => "mock", "name" => "test" },
          context_limit: 32_768, max_output_tokens: 4_096 }
      end
      # Force a tiny usable ceiling so the budget actually bites.
      fake_registry = Object.new
      fake_registry.define_singleton_method(:effective_input_limit_for) { |_p, _m| 300 }

      # Inject the routing fakes through the documented parts: seam BEFORE
      # construction so Shell builds against them (issue #476 tranche 2 —
      # no post-construction ivar pokes).
      parts = Rubik::REPL::Composition.build(config: config, root_dir: temp_dir)
      parts.router = router
      parts.llm_registry = fake_registry
      shell = Rubik::REPL::Shell.new(config: config, output: output, root_dir: temp_dir, parts: parts)

      shell.execute_input("görev bir #{'x' * 2000}")
      shell.execute_input("görev iki #{'y' * 2000}")
      shell.execute_input("görev üç #{'w' * 2000}")

      window = shell.conversation_history
      assert_equal 5, window.size, "summary marker plus the 4-entry min-entries floor (2 pairs)"
      assert_includes window.first[:content], "<compacted_summary", "trimmed facts survive as a summary marker"
      assert_equal "görev iki #{'y' * 2000}", window[1][:content], "oldest pair is dropped first"
      assert_equal "answer", window.last[:content], "newest assistant answer survives"
    ensure
      shell&.stop
      FileUtils.remove_entry(temp_dir) if temp_dir && File.exist?(temp_dir)
      FileUtils.remove_entry(temp_home) if temp_home && File.exist?(temp_home)
    end
  end

  # Issue #635: the trim path must carry a provenance summary forward so
  # facts learned early in a long session do not vanish silently.
  class TrimHarness
    include Rubik::REPL::TurnRecorder

    attr_accessor :conversation_history

    Registry = Struct.new(:limit) do
      def effective_input_limit_for(_provider, _name) = limit
    end

    def initialize(window, ceiling)
      @conversation_history = window
      @llm_registry = Registry.new(ceiling)
    end

    def current_model_spec = { "provider" => "fake", "name" => "model" }
  end

  class RacingTrimHarness < TrimHarness
    attr_accessor :notice_router
  end

  # Issue #557: a notice appended by the bus thread just before the trim's
  # critical section must survive the array replacement, not be written to a
  # snapshot taken before the lock.
  def test_trim_keeps_notice_injected_before_the_critical_section
    harness = RacingTrimHarness.new(build_pairs(25), nil)
    notice = { role: "user", content: "<subagent_notifications>late notice</subagent_notifications>" }
    mutex = Object.new
    mutex.define_singleton_method(:synchronize) do |&block|
      harness.conversation_history << notice
      block.call
    end
    router = Object.new
    router.define_singleton_method(:subagent_notices_mutex) { mutex }
    harness.notice_router = router

    harness.trim_conversation_window!

    assert_includes harness.conversation_history, notice
  end

  def test_trim_assigns_conversation_history_inside_mutex_critical_section
    harness = RacingTrimHarness.new(build_pairs(25), nil)
    original_array = harness.conversation_history
    replaced_inside_lock = false
    mutex = Object.new
    mutex.define_singleton_method(:synchronize) do |&block|
      result = block.call
      replaced_inside_lock = !harness.conversation_history.equal?(original_array)
      result
    end
    router = Object.new
    router.define_singleton_method(:subagent_notices_mutex) { mutex }
    harness.notice_router = router

    harness.trim_conversation_window!

    assert replaced_inside_lock, "@conversation_history must be replaced inside subagent_notices_mutex"
  end

  def test_merge_turn_tool_history_synchronizes_under_subagent_notices_mutex
    harness = RacingTrimHarness.new([{ role: "user", content: "hi" }], nil)
    lock_calls = 0
    mutex = Object.new
    mutex.define_singleton_method(:synchronize) do |&block|
      lock_calls += 1
      block.call
    end
    router = Object.new
    router.define_singleton_method(:subagent_notices_mutex) { mutex }
    harness.notice_router = router

    turn_history = [
      { role: "user", content: "hi" },
      { role: "assistant", content: nil, tool_calls: [{ id: "c1", tool: "read_file" }] },
      { role: "tool", tool_call_id: "c1", content: "tool output" }
    ]
    assert_equal true, harness.merge_turn_tool_history!(turn_history)
    assert_operator lock_calls, :>=, 2, "merge_turn_tool_history! and trim_conversation_window! must both synchronize"
    assert_equal "tool", harness.conversation_history.last[:role]
  end

  def test_trim_history_to_budget_never_splits_atomic_tool_units
    hist = [
      { role: "user", content: "start" },
      { role: "assistant", content: nil, tool_calls: [{ id: "c1", tool: "t1" }, { id: "c2", tool: "t2" }] },
      { role: "tool", tool_call_id: "c1", content: "r1" },
      { role: "tool", tool_call_id: "c2", content: "r2" },
      { role: "user", content: "next" },
      { role: "assistant", content: "done" }
    ]
    out = Rubik::Prompt::ContextCompactor.trim_history_to_budget(hist, ceiling: 10_000, max_entries: 4)
    assert_equal(["user", "assistant"], out.map { |m| m[:role] })
    assert_equal "next", out.first[:content]
  end

  def test_trim_conversation_window_drops_single_remaining_orphan_tool_before_summary
    single_orphan = [{ role: "tool", tool_call_id: "orphan", content: "stale" }]
    harness = TrimHarness.new(single_orphan, 10_000)
    harness.trim_conversation_window!

    refute(harness.conversation_history.any? { |m| m[:role] == "tool" })
    assert_equal 1, harness.conversation_history.size
    assert_includes harness.conversation_history.first[:content], '<compacted_summary count="1"'

    trimmed = Rubik::Prompt::ContextCompactor.trim_history_to_budget(
      [{ role: "user", content: "old" }, { role: "tool", tool_call_id: "orphan", content: "stale" }],
      ceiling: 1, max_entries: 1
    )
    assert_empty trimmed
  end

  def test_record_turn_outcome_appends_pair_under_subagent_notices_mutex
    harness = RacingTrimHarness.new([], nil)
    lock_calls = 0
    pair_appended_inside_lock = false
    mutex = Object.new
    mutex.define_singleton_method(:synchronize) do |&block|
      lock_calls += 1
      before_size = harness.conversation_history.size
      result = block.call
      pair_appended_inside_lock = true if lock_calls == 1 && harness.conversation_history.size == before_size + 2
      result
    end
    router = Object.new
    router.define_singleton_method(:subagent_notices_mutex) { mutex }
    harness.notice_router = router

    harness.record_turn_outcome!("hello", "world")

    assert pair_appended_inside_lock, "record_turn_outcome! must append user/assistant pair inside subagent_notices_mutex"
    assert_operator lock_calls, :>=, 2
  end

  def test_trim_merges_markers_from_other_compaction_paths
    window = build_pairs(25)
    window.insert(2, { role: "user", content: '<compacted_summary count="7" />' })
    harness = TrimHarness.new(window, nil)

    harness.trim_conversation_window!

    summaries = harness.conversation_history.select { |row| row[:content].to_s.include?("<compacted_summary") }
    assert_equal 1, summaries.size, "markers from all compaction paths merge into one"
    assert_includes summaries.first[:content], 'count="17"'
  end

  # Issue #918: compacted-summary markers carried as block content merge
  # with the same count arithmetic as string markers.
  def test_trim_merges_block_compacted_summary_markers
    window = build_pairs(25)
    window.insert(2, { role: "user", content: [{ "type" => "text", "text" => '<compacted_summary count="7" />' }] })
    harness = TrimHarness.new(window, nil)

    harness.trim_conversation_window!

    summaries = harness.conversation_history.select { |row| row[:content].to_s.include?("<compacted_summary") }
    assert_equal 1, summaries.size, "block markers from other compaction paths merge into one"
    assert_includes summaries.first[:content], 'count="17"'
  end

  def test_trim_summary_survives_repeated_trims_in_a_long_session
    harness = TrimHarness.new(build_pairs(25), nil)
    harness.trim_conversation_window!

    window = harness.conversation_history
    assert_equal Rubik::Prompt::ContextCompactor::DEFAULT_MAX_CONVERSATION_ENTRIES + 1, window.size
    assert_equal "user", window.first[:role]
    assert_includes window.first[:content], '<compacted_summary count="10"'
    assert_equal "q5", window[1][:content], "retained window starts after the dropped turns"
    assert_equal "a24", window.last[:content], "newest turn survives"

    2.times do |i|
      harness.conversation_history << { role: "user", content: "extra q#{i}" }
      harness.conversation_history << { role: "assistant", content: "extra a#{i}" }
      harness.trim_conversation_window!
    end

    window = harness.conversation_history
    summaries = window.select { |row| row[:content].to_s.include?("<compacted_summary") }
    assert_equal 1, summaries.size, "one growing summary replaces the previous marker"
    assert_includes summaries.first[:content], '<compacted_summary count="14"'
    assert_equal Rubik::Prompt::ContextCompactor::DEFAULT_MAX_CONVERSATION_ENTRIES + 1, window.size
    assert_equal "extra a1", window.last[:content]
  end

  private

  def build_pairs(count)
    Array.new(count) { |i| [{ role: "user", content: "q#{i}" }, { role: "assistant", content: "a#{i}" }] }.flatten
  end
end
