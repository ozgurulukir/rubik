# frozen_string_literal: true

require_relative "../test_helper"
require "stringio"

# Plan 85 — Tool Bağlam Netliği ve Devam Sürekliliği.
# Kök neden: turn içi @history'deki tool ara adımları conversation_history'ye hiç
# akmıyordu; continue'da model bağlamı göremediği için sıfırdan keşfe başlıyordu.
# Bu dosya D-1/D-2/D-3/D-5/D-7 davranışlarını test eder.
class TestToolContextContinuity < Minitest::Test
  # ── D-1: OllamaFormatter tool prefix'i ──────────────────────────────
  def test_ollama_formatter_adds_tool_result_prefix
    formatter = Rubik::LLM::OllamaFormatter.new
    msgs = [{ role: "tool", tool_name: "list_files", content: "<tool_result tool='list_files'>...</tool_result>" }]

    formatted = formatter.format_messages(msgs)

    assert_equal "user", formatted[0]["role"]
    assert_includes formatted[0]["content"], "[Tool result: list_files]"
    assert_includes formatted[0]["content"], "<tool_result tool='list_files'>"
  end

  def test_ollama_formatter_default_label_when_no_tool_name
    formatter = Rubik::LLM::OllamaFormatter.new
    msgs = [{ role: "tool", content: "Search results" }]

    formatted = formatter.format_messages(msgs)

    assert_includes formatted[0]["content"], "[Tool result: Tool]"
  end

  # ── D-5: OpenAIFormatter tool_native flag'i ─────────────────────────
  def test_openai_formatter_tool_native_default_keeps_tool_role
    formatter = Rubik::LLM::OpenAIFormatter.new # varsayılan tool_native: true
    msgs = [{ role: "tool", tool_call_id: "c1", content: "ok" }]

    formatted = formatter.format_messages(msgs)

    assert_equal "tool", formatted[0]["role"]
    assert_equal "c1", formatted[0]["tool_call_id"]
  end

  def test_openai_formatter_tool_native_false_uses_user_prefix
    formatter = Rubik::LLM::OpenAIFormatter.new(tool_native: false)
    msgs = [{ role: "tool", tool_name: "read_file", content: "data" }]

    formatted = formatter.format_messages(msgs)

    assert_equal "user", formatted[0]["role"]
    assert_equal "[Tool result: read_file]\ndata", formatted[0]["content"]
  end

  def test_openai_compatible_provider_passes_tool_native_false_to_formatter
    provider = Rubik::LLM::OpenAICompatibleProvider.new(tool_native: false)
    assert_equal false, provider.formatter.tool_native

    # config'den tool_native:false geldiğinde fetch false'u korur (truthy bug yok)
    provider2 = Rubik::LLM::OpenAICompatibleProvider.new(tool_native: false, model: "m")
    refute provider2.formatter.tool_native
  end

  # ── D-2: ActivityLog kronolojik özet ────────────────────────────────
  def test_activity_log_chronological_summary_keeps_per_call_order
    log = Rubik::Orchestrator::ActivityLog.new
    log.record("list_files", {}, :ok)
    log.record("read_file", {}, :ok)
    log.record("read_file", {}, :ok)

    summary = log.chronological_summary

    # read_file iki kez AYRI satırda görünür — @entries per-call sırayı korur.
    assert_equal 3, summary.lines.count
    assert_includes summary, "1. list_files"
    assert_includes summary, "2. read_file"
    assert_includes summary, "3. read_file"
  end

  def test_activity_log_chronological_summary_truncates_with_more_marker
    log = Rubik::Orchestrator::ActivityLog.new
    log.record("list_files", {}, :ok)
    log.record("read_file", {}, :ok)
    log.record("write_file", {}, :ok)

    summary = log.chronological_summary(max_entries: 2)

    assert_includes summary, "... (1 earlier calls omitted)"
    assert_equal 3, summary.lines.count # 2 satır + dropped-count marker
    refute_includes summary, "3. write_file"
  end

  def test_activity_log_chronological_summary_empty_when_no_calls
    log = Rubik::Orchestrator::ActivityLog.new
    assert_equal "", log.chronological_summary
  end

  # ── D-3 + D-7: Shell entegrasyonu (gerçek Shell + stub router) ──────
  def setup
    @temp_dir = Dir.mktmpdir("rubik_ctx_cont")
    @temp_home = Dir.mktmpdir("rubik_ctx_home")
    @config = Rubik::Config.new(root_dir: @temp_dir, home_dir: @temp_home)
    @output = StringIO.new
    @shell = Rubik::REPL::Shell.new(config: @config, output: @output, root_dir: @temp_dir)
  end

  def teardown
    @shell&.stop
    FileUtils.remove_entry(@temp_dir) if @temp_dir && File.exist?(@temp_dir)
    FileUtils.remove_entry(@temp_home) if @temp_home && File.exist?(@temp_home)
  end

  # ── D-7: merge_turn_tool_history! doğrudan ──────────────────────────
  def test_merge_turn_tool_history_appends_tool_messages
    turn_history = [
      { role: "user", content: "list files" },
      { role: "assistant", content: nil, tool_calls: [{ tool: "list_files" }] },
      { role: "tool", tool_name: "list_files", content: "<files>" }
    ]

    result = @shell.merge_turn_tool_history!(turn_history, max_entries: 5)

    assert result
    contents = @shell.conversation_history.map { |m| m[:role] }
    assert_includes contents, "tool"
  end

  def test_merge_turn_tool_history_respects_max_entries
    # Gerçek dünyada conversation_history her turn'ün user mesajıyla başlar;
    # tool mesajları ondan sonra concat edilir. Trim, lead'deki user'ı korur.
    @shell.record_turn_outcome!("do work", "assistant reply")
    turn_history = 5.times.flat_map do |i|
      [
        { role: "assistant", content: nil, tool_calls: [{ id: "c#{i}", tool: "t#{i}" }] },
        { role: "tool", tool_call_id: "c#{i}", tool_name: "t#{i}", content: "x" }
      ]
    end

    @shell.merge_turn_tool_history!(turn_history, max_entries: 4)

    tools = @shell.conversation_history.select { |m| m[:role] == "tool" }
    names = tools.map { |m| m[:tool_name] }
    assert_equal 2, tools.size
    # Turn'in EN SON araç adımları atomik (assistant+tool) birim olarak kalmalı.
    assert_equal ["t3", "t4"], names
  end

  def test_merge_turn_tool_history_keeps_last_entries_not_first_when_over_limit
    @shell.record_turn_outcome!("do work", "assistant reply")
    turn_history = [
      { role: "user", content: "do work" },
      { role: "assistant", content: nil, tool_calls: [{ id: "e1", tool: "early_call" }] },
      { role: "tool", tool_call_id: "e1", tool_name: "early_tool", content: "EARLY" },
      { role: "assistant", content: nil, tool_calls: [{ id: "m1", tool: "mid_call" }, { id: "m2", tool: "late_call" }] },
      { role: "tool", tool_call_id: "m1", tool_name: "middle_tool", content: "MIDDLE" },
      { role: "tool", tool_call_id: "m2", tool_name: "late_tool", content: "LATE" }
    ]

    @shell.merge_turn_tool_history!(turn_history, max_entries: 3)

    tools = @shell.conversation_history.select { |m| m[:role] == "tool" }
    names = tools.map { |m| m[:tool_name] }
    assert_equal ["middle_tool", "late_tool"], names
    refute_includes names, "early_tool"
    merged_slice = @shell.conversation_history[-3..]
    assert_equal(["assistant", "tool", "tool"], merged_slice.map { |m| m[:role] })
  end

  def test_merge_turn_tool_history_never_splits_parallel_unit_exceeding_max_entries
    @shell.record_turn_outcome!("do work", "assistant reply")
    turn_history = [
      { role: "user", content: "do work" },
      { role: "assistant", content: nil, tool_calls: [{ id: "c1", tool: "t1" }, { id: "c2", tool: "t2" }, { id: "c3", tool: "t3" }] },
      { role: "tool", tool_call_id: "c1", tool_name: "t1", content: "1" },
      { role: "tool", tool_call_id: "c2", tool_name: "t2", content: "2" },
      { role: "tool", tool_call_id: "c3", tool_name: "t3", content: "3" }
    ]

    result = @shell.merge_turn_tool_history!(turn_history, max_entries: 2)

    assert_equal false, result
    refute(@shell.conversation_history.any? { |m| m[:role] == "tool" })
  end

  def test_merge_turn_tool_history_drops_leading_orphan_tool_rows
    @shell.record_turn_outcome!("do work", "assistant reply")
    turn_history = [
      { role: "tool", tool_call_id: "orphan", tool_name: "orphan", content: "stale" },
      { role: "assistant", content: nil, tool_calls: [{ id: "c1", tool: "real" }] },
      { role: "tool", tool_call_id: "c1", tool_name: "real", content: "fresh" }
    ]

    result = @shell.merge_turn_tool_history!(turn_history, max_entries: 5)

    assert result
    tools = @shell.conversation_history.select { |m| m[:role] == "tool" }
    assert_equal(["real"], tools.map { |m| m[:tool_name] })
  end

  # Issue #1302: interrupted turns can leave unanswered assistant(tool_calls)
  # units in turn_history; merge_turn_tool_history! closes each missing slot
  # with a deterministic interrupted tool result before enforcing max_entries.
  def test_merge_turn_tool_history_synthesizes_result_for_interrupted_single_call
    @shell.record_turn_outcome!("do work", "[Turn cancelled by user (^C)]")
    turn_history = [
      { role: "user", content: "do work" },
      { role: "assistant", content: nil, tool_calls: [{ id: "c1", tool: "run_command" }] }
    ]

    result = @shell.merge_turn_tool_history!(turn_history, max_entries: 5)

    assert result
    merged = @shell.conversation_history[-2..]
    assert_equal(["assistant", "tool"], merged.map { |m| m[:role] })
    assert_equal "c1", merged[1][:tool_call_id]
    assert_equal "run_command", merged[1][:tool_name]
    assert_equal :error, merged[1][:status]
    assert_equal Rubik::Text::HistoryWindow::INTERRUPTED_TOOL_RESULT_CONTENT, merged[1][:content]
    # Live turn_history must not be mutated in place.
    assert_equal 2, turn_history.size
  end

  def test_merge_turn_tool_history_completes_partial_parallel_batch_and_is_idempotent
    @shell.record_turn_outcome!("do work", "[Turn cancelled by user (^C)]")
    turn_history = [
      { role: "user", content: "do work" },
      { role: "assistant", content: nil, tool_calls: [{ id: "c1", tool: "t1" }, { id: "c2", tool: "t2" }] },
      { role: "tool", tool_call_id: "c1", tool_name: "t1", content: "ok-1" }
    ]

    assert @shell.merge_turn_tool_history!(turn_history, max_entries: 5)
    merged = @shell.conversation_history[-3..]
    assert_equal(["assistant", "tool", "tool"], merged.map { |m| m[:role] })
    assert_equal(["c1", "c2"], merged[1..].map { |m| m[:tool_call_id] })
    assert_equal "ok-1", merged[1][:content]
    assert_equal :error, merged[2][:status]

    assert_equal merged, Rubik::Text::HistoryWindow.complete_tool_unit(merged)
  end

  def test_merge_turn_tool_history_skips_completed_parallel_unit_over_max_entries
    @shell.record_turn_outcome!("do work", "[Turn cancelled by user (^C)]")
    turn_history = [
      { role: "assistant", content: nil, tool_calls: [{ id: "c1", tool: "t1" }, { id: "c2", tool: "t2" }] },
      { role: "tool", tool_call_id: "c1", tool_name: "t1", content: "ok-1" }
    ]

    result = @shell.merge_turn_tool_history!(turn_history, max_entries: 2)

    assert_equal false, result
    refute(@shell.conversation_history.any? { |m| m[:role] == "tool" })
  end

  def test_merge_turn_tool_history_completes_full_unanswered_parallel_batch
    @shell.record_turn_outcome!("do work", "[Turn cancelled by user (^C)]")
    turn_history = [
      { role: "assistant", content: nil, tool_calls: [{ id: "c1", tool: "t1" }, { id: "c2", tool: "t2" }] }
    ]

    assert @shell.merge_turn_tool_history!(turn_history, max_entries: 5)
    merged = @shell.conversation_history[-3..]
    assert_equal(["assistant", "tool", "tool"], merged.map { |m| m[:role] })
    assert_equal(["c1", "c2"], merged[1..].map { |m| m[:tool_call_id] })
  end

  def test_merge_turn_tool_history_completes_non_trailing_incomplete_unit
    @shell.record_turn_outcome!("do work", "[Turn failed: timeout]")
    turn_history = [
      { role: "assistant", content: nil, tool_calls: [{ id: "c1", tool: "t1" }] },
      { role: "user", content: "<turn_resumed reason=\"llm_error_recovery\" />" },
      { role: "assistant", content: nil, tool_calls: [{ id: "c2", tool: "t2" }] },
      { role: "tool", tool_call_id: "c2", tool_name: "t2", content: "ok-2" }
    ]

    assert @shell.merge_turn_tool_history!(turn_history, max_entries: 10)
    merged = @shell.conversation_history[-4..]
    assert_equal(["assistant", "tool", "assistant", "tool"], merged.map { |m| m[:role] })
    assert_equal(["c1", "c2"], merged.select { |m| m[:role] == "tool" }.map { |m| m[:tool_call_id] })
  end

  def test_merge_turn_tool_history_drops_mismatched_tool_row_inside_unit
    @shell.record_turn_outcome!("do work", "[Turn cancelled by user (^C)]")
    turn_history = [
      { role: "assistant", content: nil, tool_calls: [{ id: "c1", tool: "t1" }] },
      { role: "tool", tool_call_id: "wrong", tool_name: "wrong", content: "stale" }
    ]

    assert @shell.merge_turn_tool_history!(turn_history, max_entries: 5)
    merged = @shell.conversation_history[-2..]
    assert_equal(["assistant", "tool"], merged.map { |m| m[:role] })
    assert_equal "c1", merged[1][:tool_call_id]
    assert_equal :error, merged[1][:status]
  end

  # Issue #967/#969: junk-only, empty, scalar, and malformed-inside
  # tool_calls carry no calls — those assistant rows must not be copied
  # into conversation_history on raw truthiness ([] is truthy in Ruby).
  def test_merge_turn_tool_history_skips_junk_tool_calls_shapes
    turn_history = [
      { role: "assistant", content: "a", tool_calls: [42] },
      { role: "assistant", content: "b", tool_calls: [] },
      { role: "assistant", content: "c", tool_calls: 42 },
      { role: "assistant", content: "d", tool_calls: [{}] },
      { role: "assistant", content: "e", tool_calls: [{ "tool" => "calc" }] }
    ]

    result = @shell.merge_turn_tool_history!(turn_history, max_entries: 5)

    assert result
    merged = @shell.conversation_history.select { |m| m[:role] == "assistant" }
    assert_equal(["e"], merged.map { |m| m[:content] })
  end

  def test_merge_turn_tool_history_no_op_when_disabled_by_config
    @config.set("context.merge_turn_tool_history", false)
    turn_history = [{ role: "tool", tool_name: "run_command", content: "out" }]

    result = @shell.merge_turn_tool_history!(turn_history)

    assert_equal false, result
    refute(@shell.conversation_history.any? { |m| m[:role] == "tool" })
  end

  # ── Hata-yolu merge (2026-11-16): hata/iptal rescue gövdeleri turn içi
  # tool adımlarını conversation_history'ye taşımazdı; "devam et" sonrası
  # model araziyi 15 satırlık kronikten yeniden keşfediyordu. merge
  # çağrısının üç rescue gövdesinde de wiring'i pinlenir.
  def test_llm_error_handler_merges_turn_tool_history
    turn_history = [
      { role: "user", content: "work" },
      { role: "assistant", content: nil, tool_calls: [{ tool: "t1" }] },
      { role: "tool", tool_name: "t1", content: "terrain state" }
    ]
    orchestrator = stub_orchestrator(Rubik::Orchestrator::ActivityLog.new, history: turn_history)

    @shell.handle_llm_client_error!("task", Rubik::LLM::ClientError.new("Net::ReadTimeout", transient: true), orchestrator)

    tools = @shell.conversation_history.select { |m| m[:role] == "tool" }
    assert_equal(["t1"], tools.map { |m| m[:tool_name] })
    # Hata kaydı da yapılmış olmalı (merge, kaydı MASKELMEMELİ).
    assert(@shell.conversation_history.any? { |m| m[:role] == "assistant" && m[:content].to_s.include?("[Turn failed: Net::ReadTimeout]") })
  end

  def test_unexpected_error_handler_merges_turn_tool_history
    turn_history = [
      { role: "user", content: "task" },
      { role: "assistant", content: nil, tool_calls: [{ id: "c1", tool: "run_command" }] },
      { role: "tool", tool_call_id: "c1", tool_name: "run_command", content: "out" }
    ]
    orchestrator = stub_orchestrator(Rubik::Orchestrator::ActivityLog.new, history: turn_history)

    @shell.handle_unexpected_error!("task", StandardError.new("boom"), orchestrator)

    tools = @shell.conversation_history.select { |m| m[:role] == "tool" }
    assert_equal(["run_command"], tools.map { |m| m[:tool_name] })
    assert(@shell.conversation_history.any? { |m| m[:role] == "assistant" && m[:content].to_s.include?("[Turn failed: StandardError: boom]") })
  end

  def test_interrupt_handler_merges_turn_tool_history
    turn_history = [
      { role: "user", content: "task" },
      { role: "assistant", content: nil, tool_calls: [{ id: "c1", tool: "read_file" }] },
      { role: "tool", tool_call_id: "c1", tool_name: "read_file", content: "partial" }
    ]
    orchestrator = stub_orchestrator(Rubik::Orchestrator::ActivityLog.new, history: turn_history)

    @shell.handle_interrupted_free_text!("task", nil, orchestrator)

    tools = @shell.conversation_history.select { |m| m[:role] == "tool" }
    assert_equal(["read_file"], tools.map { |m| m[:tool_name] })
    assert(@shell.conversation_history.any? { |m| m[:role] == "assistant" && m[:content].to_s.include?("[Turn cancelled by user (^C)]") })
  end

  def test_error_handlers_survive_nil_orchestrator
    # Route/display aşamasında ölen turn'de orchestrator henüz kurulmamıştır.
    @shell.handle_llm_client_error!("task", Rubik::LLM::ClientError.new("early boom", transient: true), nil)
    @shell.handle_unexpected_error!("task", StandardError.new("early"), nil)

    assert(@shell.conversation_history.any? { |m| m[:role] == "assistant" && m[:content].to_s.include?("[Turn failed: early boom]") })
  end

  # ── D-3: record_failed_turn! kronoloji ekleme ───────────────────────
  def test_record_failed_turn_includes_tool_calls_made_when_chronicle_present
    activity = Rubik::Orchestrator::ActivityLog.new
    activity.record("list_files", {}, :ok)
    activity.record("read_file", {}, :ok)
    orchestrator = stub_orchestrator(activity)

    @shell.record_failed_turn!("look at files", "incomplete", "Empty response from model", orchestrator)

    hist = @shell.conversation_history
    assert_includes hist[1][:content], "[Turn incomplete: Empty response from model]"
    assert_includes hist[1][:content], "Tool calls made:"
    assert_includes hist[1][:content], "1. list_files"
  end

  def test_record_failed_turn_skips_tool_calls_made_when_chronicle_empty
    activity = Rubik::Orchestrator::ActivityLog.new
    orchestrator = stub_orchestrator(activity)

    @shell.record_failed_turn!("look at files", "incomplete", "boom", orchestrator)

    refute_includes @shell.conversation_history[1][:content], "Tool calls made:"
  end

  def test_record_failed_turn_preserves_existing_prefix_and_disables_chronicle
    @config.set("context.tool_chronicle_in_history", false)
    activity = Rubik::Orchestrator::ActivityLog.new
    activity.record("read_file", { "path" => "a.rb" }, :ok)
    orchestrator = stub_orchestrator(activity)

    @shell.record_failed_turn!("read x", "failed", "err", orchestrator)

    content = @shell.conversation_history[1][:content]
    # D-3 1. düzeltme: mevcut metin aynen korunur
    assert_includes content, "Partial progress before this outcome:"
    # chronicle kapalıyken "Tool calls made:" eklenmez
    refute_includes content, "Tool calls made:"
    # ama özet (summary) yine de korunur
    assert_includes content, "Tools used:"
  end

  private

  def stub_orchestrator(activity, history: nil)
    obj = Object.new
    obj.define_singleton_method(:activity) { activity }
    obj.define_singleton_method(:buffer_manager) { nil }
    obj.define_singleton_method(:history) { history } if history
    obj
  end
end
