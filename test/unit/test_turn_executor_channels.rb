# frozen_string_literal: true

require_relative "../test_helper"

# Shared two-channel scenarios (the agent-turn-executor plan): the same
# scripted provider sequence runs through the user channel (full Loop#run)
# and the subagent channel (synchronous step loop), and both must observe
# the shared TurnExecutor invariants — one tool-row dictionary, canonical
# finish detection, per-channel emergency-compaction announce.
class TestTurnExecutorChannels < Minitest::Test
  include Rubik::TestSupport::TurnScenarioHarness

  def setup
    @ws_root = mint_test_root
  end

  def teardown
    remove_temp_dir(@ws_root) if @ws_root
  end

  def tool_call_then_finish
    [
      Rubik::LLM::Response.new(text: "reading the note", tool_calls: [{ "tool" => "read_file", "args" => { "path" => "note.txt" } }]),
      Rubik::LLM::Response.new(text: '{"tool": "finish", "args": { "message": "scenario done" }}')
    ]
  end

  def test_both_channels_write_the_same_canonical_tool_row_for_a_scripted_call
    File.write(File.join(@ws_root, "note.txt"), "shared scenario")
    obs = run_scripted_through_both_channels(root_dir: @ws_root, responses: tool_call_then_finish)

    user_rows = obs.user_loop.history.select { |m| m[:role] == "tool" }
    assert_equal 2, user_rows.size, "read_file plus the pairing finish row on the user channel (issue #548)"
    assert_equal(["read_file", "finish"], user_rows.map { |r| r[:tool_name] })

    subagent_rows = obs.subagent.history.select { |m| m[:role] == "tool" }
    assert_equal 2, subagent_rows.size, "read_file plus the pairing finish row on the subagent channel (issue #593)"
    assert_equal(["read_file", "finish"], subagent_rows.map { |r| r[:tool_name] })
    [user_rows.first, subagent_rows.first].each do |row|
      assert_equal Rubik::Orchestrator::ToolHistory::ROW_KEYS, row.keys, "the canonical row on both channels"
      assert_equal "read_file", row[:tool_name]
      assert_equal :ok, row[:status]
      assert_kind_of Float, row[:duration_ms]
      assert row[:tool_call_id].to_s.start_with?("call_"), "channel-minted persistent id"
      assert_includes row[:content], "shared scenario"
    end
  end

  def test_both_channels_canonicalize_finish_through_the_registry
    obs = run_scripted_through_both_channels(root_dir: @ws_root, responses: tool_call_then_finish)

    assert obs.user_result[:ok], "the user channel completes via the finish tool"
    assert_equal :completed, obs.subagent.state, "the subagent completes via the finish tool"
    assert_equal "scenario done", obs.subagent.result
    assert obs.user_loop.history.any? { |m| m[:role] == "tool" && m[:tool_name] == "finish" },
           "user-channel finish now writes its pairing tool row (issue #548)"
    finish_row = obs.subagent.history.find { |m| m[:role] == "tool" && m[:tool_name] == "finish" }
    assert finish_row, "subagent finish writes its pairing tool row before complete_turn! (issue #593)"
    finish_use = obs.subagent.history.flat_map { |m| Array(m[:tool_calls]) }.compact.find { |tc| tc["tool"] == "finish" }
    assert finish_use, "the assistant row carrying the finish tool_use was recorded"
    assert_equal finish_use["id"], finish_row[:tool_call_id], "finish tool_use and tool row pair on the subagent channel"
  end

  def test_both_channels_recover_from_context_overflow_via_their_own_announce_channel
    overflow_then_finish = [
      StandardError.new("maximum context length exceeded"),
      Rubik::LLM::Response.new(text: '{"tool": "finish", "args": { "message": "recovered" }}')
    ]
    user_events = []
    user_loop = build_user_loop(root_dir: @ws_root, responses: overflow_then_finish, max_steps: 6, on_step: ->(e) { user_events << e })
    user_loop.run("overflow recovery scenario")

    compact_event = user_events.find { |e| e[:type] == :emergency_compact }
    refute_nil compact_event, "the user channel announces on the on_step :emergency_compact event"
    assert_includes compact_event[:reason], "maximum context length"
    refute_nil compact_event[:layer]

    bus = Rubik::EventBus.new
    compacted_payloads = []
    bus.subscribe(Rubik::Orchestrator::Subagent::Notices::COMPACTED_EVENT) { |p| compacted_payloads << p }
    subagent = build_subagent(root_dir: @ws_root, responses: overflow_then_finish, max_steps: 6)
    subagent.instance_variable_set(:@event_bus, bus)
    subagent.execute_steps_with_provider

    assert_equal 1, compacted_payloads.size, "the subagent channel announces on the bus COMPACTED_EVENT"
    assert_includes compacted_payloads.first[:reason], "maximum context length"
    refute_nil compacted_payloads.first[:layer]
  end

  def test_both_channels_nudge_then_fail_on_repeated_empty_responses
    empty_twice = [Rubik::LLM::Response.new(text: ""), Rubik::LLM::Response.new(text: "")]
    obs = run_scripted_through_both_channels(root_dir: @ws_root, responses: empty_twice)

    user_nudges = obs.user_loop.history.select { |m| m[:role] == "user" && m[:content].include?("Your last response was empty") }
    assert_equal 1, user_nudges.size, "the user channel nudges once, then fails on the second strike"
    refute obs.user_result[:ok]
    assert_equal "Empty response from model", obs.user_result[:error]

    subagent_nudges = obs.subagent.history.select { |m| m[:role] == "user" && m[:content].include?("Your last response was empty") }
    assert_equal 1, subagent_nudges.size, "the subagent channel nudges once, then fails on the second strike"
    assert_equal :failed, obs.subagent.state, "a subagent can no longer complete with an empty result"
    assert_equal "Empty response from model (2 consecutive)", obs.subagent.last_error
  end

  def test_subagent_empty_strike_failure_lands_the_outcome_through_the_real_worker
    # End-to-end: the soft failure (a channel terminal, not an exception)
    # must still run run_execution_cycle's normal-path choreography —
    # state sync and transcript save — not just flip the state flag.
    empty_twice = [Rubik::LLM::Response.new(text: ""), Rubik::LLM::Response.new(text: "")]
    subagent = build_subagent(root_dir: @ws_root, responses: empty_twice, max_steps: 6)
    subagent.start_async

    deadline = Time.now + 5
    sleep 0.02 while !subagent.terminal_and_settled? && Time.now < deadline

    assert_predicate subagent, :failed?
    assert_equal "Empty response from model (2 consecutive)", subagent.last_error
    assert File.exist?(subagent.transcript_uri), "the transcript must be saved on the soft-failure path"
  end

  # =========================================================================
  # Subagent behavior deltas (agent-turn-executor Phase 4)
  # =========================================================================

  def test_subagent_executes_a_json_text_tool_call_without_native_function_calling
    File.write(File.join(@ws_root, "note.txt"), "fallback reached")
    json_text_turn = Rubik::LLM::Response.new(text: '```json\n{"tool": "read_file", "args": {"path": "note.txt"}}\n```')
    obs = run_scripted_through_both_channels(root_dir: @ws_root, responses: [json_text_turn])

    assert_equal :completed, obs.subagent.state
    tool_row = obs.subagent.history.find { |m| m[:role] == "tool" }
    refute_nil tool_row, "the shared normalizer must parse a non-native model's JSON tool reply"
    assert_equal "read_file", tool_row[:tool_name]
    assert_includes tool_row[:content], "fallback reached"
  end

  def test_subagent_finish_via_unregistered_case_variant_is_canonicalized
    # The registry has no "Finish" entry — registry-canonical detection must
    # downcase the unresolved name to finish, not dispatch an unknown tool.
    variant_finish = Rubik::LLM::Response.new(text: '{"tool": "Finish", "args": { "message": "cased finish" }}')
    obs = run_scripted_through_both_channels(root_dir: @ws_root, responses: [variant_finish])

    assert_equal :completed, obs.subagent.state
    assert_equal "cased finish", obs.subagent.result
    rows = obs.subagent.history.select { |m| m[:role] == "tool" }
    assert_equal 1, rows.size, "exactly the pairing finish row — no unknown-tool refusal (issue #593)"
    assert_equal "finish", rows.first[:tool_name]
    assert_equal :ok, rows.first[:status]
  end

  def test_finish_detection_falls_back_to_name_for_declaration_less_registries
    # Duck-typed registries can resolve plain objects with no Declaration
    # (hence no terminal?): the name compare must still complete the turn,
    # otherwise the loop waits forever on a finish it never recognized.
    # (Regression: a terminal:-flag-only finish_call? once returned false
    # here and hung TestTurnExecutorChannels.)
    plain_finish = Struct.new(:name).new("finish")
    stub_registry = Object.new
    stub_registry.define_singleton_method(:get) { |_name| plain_finish }

    assert Rubik::Orchestrator::TurnExecutor.finish_call?(stub_registry, { "tool" => "finish", "args" => {} }),
           "a resolved name-carrying 'finish' object without terminal? must be detected"

    non_finish = Struct.new(:name).new("read_file")
    stub_registry.define_singleton_method(:get) { |_name| non_finish }
    refute Rubik::Orchestrator::TurnExecutor.finish_call?(stub_registry, { "tool" => "read_file", "args" => {} })
  end

  def test_subagent_json_text_fallback_handles_struct_mock_providers
    # Struct providers expose #content (not #text) and a raw tool_calls
    # array without the Response predicate — the channel adapter must serve
    # both. The first turn's content is a JSON tool call (no native calls).
    json_struct = Struct.new(:content, :tool_calls).new(
      '{"tool": "read_file", "args": {"path": "note.txt"}}', []
    )
    Rubik::Buffer::Manager.new(root_dir: @ws_root)
    File.write(File.join(@ws_root, "note.txt"), "struct fallback")
    inst = Rubik::TestSupport::TurnScenarioHarness.build_subagent(
      root_dir: @ws_root,
      responses: [json_struct, Rubik::LLM::Response.new(text: "done reading")],
      max_steps: 6
    )
    inst.execute_steps_with_provider

    tool_row = inst.history.find { |m| m[:role] == "tool" }
    refute_nil tool_row
    assert_equal "read_file", tool_row[:tool_name]
    assert_equal :ok, tool_row[:status]
    assert_equal :completed, inst.state
  end

  def test_subagent_normal_response_resets_the_truncation_strike_count
    inst = Rubik::TestSupport::TurnScenarioHarness.build_subagent(
      root_dir: @ws_root, responses: [], max_steps: 6
    )
    channel = inst.turn_executor.channel
    manager = channel.continuation_manager
    manager.instance_variable_set(:@auto_continue_count, 3)
    assert manager.ceiling_reached?, "setup: the strike ceiling is exhausted"

    channel.final_text(Rubik::LLM::Response.new(text: "a normal answer"), "a normal answer")

    refute manager.ceiling_reached?, "a normal response closes the truncation chain on the subagent channel (issue #678)"
    assert_equal 0, manager.auto_continue_count
    assert_empty manager.continuation_buffer, "resetting strikes must not drop buffered partial text"
  end

  def test_subagent_tool_rows_record_status_and_duration
    File.write(File.join(@ws_root, "note.txt"), "timed row")
    tool_then_finish = [
      Rubik::LLM::Response.new(text: "reading", tool_calls: [{ "tool" => "read_file", "args" => { "path" => "note.txt" } }]),
      Rubik::LLM::Response.new(text: "all read")
    ]
    obs = run_scripted_through_both_channels(root_dir: @ws_root, responses: tool_then_finish)

    row = obs.subagent.history.find { |m| m[:role] == "tool" }
    refute_nil row
    assert_equal :ok, row[:status]
    assert_operator row[:duration_ms], :>=, 0.0
    assert_equal Rubik::Orchestrator::ToolHistory::ROW_KEYS, row.keys

    # An unknown tool records the refusal row as :error (empathetic string
    # preserved; the status field is the new observability signal).
    unknown_then_done = [
      Rubik::LLM::Response.new(text: "", tool_calls: [{ "tool" => "no_such_tool", "args" => {} }]),
      Rubik::LLM::Response.new(text: "giving up")
    ]
    obs2 = run_scripted_through_both_channels(root_dir: @ws_root, responses: unknown_then_done)
    refusal = obs2.subagent.history.find { |m| m[:role] == "tool" }
    assert_equal :error, refusal[:status]
    assert_includes refusal[:content], "is not available in subagent toolset"
  end

  # Issue #919: reasoning blocks persist on tool-bearing assistant rows
  # (replay needs them on the next request) but text-only final rows
  # never carry them on either channel.
  def test_text_only_turns_do_not_persist_reasoning_blocks_on_either_channel
    File.write(File.join(@ws_root, "note.txt"), "shared scenario")
    reasoning = [{ "type" => "thinking", "thinking" => "hmm", "signature" => "sig" }]
    responses = [
      Rubik::LLM::Response.new(text: "reading the note",
                               tool_calls: [{ "tool" => "read_file", "args" => { "path" => "note.txt" } }],
                               reasoning_blocks: reasoning),
      Rubik::LLM::Response.new(text: "all read", reasoning_blocks: reasoning)
    ]
    obs = run_scripted_through_both_channels(root_dir: @ws_root, responses: responses)

    [obs.user_loop.history, obs.subagent.history].each do |history|
      tool_row = history.find { |m| m[:role] == "assistant" && m[:tool_calls] }
      assert_equal reasoning, tool_row[:reasoning_blocks], "tool turns keep reasoning verbatim for replay"

      text_rows = history.select { |m| m[:role] == "assistant" && !m[:tool_calls] }
      refute_empty text_rows
      text_rows.each do |row|
        refute row.key?(:reasoning_blocks), "text-only rows must not persist reasoning blocks"
        refute row.key?("reasoning_blocks")
      end
    end
  end
end
