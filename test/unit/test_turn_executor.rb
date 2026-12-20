# frozen_string_literal: true

require_relative "../test_helper"
require "rubik/orchestrator/turn_executor"
require "rubik/orchestrator/turn_executor/user_channel"

# User-channel scenarios for the shared TurnExecutor spine (the
# agent-turn-executor plan): one provider response → history mutations →
# (nudge | final text | tool dispatch) → turn decision, driven through the
# same seam the production step loop uses (Loop#turn_executor).
class TestTurnExecutor < Minitest::Test
  def setup
    @temp_dir = Dir.mktmpdir("rubik_turn_executor_test")
    @buffer_manager = Rubik::Buffer::Manager.new(root_dir: @temp_dir)
    @registry = Rubik::Tools::Registry.new
    @registry.register(Rubik::Tools::ReadFileTool.new(@buffer_manager))
    @registry.register(Rubik::Tools::WriteFileTool.new(@buffer_manager))
    @registry.register(Rubik::Tools::FinishTool.new)

    @events = []
    @loop = Rubik::Orchestrator::Loop.new(
      provider: Object.new,
      tool_registry: @registry,
      max_steps: 10,
      on_step: ->(event) { @events << event },
      context_limit: 16_000,
      max_output_tokens: 2_000
    )
    @executor = @loop.turn_executor
  end

  def teardown
    FileUtils.rm_rf(@temp_dir)
  end

  def response(text:, raw: nil, thought: nil, tool_calls: nil)
    Rubik::LLM::Response.new(text: text, raw: raw, thought: thought, tool_calls: tool_calls)
  end

  def history_roles
    @loop.history.map { |m| m[:role] }
  end

  def test_empty_response_nudges_once_then_fails_on_second_strike
    first = @executor.call(response(text: ""))
    assert_nil first, "one empty response must nudge and continue"

    nudge = @loop.history.last
    assert_equal "user", nudge[:role]
    assert_equal "Your last response was empty. Continue the task or call the finish tool.", nudge[:content]
    assert_equal 1, @loop.empty_response_count

    terminal = @executor.call(response(text: ""))
    refute terminal[:ok]
    assert_equal "Empty response from model", terminal[:error]
    assert_equal 2, @loop.empty_response_count
  end

  def test_thought_only_empty_response_uses_the_reasoning_aware_nudge_text
    result = @executor.call(response(text: "", thought: "I planned everything but called nothing."))

    assert_nil result
    nudge = @loop.history.last
    assert_equal "Your reasoning was completed, but no action or final response was provided. " \
                 "Please call a tool or provide your final output.", nudge[:content]
  end

  def test_text_only_response_completes_the_turn_with_stitched_output
    @loop.continuation_manager.instance_variable_set(:@continuation_buffer, +"The first half. ")
    result = @executor.call(response(text: "The second half."))

    assert result[:ok]
    assert_equal "The first half. The second half.", result[:output]
    assert_equal "assistant", history_roles.last
    assert_equal 0, @loop.continuation_manager.continuation_buffer.length

    message_event = @events.find { |e| e[:type] == :message }
    refute_nil message_event
    assert_equal "The first half. The second half.", message_event[:content]
  end

  def test_truncation_with_auto_continue_appends_thought_row_and_nudge_then_continues
    res = response(
      text: "",
      raw: { "finish_reason" => "length" },
      thought: "Deep reasoning was cut off..."
    )

    result = @executor.call(res)

    assert_nil result
    assert_equal ["assistant", "user"], history_roles
    assert_equal "Deep reasoning was cut off...", @loop.history.first[:thought]
    assert_includes @loop.history.last[:content], "thinking process reached the output token limit"

    continue_event = @events.find { |e| e[:type] == :auto_continue }
    refute_nil continue_event
    assert_equal :thinking_exhausted, continue_event[:reason]
  end

  def test_truncation_past_ceiling_returns_the_diagnostic_error
    @loop.continuation_manager.instance_variable_set(:@auto_continue_count, 3)

    result = @executor.call(response(text: "Still cutting off...", raw: { "finish_reason" => "length" }))

    refute result[:ok]
    assert_equal :output_truncated, result[:reason]
    assert_includes result[:error], "3 automatic continue attempts were exhausted, so it was stopped"
    error_event = @events.find { |e| e[:type] == :error }
    refute_nil error_event
  end

  def test_finish_is_detected_through_the_registry_not_raw_name_comparison
    result = @executor.call(response(text: '{"tool": "finish", "args": { "message": "wrapped up" }}'))

    assert result[:ok]
    assert_equal "wrapped up", result[:output]
    tool_row = @loop.history.find { |m| m[:role] == "tool" }
    refute_nil tool_row, "the finish tool_use needs a pairing tool row (issue #548)"
    assert_equal "finish", tool_row[:tool_name]
    assert_equal "wrapped up", tool_row[:content]
    assert_nil @events.find { |e| e[:type] == :llm_thought }, "finish calls announce no llm_thought"
  end

  def test_invalid_utf8_with_length_finish_reason_auto_continues
    bad_text = "partial \xFF text".dup.force_encoding("ASCII-8BIT")
    res = response(text: bad_text, raw: { "finish_reason" => "length" })

    result = @executor.call(res)

    assert_nil result, "a malformed echo must not kill the truncation path (issue #547)"
    buffer = @loop.continuation_manager.continuation_buffer
    assert buffer.valid_encoding?, "the buffered partial must be sanitized UTF-8"
    refute_includes buffer, "\xFF".dup.force_encoding("ASCII-8BIT")
  end

  def test_bare_finish_after_text_truncation_outputs_the_buffered_partial
    truncated = response(text: "The partial answer ", raw: { "finish_reason" => "length" })
    assert_nil @executor.call(truncated)

    finish = response(text: "", tool_calls: [{ "tool" => "finish", "args" => {} }])
    result = @executor.call(finish)

    assert result[:ok]
    assert_equal "The partial answer", result[:output], "the finish fallback must see the stitched partial (issue #547)"
  end

  def test_finish_and_repeated_invalid_tool_leave_no_orphan_tool_use_ids
    finish_res = @executor.call(response(text: "", tool_calls: [{ "tool" => "finish", "args" => { "message" => "done" } }]))
    assert finish_res[:ok]

    used = @loop.history.flat_map { |m| (m[:tool_calls] || []).map { |tc| tc["id"] } }.compact
    answered = @loop.history.select { |m| m[:role] == "tool" }.map { |m| m[:tool_call_id] }
    refute_empty used
    assert_equal used.sort, answered.sort, "every tool_use id must have a pairing tool row (issue #548)"

    @loop.instance_variable_set(:@invalid_tool_count, 0)
    first = @executor.call(response(text: '{"tool": "nope_tool", "args": {}}'))
    second = @executor.call(response(text: '{"tool": "nope_tool_again", "args": {}}'))
    assert_nil first
    refute second[:ok]

    used = @loop.history.flat_map { |m| (m[:tool_calls] || []).map { |tc| tc["id"] } }.compact
    answered = @loop.history.select { |m| m[:role] == "tool" }.map { |m| m[:tool_call_id] }
    assert_equal used.sort, answered.sort, "both invalid-tool strikes must be paired (issue #548)"
  end

  def test_json_tool_call_in_text_executes_when_native_calls_are_absent
    File.write(File.join(@temp_dir, "note.txt"), "hello")
    @loop.instance_variable_set(:@step_count, 1)
    result = @executor.call(response(text: '```json\n{"tool": "read_file", "args": {"path": "note.txt"}}\n```'))

    assert_nil result, "a tool-call turn continues the loop"
    tool_row = @loop.history.find { |m| m[:role] == "tool" }
    refute_nil tool_row
    assert_includes tool_row[:content], "hello"
    assert_equal "read_file", tool_row[:tool_name]
    assert tool_row[:tool_call_id].start_with?("call_1_1_"), "the loop channel mints unique step-indexed ids"
    assert_equal :ok, tool_row[:status]
  end

  def test_fallback_call_with_multiline_string_content_dispatches
    # Issue #750: a "\n" inside a JSON string value is a valid escape, but
    # the fallback pre-pass rewrote it to a raw newline before parsing, so
    # multi-line file content degraded the response to final text and the
    # tool never ran. The fenced call must dispatch the tool with the real
    # multi-line content intact.
    @registry.register(Class.new(Rubik::Tools::BaseTool) do
      def initialize
        super(name: "append_note", description: "Append multi-line content")
      end

      def execute(args)
        "noted: #{args['content']}"
      end
    end.new)
    @loop.instance_variable_set(:@step_count, 1)
    result = @executor.call(response(text: '```json\n{"tool": "append_note", "args": {"content": "line1\\nline2"}}\n```'))

    assert_nil result, "a tool-call turn continues the loop"
    tool_row = @loop.history.find { |m| m[:role] == "tool" }
    refute_nil tool_row, "the fallback call must dispatch, not degrade to final text"
    assert_equal "append_note", tool_row[:tool_name]
    assert_equal :ok, tool_row[:status]
    assert_includes tool_row[:content], "line1\nline2"
  end

  def test_malformed_string_args_echo_the_rejected_payload_without_dispatch
    # Model-controlled fallback text with non-JSON string args must not
    # raise into the step loop NOR dispatch degraded {} args (issue #55
    # 3.4): the canonical error row quotes the rejected payload so the
    # retry targets the real cause instead of a downstream
    # missing-parameter or guard error.
    result = @executor.call(response(text: '{"tool": "read_file", "args": "note.txt"}'))

    assert_nil result, "the turn continues — a malformed arg is a wasted step, not a crash"
    tool_row = @loop.history.find { |m| m[:role] == "tool" }
    refute_nil tool_row
    assert_equal :error, tool_row[:status]
    assert_equal "read_file", tool_row[:tool_name]
    assert_includes tool_row[:content], "Malformed tool call"
    assert_includes tool_row[:content], "note.txt", "the rejected payload is echoed back to the model"
  end

  def test_valid_json_non_object_args_take_the_same_malformed_row
    # A valid-JSON non-object (array at the args position) is equally
    # undecodable as tool arguments: same canonical row, no dispatch.
    result = @executor.call(response(text: '{"tool": "read_file", "args": [1, 2]}'))

    assert_nil result
    tool_row = @loop.history.find { |m| m[:role] == "tool" }
    assert_equal :error, tool_row[:status]
    assert_includes tool_row[:content], "[1, 2]"
  end

  def test_valid_json_object_string_args_still_dispatch_normally
    File.write(File.join(@temp_dir, "note.txt"), "hello")
    @loop.instance_variable_set(:@step_count, 1)
    result = @executor.call(
      response(text: "", tool_calls: [{ "tool" => "read_file", "args" => "{\"path\": \"note.txt\"}" }])
    )

    assert_nil result, "string-encoded but valid JSON args must reach the tool"
    tool_row = @loop.history.find { |m| m[:role] == "tool" }
    assert_equal :ok, tool_row[:status]
    assert_includes tool_row[:content], "hello"
  end

  def test_malformed_args_with_invalid_utf8_bytes_bounded_not_fatal
    # JSON.parse tolerates invalid bytes inside string values, so a
    # degraded provider echo can deliver args carrying them. The fragment
    # must scrub, not raise (the old degrade-to-{} contract: a malformed
    # arg is one wasted step, never a killed turn).
    result = @executor.call(response(text: "{\"tool\": \"read_file\", \"args\": \"note\xFF.txt\"}"))

    assert_nil result, "the turn continues"
    tool_row = @loop.history.find { |m| m[:role] == "tool" }
    assert_equal :error, tool_row[:status]
    assert_includes tool_row[:content], "Malformed tool call"
  end

  def test_provider_attached_malformed_marker_takes_the_error_row
    # Batch providers degrade unparsable args to {} at parse time and
    # attach the rejected payload as "malformed_args" — the executor must
    # honor that marker instead of dispatching the degraded {}.
    result = @executor.call(
      response(text: "", tool_calls: [{ "id" => "x1", "tool" => "read_file", "args" => {}, "malformed_args" => '{"trunc' }])
    )

    assert_nil result
    tool_row = @loop.history.find { |m| m[:role] == "tool" }
    assert_equal :error, tool_row[:status]
    assert_includes tool_row[:content], "Malformed tool call"
    assert_includes tool_row[:content], '{"trunc'
  end

  def test_degenerate_json_fences_degrade_to_no_tool_call
    # A bare "```json" opener, an empty fence, and a valid-JSON non-object
    # previously raised NoMethodError/TypeError out of the fallback parse;
    # each must now degrade to plain text output.
    ["```json", "```json```", "```json\n[1,2]\n```"].each do |degenerate|
      result = @executor.call(response(text: degenerate))

      assert result[:ok], "#{degenerate.inspect} must complete as plain text, not crash"
      assert_equal degenerate, result[:output]
      assert_empty(@loop.history.select { |m| m[:role] == "tool" })
    end
  end

  def test_native_tool_calls_are_normalized_with_minted_ids_before_dispatch
    File.write(File.join(@temp_dir, "note.txt"), "native")
    @loop.instance_variable_set(:@step_count, 3)
    result = @executor.call(response(text: "", tool_calls: [{ "tool" => "read_file", "args" => { "path" => "note.txt" } }]))

    assert_nil result
    assistant_row = @loop.history.find { |m| m[:role] == "assistant" }
    assert_equal 1, assistant_row[:tool_calls].size
    assert assistant_row[:tool_calls].first["id"].start_with?("call_3_1_"),
           "every native call carries a persistent call_ id before dispatch"
    assert_equal "read_file", assistant_row[:tool_calls].first["tool"]
  end

  # Issue #893: "" is truthy, so a bare || chain persisted it as the id.
  def test_empty_string_provider_id_gets_a_minted_id
    File.write(File.join(@temp_dir, "note.txt"), "native")
    @loop.instance_variable_set(:@step_count, 3)
    result = @executor.call(response(text: "", tool_calls: [{ "id" => "", "tool" => "read_file", "args" => { "path" => "note.txt" } }]))

    assert_nil result
    assistant_row = @loop.history.find { |m| m[:role] == "assistant" }
    minted = assistant_row[:tool_calls].first["id"]
    assert minted.start_with?("call_3_1_"), "empty provider id must be minted, got #{minted.inspect}"
    tool_row = @loop.history.find { |m| m[:role] == "tool" }
    assert_equal minted, tool_row[:tool_call_id]
  end

  # Issue #893: the StepExecutor seam mints too — a bare "" id reaching
  # execute_single_tool_call directly must not persist as the history id.
  def test_step_executor_mints_id_for_empty_string_provider_id
    File.write(File.join(@temp_dir, "note.txt"), "native")
    @loop.instance_variable_set(:@step_count, 3)
    @loop.step_executor.execute_single_tool_call({ "id" => "", "tool" => "read_file", "args" => { "path" => "note.txt" } }, "")

    tool_row = @loop.history.find { |m| m[:role] == "tool" }
    refute_nil tool_row
    assert_match(/\Acall_3_\d{4}\z/, tool_row[:tool_call_id],
                 "empty provider id must be minted as call_<step>_<rand>, got #{tool_row[:tool_call_id].inspect}")
  end

  # Issue #978: a tool_call_id-only entry keeps its real id at dispatch
  # (present_id probes tool_call_id/call_id like replay) instead of a
  # minted one; padded spellings dispatch trimmed so both rows pair.
  def test_tool_call_id_only_entry_dispatches_with_real_id
    File.write(File.join(@temp_dir, "note.txt"), "native")
    @loop.instance_variable_set(:@step_count, 3)
    result = @executor.call(response(text: "", tool_calls: [{ "tool_call_id" => "c1", "tool" => "read_file", "args" => { "path" => "note.txt" } }]))

    assert_nil result
    assistant_row = @loop.history.find { |m| m[:role] == "assistant" }
    assert_equal "c1", assistant_row[:tool_calls].first["id"]
    tool_row = @loop.history.find { |m| m[:role] == "tool" }
    assert_equal "c1", tool_row[:tool_call_id]
  end

  def test_padded_tool_call_id_dispatches_trimmed_and_paired
    File.write(File.join(@temp_dir, "note.txt"), "native")
    @loop.instance_variable_set(:@step_count, 3)
    result = @executor.call(response(text: "", tool_calls: [{ "tool_call_id" => "  c1  ", "tool" => "read_file", "args" => { "path" => "note.txt" } }]))

    assert_nil result
    assistant_row = @loop.history.find { |m| m[:role] == "assistant" }
    assert_equal "c1", assistant_row[:tool_calls].first["id"], "padded ids dispatch trimmed (#978)"
    assert_equal "c1", @loop.history.find { |m| m[:role] == "tool" }[:tool_call_id]
  end

  def test_non_scalar_id_hybrid_dispatches_with_tool_call_id
    File.write(File.join(@temp_dir, "note.txt"), "native")
    @loop.instance_variable_set(:@step_count, 3)
    result = @executor.call(response(text: "", tool_calls: [{ "id" => [], "tool_call_id" => "c2", "tool" => "read_file", "args" => { "path" => "note.txt" } }]))

    assert_nil result
    assistant_row = @loop.history.find { |m| m[:role] == "assistant" }
    assert_equal "c2", assistant_row[:tool_calls].first["id"], "non-scalar id falls through to tool_call_id (#978)"
    assert_equal "c2", @loop.history.find { |m| m[:role] == "tool" }[:tool_call_id]
  end

  def test_plan_mode_executes_no_tool_calls_and_nudges_toward_a_text_plan
    result = @executor.call(response(text: '```json\n{"tool": "write_file", "args": {"path": "evil.rb"}}\n```'), plan_only: true)

    assert_nil result, "a whole-response tool call is a format violation, not a plan"
    assert_empty(@loop.history.select { |m| m[:role] == "tool" }, "plan mode must never write tool rows")
    refute File.exist?(File.join(@temp_dir, "evil.rb"))
    nudge = @loop.history.find { |m| m[:role] == "user" && m[:content].to_s.include?("Plan mode: tool calls are disabled") }
    refute_nil nudge, "the model must be nudged toward a text-only plan"
  end

  def test_plan_mode_second_tool_call_violation_fails_the_turn
    @executor.call(response(text: '{"tool": "write_file", "args": {"path": "evil.rb"}}'), plan_only: true)
    result = @executor.call(response(text: '{"tool": "write_file", "args": {"path": "evil2.rb"}}'), plan_only: true)

    refute result[:ok]
    assert_equal "Empty response from model", result[:error]
    assert_empty(@loop.history.select { |m| m[:role] == "tool" })
    refute File.exist?(File.join(@temp_dir, "evil.rb"))
    refute File.exist?(File.join(@temp_dir, "evil2.rb"))
  end

  def test_plan_mode_accepts_prose_with_an_embedded_json_example
    text = "1. Add a config example:\n```json\n{\"name\": \"Bob\"}\n```\n2. Restart the service."
    result = @executor.call(response(text: text), plan_only: true)

    assert result[:ok], "a JSON example inside prose is still a text plan"
    assert_includes result[:output], "Restart the service."
    assert_empty(@loop.history.select { |m| m[:role] == "tool" })
    refute(@loop.history.any? { |m| m[:role] == "user" && m[:content].to_s.include?("Plan mode: tool calls are disabled") })
  end

  def test_plan_mode_accepts_prose_with_a_fenced_tool_call_example
    text = "1. Inspect repo\n2. Call:\n```json\n{\"tool\": \"list_files\", \"args\": {}}\n```\n3. Report"
    result = @executor.call(response(text: text), plan_only: true)

    assert result[:ok], "a tool-call JSON example inside prose is still a text plan"
    assert_includes result[:output], "Inspect repo"
    assert_includes result[:output], "3. Report"
    assert_empty(@loop.history.select { |m| m[:role] == "tool" })
    refute(@loop.history.any? { |m| m[:role] == "user" && m[:content].to_s.include?("Plan mode: tool calls are disabled") })
  end

  def test_plan_mode_nudges_a_whole_response_fenced_tool_call_object
    text = "```json\n{\"tool\": \"list_files\", \"args\": {}}\n```"
    result = @executor.call(response(text: text), plan_only: true)

    assert_nil result, "a whole-response fenced tool call is a format violation, not a plan"
    assert_empty(@loop.history.select { |m| m[:role] == "tool" })
    nudge = @loop.history.find { |m| m[:role] == "user" && m[:content].to_s.include?("Plan mode: tool calls are disabled") }

    refute_nil nudge, "the model must be nudged toward a text-only plan"
  end

  def test_plain_json_answer_is_not_dispatched_as_a_tool_call
    result = @executor.call(response(text: '{"name": "Bob", "age": 30}'))

    assert result[:ok], "a bare JSON answer stays an answer, not a tool dispatch (issue #678)"
    assert_equal '{"name": "Bob", "age": 30}', result[:output]
    assert_empty(@loop.history.select { |m| m[:role] == "tool" })
    refute @loop.history.any? { |m| m[:tool_calls] }, "no assistant tool row for a plain answer"
  end

  def test_fenced_json_answer_without_a_tool_key_is_not_dispatched
    text = "Add this to config.yml:\n```json\n{\"name\": \"Bob\"}\n```\nThen restart."
    result = @executor.call(response(text: text))

    assert result[:ok], "prose around a fenced JSON answer is preserved (issue #678)"
    assert_includes result[:output], "Then restart."
    assert_empty(@loop.history.select { |m| m[:role] == "tool" })
  end

  def test_thinking_exhausted_row_carries_the_thought_in_bounded_content
    long_thought = "reasoning " * 400
    res = response(text: "", raw: { "finish_reason" => "length" }, thought: long_thought)

    assert_nil @executor.call(res)
    row = @loop.history.first
    assert_equal "assistant", row[:role]
    assert_includes row[:content], "<thought>"
    assert_includes row[:content], "reasoning"
    assert_operator row[:content].length, :<=, Rubik::Orchestrator::ContinuationManager::THOUGHT_CONTENT_CAP + 40,
                    "the wire content is bounded even when reasoning is huge (issue #678)"
    assert_equal long_thought, row[:thought], "in-process observers keep the full thought"
  end

  def test_text_before_a_cut_off_tool_call_is_stitched_into_the_answer
    File.write(File.join(@temp_dir, "note.txt"), "hello")
    truncated = response(
      text: "Partial answer before the tool ",
      raw: { "finish_reason" => "length" },
      tool_calls: [{ "tool" => "read_file", "args" => { "path" => "note.txt" } }]
    )
    assert_nil @executor.call(truncated), "a tool truncation continues the loop"

    result = @executor.call(response(text: "and the rest."))
    assert result[:ok]
    assert_equal "Partial answer before the tool and the rest.", result[:output],
                 "text produced before the cut-off tool call must not be dropped (issue #678)"
    refute @loop.history.any? { |m| m[:role] == "user" && m[:content].to_s.start_with?("Your tool call was cut off") },
           "the consumed nudge must not survive the stitch"
  end

  def test_emergency_compact_announces_on_the_channel_event_with_layer
    @loop.instance_variable_set(:@step_count, 2)
    @loop.history << { role: "system", content: "sys" }
    @loop.history << { role: "user", content: "very long " * 100 }

    layer = @executor.emergency_compact!("turn executor overflow")

    event = @events.find { |e| e[:type] == :emergency_compact }
    refute_nil event
    assert_equal "turn executor overflow", event[:reason]
    assert_equal layer, event[:layer]
    assert_equal 2, event[:step]
    assert_equal 10, event[:max_steps]
  end

  def test_streamed_tool_turn_passes_streamed_flag_to_llm_thought
    File.write(File.join(@temp_dir, "note.txt"), "hello")
    res = Rubik::LLM::Response.new(
      text: "I should read note.txt first.",
      tool_calls: [{ "tool" => "read_file", "args" => { "path" => "note.txt" } }],
      streamed: true
    )
    @executor.call(res)

    thought_event = @events.find { |e| e[:type] == :llm_thought }
    refute_nil thought_event
    assert_equal "I should read note.txt first.", thought_event[:content]
    assert_equal true, thought_event[:streamed]
  end

  # Issue #968: scalar choices/choice/delta inside raw degrade to no
  # finish reason instead of crashing on dig; well-formed keys keep
  # their precedence.
  def test_extract_finish_reason_tolerates_scalar_shapes
    extract = Rubik::Orchestrator::TurnExecutor.method(:extract_finish_reason)
    assert_nil extract.call(response(text: "x", raw: { "choices" => 42 }))
    assert_nil extract.call(response(text: "x", raw: { "choices" => [42] }))
    assert_nil extract.call(response(text: "x", raw: { "delta" => 42 }))
    assert_equal "length", extract.call(response(text: "x", raw: { "choices" => [{ "finish_reason" => "length" }] }))
    assert_equal "stop", extract.call(response(text: "x", raw: { "delta" => { "stop_reason" => "stop" } }))
    assert_equal "top", extract.call(response(text: "x", raw: { "finish_reason" => "top", "choices" => 42 }))
  end

  # Issue #968: the base Channel must not gate on res.tool_calls? — a
  # duck predicate doing tool_calls.empty? on a scalar crashes before
  # the normalize funnel can sanitize. The funnel still degrades it.
  def test_channel_raw_tool_calls_skips_predicate_gate
    duck = Object.new
    def duck.tool_calls = 42
    def duck.tool_calls? = !tool_calls.empty?

    assert_equal 42, Rubik::Orchestrator::TurnExecutor::Channel.new.raw_tool_calls(duck)
    assert_equal [], @executor.send(:normalize_tool_calls, duck, "")
  end

  # Issue #960: the normalize funnel tolerates scalar/junk-entry
  # tool_calls from any channel (including duck-typed responses that
  # bypass Response) instead of crashing on #to_a / Hash lookups.
  def test_normalize_tool_calls_tolerates_junk_from_channel
    channel = @executor.channel
    channel.define_singleton_method(:raw_tool_calls) { |_res| 42 }
    assert_equal [], @executor.send(:normalize_tool_calls, Object.new, "")

    channel.define_singleton_method(:raw_tool_calls) { |_res| [42, "x", nil] }
    assert_equal [], @executor.send(:normalize_tool_calls, Object.new, "")

    channel.define_singleton_method(:raw_tool_calls) do |_res|
      [42, { "id" => "c1", "tool" => "read_file", "args" => { "path" => "note.txt" } }]
    end
    calls = @executor.send(:normalize_tool_calls, Object.new, "")
    assert_equal 1, calls.size
    assert_equal "read_file", calls.first["tool"]
  end

  # Issue #975: the "name" spelling is a name like "tool" at dispatch
  # too (mirroring BaseProvider's stream fallback), so a name-only
  # entry that survives the history predicate dispatches by that name
  # instead of burning an invalid-tool strike on a nil name.
  def test_normalize_tool_calls_accepts_name_spelling
    channel = @executor.channel
    channel.define_singleton_method(:raw_tool_calls) do |_res|
      [{ "id" => "c1", "name" => "read_file", "args" => { "path" => "note.txt" } }]
    end
    calls = @executor.send(:normalize_tool_calls, Object.new, "")
    assert_equal 1, calls.size
    assert_equal "read_file", calls.first["tool"]
  end

  def test_unstreamed_tool_turn_passes_false_streamed_flag_to_llm_thought
    File.write(File.join(@temp_dir, "note.txt"), "hello")
    res = Rubik::LLM::Response.new(
      text: "I should read note.txt first.",
      tool_calls: [{ "tool" => "read_file", "args" => { "path" => "note.txt" } }],
      streamed: false
    )
    @executor.call(res)

    thought_event = @events.find { |e| e[:type] == :llm_thought }
    refute_nil thought_event
    assert_equal false, thought_event[:streamed]
  end
end
