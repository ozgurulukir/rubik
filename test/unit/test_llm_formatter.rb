# frozen_string_literal: true

require_relative "../test_helper"

class TestLLMFormatter < Minitest::Test
  def test_base_formatter_defaults
    formatter = Rubik::LLM::BaseFormatter.new
    msgs = [{ role: "user", content: "hello" }]
    tools = [{ name: "foo" }]

    assert_equal msgs, formatter.format_messages(msgs)
    assert_equal tools, formatter.format_tools(tools)
    assert_equal msgs, Rubik::LLM::BaseFormatter.format_messages(msgs)
    assert_equal tools, Rubik::LLM::BaseFormatter.format_tools(tools)
  end

  def test_openai_formatter_messages_and_tools
    formatter = Rubik::LLM::OpenAIFormatter.new

    messages = [
      { role: "system", content: "System prompt" },
      { role: "user", content: "Call tool" },
      {
        role: "assistant",
        content: "Calling tool",
        tool_calls: [{ "id" => "call_1", "tool" => "read_file", "args" => { "path" => "a.rb" } }]
      },
      { role: "tool", tool_call_id: "call_1", content: "File content" },
      { role: "system", content: "Mid-conversation system notice" }
    ]

    formatted = formatter.format_messages(messages)
    assert_equal "system", formatted[0]["role"]
    assert_equal "System prompt", formatted[0]["content"]

    assert_equal "user", formatted[1]["role"]

    assert_equal "assistant", formatted[2]["role"]
    assert_equal "Calling tool", formatted[2]["content"]
    assert_equal 1, formatted[2]["tool_calls"].size
    assert_equal "call_1", formatted[2]["tool_calls"].first["id"]
    assert_equal "function", formatted[2]["tool_calls"].first["type"]
    assert_equal "read_file", formatted[2]["tool_calls"].first.dig("function", "name")
    assert_equal JSON.generate({ "path" => "a.rb" }), formatted[2]["tool_calls"].first.dig("function", "arguments")

    assert_equal "tool", formatted[3]["role"]
    assert_equal "call_1", formatted[3]["tool_call_id"]
    assert_equal "File content", formatted[3]["content"]

    # Mid-conversation system converted to user with prefix
    assert_equal "user", formatted[4]["role"]
    assert_includes formatted[4]["content"], "[System Notification]"

    tools = [
      {
        name: "test_tool",
        description: "A tool for testing",
        params_schema: { type: "object", properties: { "path" => { type: "string" } } }
      }
    ]

    formatted_tools = formatter.format_tools(tools)
    assert_equal 1, formatted_tools.size
    assert_equal "function", formatted_tools.first[:type]
    assert_equal "test_tool", formatted_tools.first[:function][:name]
  end

  def test_anthropic_formatter_messages_and_tools
    formatter = Rubik::LLM::AnthropicFormatter.new

    messages = [
      { role: "user", content: "Run calc" },
      {
        role: "assistant",
        content: "Calculating...",
        tool_calls: [{ "id" => "call_calc", "tool" => "calculate", "args" => { "expr" => "1+1" } }]
      },
      { role: "tool", tool_call_id: "call_calc", content: "2" }
    ]

    formatted = formatter.format_messages(messages)
    assert_equal "user", formatted[0]["role"]

    assert_equal "assistant", formatted[1]["role"]
    blocks = formatted[1]["content"]
    assert_equal 2, blocks.size
    assert_equal "text", blocks[0]["type"]
    assert_equal "tool_use", blocks[1]["type"]
    assert_equal "call_calc", blocks[1]["id"]
    assert_equal "calculate", blocks[1]["name"]
    assert_equal({ "expr" => "1+1" }, blocks[1]["input"])

    assert_equal "user", formatted[2]["role"]
    tool_res = formatted[2]["content"].first
    assert_equal "tool_result", tool_res["type"]
    assert_equal "call_calc", tool_res["tool_use_id"]
    assert_equal "2", tool_res["content"]

    tools = [
      {
        name: "calculator",
        description: "Evaluate math",
        parameters: { type: "object" }
      }
    ]
    formatted_tools = formatter.format_tools(tools)
    assert_equal "calculator", formatted_tools.first[:name]
    assert_equal({ type: "object" }, formatted_tools.first[:input_schema])
  end

  def test_ollama_formatter_messages_and_tools
    formatter = Rubik::LLM::OllamaFormatter.new

    messages = [
      { role: "user", content: "Do something" },
      {
        role: "assistant",
        content: "I will do it",
        tool_calls: [{ "tool" => "search", "args" => { "q" => "ruby" } }]
      },
      { role: "tool", content: "Search results" }
    ]

    formatted = formatter.format_messages(messages)
    assert_equal "user", formatted[0]["role"]

    assert_equal "assistant", formatted[1]["role"]
    assert_equal "I will do it", formatted[1]["content"]
    assert_equal 1, formatted[1]["tool_calls"].size
    assert_equal "search", formatted[1]["tool_calls"].first["function"]["name"]
    assert_equal({ "q" => "ruby" }, formatted[1]["tool_calls"].first["function"]["arguments"])

    assert_equal "user", formatted[2]["role"]
    # Plan 85 D-1: tool result now carries an explicit prefix so instruction-tuned
    # models don't mistake it for a user chat message. No tool_name → label "Tool".
    assert_equal "[Tool result: Tool]\nSearch results", formatted[2]["content"]

    tools = [
      {
        name: "search",
        description: "Search web",
        parameters: { type: "object" }
      }
    ]
    formatted_tools = formatter.format_tools(tools)
    assert_equal "function", formatted_tools.first[:type]
    assert_equal "search", formatted_tools.first[:function][:name]
  end

  # Plan 61 D-14/D-6 regression: a plain user message (step-budget warning,
  # empty-response nudge) landing right after tool results must NOT
  # stringify the tool_result block array — the text folds in as an extra
  # content block so the Anthropic payload stays valid.
  def test_anthropic_plain_user_after_tool_results_appends_text_block
    formatter = Rubik::LLM::AnthropicFormatter.new

    messages = [
      { role: "assistant", content: nil, tool_calls: [{ "id" => "c1", "tool" => "read_file", "args" => {} }] },
      { role: "tool", tool_call_id: "c1", content: "result-1" },
      { role: "tool", tool_call_id: "c2", content: "result-2" },
      { role: "user", content: "<step_budget current=\"5\" alert=\"nearing limit\" />" }
    ]

    formatted = formatter.format_messages(messages)
    assert_equal 2, formatted.size, "tool results + following user must coalesce into ONE user message"

    content = formatted[1]["content"]
    assert_equal "user", formatted[1]["role"]
    assert_kind_of Array, content, "tool_result blocks must survive as an array"
    assert_equal "tool_result", content[0]["type"]
    assert_equal "c1", content[0]["tool_use_id"], "tool_result blocks must stay intact hashes"
    assert_equal "tool_result", content[1]["type"]
    last_block = content.last
    assert_equal "text", last_block["type"]
    assert_includes last_block["text"], "<step_budget"
  end

  def test_anthropic_consecutive_plain_users_are_merged
    formatter = Rubik::LLM::AnthropicFormatter.new
    messages = [
      { role: "user", content: "first" },
      { role: "user", content: "second" }
    ]
    formatted = formatter.format_messages(messages)
    assert_equal 1, formatted.size
    assert_equal "first\n\nsecond", formatted[0]["content"]
  end

  # Plan 61 B15/B4: /api/chat NDJSON lines carry message.content (+ optional
  # message.tool_calls) — both must surface as Chunk deltas.
  def test_ollama_formatter_parses_chat_shape_text_and_tool_calls
    formatter = Rubik::LLM::OllamaFormatter.new

    text_chunk = formatter.parse_stream_event(
      { type: "message", data: '{"model":"m","message":{"role":"assistant","content":"Hello"},"done":false}' }
    )
    assert_equal "Hello", text_chunk.text_delta
    refute text_chunk.done?

    tool_chunk = formatter.parse_stream_event(
      { type: "message",
        data: '{"model":"m","message":{"role":"assistant","content":"","tool_calls":' \
              '[{"function":{"name":"write_file","arguments":{"path":"a.rb"}}}]},"done":false}' }
    )
    delta = tool_chunk.tool_use_delta
    assert delta, "chat tool_calls must produce a tool_use_delta"
    assert_equal 1, delta.size
    assert_equal "write_file", delta[0]["name"]
    assert_equal({ "path" => "a.rb" }, delta[0]["args"])

    done_chunk = formatter.parse_stream_event(
      { type: "message", data: '{"model":"m","message":{"role":"assistant","content":""},"done":true,"prompt_eval_count":7,"eval_count":3}' }
    )
    assert done_chunk.done?
    assert_equal 7, done_chunk.usage[:input_tokens]
  end

  def test_anthropic_formatter_captures_input_tokens_from_message_start
    formatter = Rubik::LLM::AnthropicFormatter.new
    chunk = formatter.parse_stream_event(
      {
        type: "message_start",
        data: '{"type":"message_start","message":{"id":"msg_1","usage":{"input_tokens":42,"output_tokens":0}}}'
      }
    )

    assert_equal({ "input_tokens" => 42, "output_tokens" => 0 }, chunk.usage)
  end

  # Issue #588: JSON.parse yields string keys only — the streaming usage
  # normalization must look up input_tokens/output_tokens spellings, not
  # just the symbol-key OpenAI spellings.
  def test_openai_stream_usage_normalizes_string_keyed_input_output_tokens
    formatter = Rubik::LLM::OpenAIFormatter.new

    chunk = formatter.parse_stream_event(
      { type: "message", data: '{"choices":[],"usage":{"input_tokens":11,"output_tokens":22,"total_tokens":33}}' }
    )

    assert_equal 11, chunk.usage[:input_tokens]
    assert_equal 22, chunk.usage[:output_tokens]
  end

  def test_openai_stream_usage_still_normalizes_prompt_completion_tokens
    formatter = Rubik::LLM::OpenAIFormatter.new

    chunk = formatter.parse_stream_event(
      { type: "message", data: '{"choices":[],"usage":{"prompt_tokens":5,"completion_tokens":7}}' }
    )

    assert_equal 5, chunk.usage[:input_tokens]
    assert_equal 7, chunk.usage[:output_tokens]
  end

  # Issue #885: id-less history rows get deterministic positional ids, so
  # the same history formats identically on every request and the tool
  # row pairs with its call instead of a mismatched "call_default".
  def test_openai_id_less_call_and_result_pair_deterministically
    formatter = Rubik::LLM::OpenAIFormatter.new
    messages = [
      { role: "assistant", content: "", tool_calls: [{ "tool" => "t", "args" => {} }] },
      { role: "tool", content: "ok" }
    ]

    first = formatter.format_messages(messages)
    assert_equal first, formatter.format_messages(messages), "same history must format identically across requests"
    call_id = first[0]["tool_calls"].first["id"]
    assert_equal "call_fmt_0_0", call_id
    assert_equal call_id, first[1]["tool_call_id"]
  end

  def test_anthropic_id_less_call_and_result_pair_deterministically
    formatter = Rubik::LLM::AnthropicFormatter.new
    messages = [
      { role: "assistant", content: "", tool_calls: [{ "tool" => "t", "args" => {} }] },
      { role: "tool", content: "ok" }
    ]

    first = formatter.format_messages(messages)
    assert_equal first, formatter.format_messages(messages), "same history must format identically across requests"
    call_id = first[0]["content"].first["id"]
    assert_equal "call_fmt_0_0", call_id
    assert_equal call_id, first[1]["content"].first["tool_use_id"]
  end

  def test_id_less_parallel_calls_pair_with_results_in_order
    messages = [
      { role: "assistant", content: "",
        tool_calls: [{ "tool" => "a", "args" => {} }, { "tool" => "b", "args" => {} }] },
      { role: "tool", content: "1" },
      { role: "tool", content: "2" }
    ]

    openai = Rubik::LLM::OpenAIFormatter.new.format_messages(messages)
    assert_equal(["call_fmt_0_0", "call_fmt_0_1"], openai[0]["tool_calls"].map { |tc| tc["id"] })
    assert_equal "call_fmt_0_0", openai[1]["tool_call_id"]
    assert_equal "call_fmt_0_1", openai[2]["tool_call_id"]

    anthropic = Rubik::LLM::AnthropicFormatter.new.format_messages(messages)
    assert_equal(["call_fmt_0_0", "call_fmt_0_1"], anthropic[0]["content"].map { |b| b["id"] })
    results = anthropic[1]["content"]
    assert_equal "call_fmt_0_0", results[0]["tool_use_id"]
    assert_equal "call_fmt_0_1", results[1]["tool_use_id"]
  end

  def test_id_less_tool_row_pairs_with_preceding_explicit_call_id
    messages = [
      { role: "assistant", content: "", tool_calls: [{ "id" => "call_x", "tool" => "t", "args" => {} }] },
      { role: "tool", content: "ok" }
    ]

    openai = Rubik::LLM::OpenAIFormatter.new.format_messages(messages)
    assert_equal "call_x", openai[1]["tool_call_id"]

    anthropic = Rubik::LLM::AnthropicFormatter.new.format_messages(messages)
    assert_equal "call_x", anthropic[1]["content"].first["tool_use_id"]
  end

  def test_empty_string_ids_are_treated_as_missing
    messages = [
      { role: "assistant", content: "", tool_calls: [{ "id" => "", "tool" => "t", "args" => {} }] },
      { role: "tool", tool_call_id: "", content: "ok" }
    ]

    formatted = Rubik::LLM::OpenAIFormatter.new.format_messages(messages)
    assert_equal "call_fmt_0_0", formatted[0]["tool_calls"].first["id"]
    assert_equal "call_fmt_0_0", formatted[1]["tool_call_id"]
  end

  # Issue #923: whitespace-only ids count as missing on the history
  # replay edge, so the positional fallback engages like "" does.
  def test_whitespace_only_ids_are_treated_as_missing
    messages = [
      { role: "assistant", content: "", tool_calls: [{ "id" => "   ", "tool" => "t", "args" => {} }] },
      { role: "tool", tool_call_id: "   ", content: "ok" }
    ]

    formatted = Rubik::LLM::OpenAIFormatter.new.format_messages(messages)
    assert_equal "call_fmt_0_0", formatted[0]["tool_calls"].first["id"]
    assert_equal "call_fmt_0_0", formatted[1]["tool_call_id"]

    _instructions, items = Rubik::LLM::ResponsesFormatter.new.format_input(messages)
    call_item = items.find { |i| i["type"] == "function_call" }
    assert_equal "call_fmt_0_0", call_item["call_id"]
  end

  # PR #926 review: the Anthropic side of the whitespace-history edge —
  # the tool_use block gets the positional fallback and its tool result
  # pairs with that same fallback id.
  def test_anthropic_whitespace_only_ids_pair_on_the_positional_fallback
    messages = [
      { role: "assistant", content: "", tool_calls: [{ "id" => "   ", "tool" => "t", "args" => {} }] },
      { role: "tool", tool_call_id: "   ", content: "ok" }
    ]

    formatted = Rubik::LLM::AnthropicFormatter.new.format_messages(messages)
    call_id = formatted[0]["content"].first["id"]
    assert_equal "call_fmt_0_0", call_id
    assert_equal call_id, formatted[1]["content"].first["tool_use_id"]
  end

  # PR #926 review: a whitespace call_id on the tool row resolves to the
  # same positional fallback as the assistant side — no blank id ever
  # reaches the wire as a function_call_output.
  def test_responses_whitespace_call_id_on_tool_row_never_reaches_the_wire
    messages = [
      { role: "assistant", content: "", tool_calls: [{ "id" => "   ", "tool" => "t", "args" => {} }] },
      { role: "tool", call_id: "   ", content: "ok" }
    ]

    _instructions, items = Rubik::LLM::ResponsesFormatter.new.format_input(messages)
    call_item = items.find { |i| i["type"] == "function_call" }
    output_item = items.find { |i| i["type"] == "function_call_output" }
    assert_equal "call_fmt_0_0", call_item["call_id"]
    assert_equal call_item["call_id"], output_item["call_id"]
    refute output_item["call_id"].strip.empty?, "no blank call_id may reach the wire"
  end

  # Issue #885: tool_calls: [] must never reach the wire — strict
  # providers 400 on "tool_calls": [] / "content": []. An assistant row
  # left with neither content nor calls is skipped entirely.
  def test_empty_tool_calls_never_reach_the_wire
    messages = [
      { role: "assistant", content: "", tool_calls: [] },
      { role: "assistant", content: "hi", tool_calls: [] }
    ]

    openai = Rubik::LLM::OpenAIFormatter.new.format_messages(messages)
    assert_equal [{ "role" => "assistant", "content" => "hi" }], openai

    anthropic = Rubik::LLM::AnthropicFormatter.new.format_messages(messages)
    assert_equal [{ "role" => "assistant", "content" => "hi" }], anthropic

    ollama = Rubik::LLM::OllamaFormatter.new.format_messages(messages)
    assert_equal [{ "role" => "assistant", "content" => "hi" }], ollama
  end

  # Issue #885: an explicit tool_call_id consumes its pending entry, so a
  # following id-less result pairs with the remaining unanswered call.
  def test_explicit_tool_result_consumes_pending_before_id_less_pairing
    messages = [
      { role: "assistant", content: "",
        tool_calls: [{ "tool" => "a", "args" => {} }, { "id" => "call_b", "tool" => "b", "args" => {} }] },
      { role: "tool", tool_call_id: "call_b", content: "2" },
      { role: "tool", content: "1" }
    ]

    formatted = Rubik::LLM::OpenAIFormatter.new.format_messages(messages)
    assert_equal(["call_b", "call_fmt_0_0"], formatted[1..].map { |m| m["tool_call_id"] })
  end

  # Issue #885: orphan tool rows (no preceding call) get distinct
  # positional ids instead of sharing one "call_default".
  def test_orphan_tool_rows_get_distinct_positional_ids
    messages = [
      { role: "tool", content: "x" },
      { role: "tool", content: "y" }
    ]

    openai = Rubik::LLM::OpenAIFormatter.new.format_messages(messages)
    assert_equal(["call_fmt_0_0", "call_fmt_1_0"], openai.map { |m| m["tool_call_id"] })

    anthropic = Rubik::LLM::AnthropicFormatter.new.format_messages(messages)
    assert_equal(["call_fmt_0_0", "call_fmt_1_0"], anthropic.first["content"].map { |b| b["tool_use_id"] })
  end

  # Issue #929: a real id literally equal to a later blank row's
  # positional fallback must not make the formatters emit duplicates.
  def test_positional_fallback_never_collides_with_a_real_call_id
    messages = [
      { role: "assistant", content: "",
        tool_calls: [{ "id" => "call_fmt_0_1", "tool" => "a", "args" => {} },
                     { "id" => "   ", "tool" => "b", "args" => {} }] },
      { role: "tool", content: "1" },
      { role: "tool", content: "2" }
    ]

    openai = Rubik::LLM::OpenAIFormatter.new.format_messages(messages)
    openai_ids = openai[0]["tool_calls"].map { |tc| tc["id"] }
    assert_equal "call_fmt_0_1", openai_ids.first
    refute_equal openai_ids.first, openai_ids.last
    assert_equal "call_fmt_0_1_2", openai_ids.last
    assert_equal(openai_ids, openai[1..].map { |m| m["tool_call_id"] })

    anthropic = Rubik::LLM::AnthropicFormatter.new.format_messages(messages)
    anthropic_ids = anthropic[0]["content"].map { |b| b["id"] }
    assert_equal "call_fmt_0_1", anthropic_ids.first
    refute_equal anthropic_ids.first, anthropic_ids.last
    assert_equal "call_fmt_0_1_2", anthropic_ids.last
    assert_equal(anthropic_ids, anthropic[1]["content"].map { |b| b["tool_use_id"] })

    _instructions, items = Rubik::LLM::ResponsesFormatter.new.format_input(messages)
    responses_ids = items.select { |i| i["type"] == "function_call" }.map { |i| i["call_id"] }
    assert_equal "call_fmt_0_1", responses_ids.first
    refute_equal responses_ids.first, responses_ids.last
    assert_equal "call_fmt_0_1_2", responses_ids.last
    assert_equal(responses_ids, items.select { |i| i["type"] == "function_call_output" }.map { |i| i["call_id"] })
  end

  # Issue #929: the collision guard covers already-answered ids (orphan
  # mint after consumption) and explicit ids appearing later in the row.
  def test_positional_fallback_avoids_consumed_and_later_explicit_ids
    messages = [
      { role: "assistant", content: "", tool_calls: [{ "id" => "call_fmt_2_0", "tool" => "a", "args" => {} }] },
      { role: "tool", tool_call_id: "call_fmt_2_0", content: "done" },
      { role: "tool", content: "orphan" }
    ]

    openai = Rubik::LLM::OpenAIFormatter.new.format_messages(messages)
    assert_equal(["call_fmt_2_0", "call_fmt_2_0_2"], openai[1..].map { |m| m["tool_call_id"] })

    anthropic = Rubik::LLM::AnthropicFormatter.new.format_messages(messages)
    assert_equal(["call_fmt_2_0", "call_fmt_2_0_2"], anthropic[1]["content"].map { |b| b["tool_use_id"] })

    _instructions, items = Rubik::LLM::ResponsesFormatter.new.format_input(messages)
    assert_equal(["call_fmt_2_0"], items.select { |i| i["type"] == "function_call" }.map { |i| i["call_id"] })
    assert_equal(["call_fmt_2_0", "call_fmt_2_0_2"],
                 items.select { |i| i["type"] == "function_call_output" }.map { |i| i["call_id"] })

    later = [
      { role: "assistant", content: "",
        tool_calls: [{ "tool" => "a", "args" => {} }, { "id" => "call_fmt_0_0", "tool" => "b", "args" => {} }] },
      { role: "tool", content: "1" },
      { role: "tool", content: "2" }
    ]

    openai = Rubik::LLM::OpenAIFormatter.new.format_messages(later)
    ids = openai[0]["tool_calls"].map { |tc| tc["id"] }
    assert_equal "call_fmt_0_0", ids.last
    refute_equal ids.first, ids.last
    assert_equal(ids, openai[1..].map { |m| m["tool_call_id"] })

    anthropic = Rubik::LLM::AnthropicFormatter.new.format_messages(later)
    anthropic_ids = anthropic[0]["content"].map { |b| b["id"] }
    assert_equal "call_fmt_0_0", anthropic_ids.last
    refute_equal anthropic_ids.first, anthropic_ids.last
    assert_equal(anthropic_ids, anthropic[1]["content"].map { |b| b["tool_use_id"] })

    _instructions, items = Rubik::LLM::ResponsesFormatter.new.format_input(later)
    responses_ids = items.select { |i| i["type"] == "function_call" }.map { |i| i["call_id"] }
    assert_equal "call_fmt_0_0", responses_ids.last
    refute_equal responses_ids.first, responses_ids.last
    assert_equal(responses_ids, items.select { |i| i["type"] == "function_call_output" }.map { |i| i["call_id"] })
  end

  # Issue #929: the suffix counter keeps climbing past a second collision
  # (the blank third call's base call_fmt_0_2 and its _2 form are both
  # already taken by explicit ids, so it lands on _3).
  def test_positional_fallback_suffixes_past_two_collisions
    messages = [
      { role: "assistant", content: "",
        tool_calls: [{ "id" => "call_fmt_0_2", "tool" => "a", "args" => {} },
                     { "id" => "call_fmt_0_2_2", "tool" => "b", "args" => {} },
                     { "id" => "   ", "tool" => "c", "args" => {} }] },
      { role: "tool", content: "1" },
      { role: "tool", content: "2" },
      { role: "tool", content: "3" }
    ]

    openai = Rubik::LLM::OpenAIFormatter.new.format_messages(messages)
    assert_equal(["call_fmt_0_2", "call_fmt_0_2_2", "call_fmt_0_2_3"], openai[0]["tool_calls"].map { |tc| tc["id"] })
    assert_equal(["call_fmt_0_2", "call_fmt_0_2_2", "call_fmt_0_2_3"], openai[1..].map { |m| m["tool_call_id"] })

    anthropic = Rubik::LLM::AnthropicFormatter.new.format_messages(messages)
    assert_equal(["call_fmt_0_2", "call_fmt_0_2_2", "call_fmt_0_2_3"], anthropic[0]["content"].map { |b| b["id"] })
    assert_equal(["call_fmt_0_2", "call_fmt_0_2_2", "call_fmt_0_2_3"],
                 anthropic[1]["content"].map { |b| b["tool_use_id"] })

    _instructions, items = Rubik::LLM::ResponsesFormatter.new.format_input(messages)
    assert_equal(["call_fmt_0_2", "call_fmt_0_2_2", "call_fmt_0_2_3"],
                 items.select { |i| i["type"] == "function_call" }.map { |i| i["call_id"] })
    assert_equal(["call_fmt_0_2", "call_fmt_0_2_2", "call_fmt_0_2_3"],
                 items.select { |i| i["type"] == "function_call_output" }.map { |i| i["call_id"] })
  end

  # Issue #934: explicit duplicate tool-call ids pass through verbatim.
  # Dedupe is MessageSanitizer's job upstream (dedupe_tool_calls is the
  # dedupe authority); the formatter-only contract preserves explicit ids
  # instead of silently rewriting them at the wire layer.
  def test_formatters_pass_through_explicit_duplicate_tool_call_ids
    messages = [
      { role: "assistant", content: "",
        tool_calls: [{ "id" => "dup1", "tool" => "a", "args" => {} },
                     { "id" => "dup1", "tool" => "b", "args" => {} }] },
      { role: "tool", tool_call_id: "dup1", content: "1" },
      { role: "tool", tool_call_id: "dup1", content: "2" }
    ]

    openai = Rubik::LLM::OpenAIFormatter.new.format_messages(messages)
    assert_equal(["dup1", "dup1"], openai[0]["tool_calls"].map { |tc| tc["id"] })
    assert_equal(["dup1", "dup1"], openai[1..].map { |m| m["tool_call_id"] })

    anthropic = Rubik::LLM::AnthropicFormatter.new.format_messages(messages)
    assert_equal(["dup1", "dup1"], anthropic[0]["content"].map { |b| b["id"] })
    assert_equal(["dup1", "dup1"], anthropic[1]["content"].map { |b| b["tool_use_id"] })

    _instructions, items = Rubik::LLM::ResponsesFormatter.new.format_input(messages)
    assert_equal(["dup1", "dup1"], items.select { |i| i["type"] == "function_call" }.map { |i| i["call_id"] })
    assert_equal(["dup1", "dup1"],
                 items.select { |i| i["type"] == "function_call_output" }.map { |i| i["call_id"] })
  end

  def test_nbsp_only_call_id_counts_as_missing_and_gets_positional_fallback
    messages = [
      { role: "assistant", content: "",
        tool_calls: [{ "id" => "\u00A0", "tool" => "a", "args" => {} }] },
      { role: "tool", content: "1" }
    ]

    openai = Rubik::LLM::OpenAIFormatter.new.format_messages(messages)
    assert_equal(["call_fmt_0_0"], openai[0]["tool_calls"].map { |tc| tc["id"] })
    assert_equal(["call_fmt_0_0"], openai[1..].map { |m| m["tool_call_id"] })
  end

  # Issue #938: junk tool-call entries (non-Hash) are dropped instead of
  # crashing the per-dialect tool/args lookups; valid entries in the same
  # row survive verbatim.
  def test_formatters_drop_junk_tool_call_entries_and_keep_valid_ones
    messages = [
      { role: "assistant", content: "hi",
        tool_calls: ["junk", nil, { "id" => "c1", "tool" => "read_file", "args" => { "path" => "a.rb" } }] }
    ]

    openai = Rubik::LLM::OpenAIFormatter.new.format_messages(messages)
    assert_equal(["c1"], openai.first["tool_calls"].map { |tc| tc["id"] })
    assert_equal "read_file", openai.first["tool_calls"].first.dig("function", "name")

    anthropic = Rubik::LLM::AnthropicFormatter.new.format_messages(messages)
    tool_use = anthropic.first["content"].find { |b| b["type"] == "tool_use" }
    assert_equal "c1", tool_use["id"]
    assert_equal "read_file", tool_use["name"]

    ollama = Rubik::LLM::OllamaFormatter.new.format_messages(messages)
    assert_equal(["read_file"], ollama.first["tool_calls"].map { |tc| tc.dig("function", "name") })

    _instructions, items = Rubik::LLM::ResponsesFormatter.new.format_input(messages)
    assert_equal(["c1"], items.select { |i| i["type"] == "function_call" }.map { |i| i["call_id"] })
  end

  # Issue #938: a row whose tool_calls hold only junk must not emit an
  # empty `tool_calls: []` shell (strict providers 400 on it); it degrades
  # to content-only and is dropped when it has neither content nor calls.
  def test_all_junk_tool_calls_never_emit_an_empty_tool_calls_shell
    messages = [{ role: "assistant", content: "", tool_calls: ["junk", nil] }]

    assert_empty Rubik::LLM::OpenAIFormatter.new.format_messages(messages)
    assert_empty Rubik::LLM::AnthropicFormatter.new.format_messages(messages)
    assert_empty Rubik::LLM::OllamaFormatter.new.format_messages(messages)
    _instructions, items = Rubik::LLM::ResponsesFormatter.new.format_input(messages)
    assert_empty items

    with_content = [{ role: "assistant", content: "hi", tool_calls: ["junk"] }]
    expected = [{ "role" => "assistant", "content" => "hi" }]
    assert_equal expected, Rubik::LLM::OpenAIFormatter.new.format_messages(with_content)
    assert_equal expected, Rubik::LLM::AnthropicFormatter.new.format_messages(with_content)
    assert_equal expected, Rubik::LLM::OllamaFormatter.new.format_messages(with_content)
  end

  # Issue #938: a non-Array tool_calls value (String/Hash) is junk too and
  # must not crash any dialect or leave an empty shell behind.
  def test_non_array_tool_calls_values_are_treated_as_no_calls
    messages = [
      { role: "assistant", content: "hi", tool_calls: "junk" },
      { role: "assistant", content: "", tool_calls: { "tool" => "read_file", "args" => {} } }
    ]

    expected = [{ "role" => "assistant", "content" => "hi" }]
    assert_equal expected, Rubik::LLM::OpenAIFormatter.new.format_messages(messages)
    assert_equal expected, Rubik::LLM::AnthropicFormatter.new.format_messages(messages)
    assert_equal expected, Rubik::LLM::OllamaFormatter.new.format_messages(messages)

    _instructions, items = Rubik::LLM::ResponsesFormatter.new.format_input(messages)
    assert_equal [{ "role" => "assistant", "content" => [{ "type" => "output_text", "text" => "hi" }] }], items
  end

  # Issue #969: malformed-inside history entries ([{}]) carry no call —
  # no dialect may emit a nil-name wire call for them; an empty-content
  # row carrying only [{}] is dropped like the all-junk shell.
  def test_malformed_inside_tool_calls_never_emit_wire_calls
    with_content = [{ role: "assistant", content: "hi", tool_calls: [{}] }]
    expected = [{ "role" => "assistant", "content" => "hi" }]
    assert_equal expected, Rubik::LLM::OpenAIFormatter.new.format_messages(with_content)
    assert_equal expected, Rubik::LLM::AnthropicFormatter.new.format_messages(with_content)
    assert_equal expected, Rubik::LLM::OllamaFormatter.new.format_messages(with_content)
    _instructions, items = Rubik::LLM::ResponsesFormatter.new.format_input(with_content)
    assert_empty(items.select { |i| i["type"] == "function_call" })

    empty_only = [{ role: "assistant", content: "", tool_calls: [{}] }]
    assert_empty Rubik::LLM::OpenAIFormatter.new.format_messages(empty_only)
    assert_empty Rubik::LLM::AnthropicFormatter.new.format_messages(empty_only)
    assert_empty Rubik::LLM::OllamaFormatter.new.format_messages(empty_only)
  end

  # Issue #975: a tool_call_id-only history entry is tool-bearing like
  # an id-only entry — the wire call carries the real id and pairs with
  # the following tool result instead of orphaning it (name stays nil,
  # the pre-existing id-only class). A name-only entry emits its name
  # on the wire in every dialect (the "name" spelling is probed like
  # "tool", mirroring BaseProvider's stream fallback).
  def test_tool_call_id_only_entry_pairs_and_name_only_entry_emits_name
    paired = [
      { role: "assistant", content: "", tool_calls: [{ "tool_call_id" => "c1", "args" => {} }] },
      { role: "tool", content: "ok", tool_call_id: "c1" }
    ]
    openai = Rubik::LLM::OpenAIFormatter.new.format_messages(paired)
    assert_equal "c1", openai[0]["tool_calls"].first["id"]
    assert_equal "c1", openai[1]["tool_call_id"]

    anthropic = Rubik::LLM::AnthropicFormatter.new.format_messages(paired)
    assert_equal "c1", anthropic[0]["content"].first["id"]
    assert_equal "c1", anthropic[1]["content"].first["tool_use_id"]

    _instructions, items = Rubik::LLM::ResponsesFormatter.new.format_input(paired)
    assert_equal(["c1", "c1"], items.map { |i| i["call_id"] })

    name_only = [{ role: "assistant", content: "", tool_calls: [{ "name" => "calc", "args" => { "x" => 1 } }] }]
    assert_equal "calc", Rubik::LLM::OpenAIFormatter.new.format_messages(name_only).first["tool_calls"].first["function"]["name"]
    assert_equal "calc", Rubik::LLM::AnthropicFormatter.new.format_messages(name_only).first["content"].first["name"]
    assert_equal "calc", Rubik::LLM::OllamaFormatter.new.format_messages(name_only).first["tool_calls"].first["function"]["name"]
    _instructions, items = Rubik::LLM::ResponsesFormatter.new.format_input(name_only)
    assert_equal "calc", items.first["name"]
  end

  # Issue #938: a non-Array top-level history must not raise in any dialect
  # (Responses tolerated it already); a bare Hash is a one-row history.
  def test_non_array_history_is_tolerated_by_all_dialects
    assert_empty Rubik::LLM::OpenAIFormatter.new.format_messages("junk")
    assert_empty Rubik::LLM::AnthropicFormatter.new.format_messages("junk")
    assert_empty Rubik::LLM::OllamaFormatter.new.format_messages("junk")
    _instructions, items = Rubik::LLM::ResponsesFormatter.new.format_input("junk")
    assert_empty items

    single = { role: "user", content: "hi" }
    expected = [{ "role" => "user", "content" => "hi" }]
    assert_equal expected, Rubik::LLM::OpenAIFormatter.new.format_messages(single)
    assert_equal expected, Rubik::LLM::AnthropicFormatter.new.format_messages(single)
    assert_equal expected, Rubik::LLM::OllamaFormatter.new.format_messages(single)
    _instructions, items = Rubik::LLM::ResponsesFormatter.new.format_input(single)
    assert_equal [{ "role" => "user", "content" => [{ "type" => "input_text", "text" => "hi" }] }], items
  end

  # Issue #938: junk and nil rows are skipped by every dialect instead of
  # crashing row access.
  def test_junk_rows_are_skipped_across_all_dialects
    messages = ["junk", nil, 42, { role: "user", content: "hi" }]

    expected = [{ "role" => "user", "content" => "hi" }]
    assert_equal expected, Rubik::LLM::OpenAIFormatter.new.format_messages(messages)
    assert_equal expected, Rubik::LLM::AnthropicFormatter.new.format_messages(messages)
    assert_equal expected, Rubik::LLM::OllamaFormatter.new.format_messages(messages)
    _instructions, items = Rubik::LLM::ResponsesFormatter.new.format_input(messages)
    assert_equal [{ "role" => "user", "content" => [{ "type" => "input_text", "text" => "hi" }] }], items
  end

  # Issue #938 follow-up: non-Hash tool definitions are dropped with a warn
  # by every dialect instead of crashing `tool.key?`; a single Hash tool
  # and a non-Array tools value are tolerated too.
  def test_format_tools_skips_junk_entries_across_dialects
    tools = ["junk", nil, { name: "calc", description: "d", params_schema: { type: "object", properties: {} } }]

    capture_io do
      assert_equal(["calc"], Rubik::LLM::OpenAIFormatter.new.format_tools(tools).map { |t| t.dig(:function, :name) })
      assert_equal(["calc"], Rubik::LLM::AnthropicFormatter.new.format_tools(tools).map { |t| t[:name] })
      assert_equal(["calc"], Rubik::LLM::OllamaFormatter.new.format_tools(tools).map { |t| t.dig(:function, :name) })
      assert_equal(["calc"], Rubik::LLM::ResponsesFormatter.new.format_tools(tools).map { |t| t["name"] })
    end

    single = { name: "calc" }
    assert_equal 1, Rubik::LLM::OpenAIFormatter.new.format_tools(single).size
    assert_equal 1, Rubik::LLM::AnthropicFormatter.new.format_tools(single).size
    assert_equal 1, Rubik::LLM::OllamaFormatter.new.format_tools(single).size
    assert_equal 1, Rubik::LLM::ResponsesFormatter.new.format_tools(single).size
    capture_io do
      assert_empty Rubik::LLM::OpenAIFormatter.new.format_tools("junk")
    end
  end

  # Issue #938 follow-up: OpenAI's leading-system placement checks the first
  # emitted row, not the raw input index, so a skipped junk row cannot demote
  # the opening system prompt to a mid-conversation user notice.
  def test_openai_keeps_leading_system_role_after_skipped_junk_row
    messages = ["junk", { role: "system", content: "SYS" }, { role: "user", content: "hi" }]

    expected = [
      { "role" => "system", "content" => "SYS" },
      { "role" => "user", "content" => "hi" }
    ]
    assert_equal expected, Rubik::LLM::OpenAIFormatter.new.format_messages(messages)
    # Anthropic and Ollama never rewrite system rows positionally.
    assert_equal expected, Rubik::LLM::AnthropicFormatter.new.format_messages(messages)
    assert_equal expected, Rubik::LLM::OllamaFormatter.new.format_messages(messages)
  end

  # Issue #938 follow-up: non-Array Enumerable histories still work like on
  # main (OpenAI iterated messages.each, Responses used Array(messages)).
  def test_enumerable_history_is_accepted_and_scalars_still_rejected
    rows = [{ role: "user", content: "hi" }, { role: "assistant", content: "yo" }]
    expected_openai = [
      { "role" => "user", "content" => "hi" },
      { "role" => "assistant", "content" => "yo" }
    ]
    assert_equal expected_openai, Rubik::LLM::OpenAIFormatter.new.format_messages(rows.each)

    _instructions, items = Rubik::LLM::ResponsesFormatter.new.format_input(rows.each)
    assert_equal [
      { "role" => "user", "content" => [{ "type" => "input_text", "text" => "hi" }] },
      { "role" => "assistant", "content" => [{ "type" => "output_text", "text" => "yo" }] }
    ], items

    assert_empty Rubik::LLM::BaseFormatter.history_rows("junk")
    assert_empty Rubik::LLM::BaseFormatter.history_rows(42)
  end

  # Issue #1296: after MessageSanitizer.normalize, OpenAI, Anthropic, and
  # Responses formatters never receive or emit orphan tool results.
  def test_normalized_history_emits_no_orphan_tool_messages_across_dialects
    history = [
      { role: "tool", tool_call_id: "lead_orphan", content: "stale" },
      { role: "user", content: "run check" },
      { role: "tool", tool_call_id: "mid_orphan", content: "stale" },
      { role: "assistant", content: nil, tool_calls: [{ id: "c1", tool: "read_file", args: {} }] },
      { role: "tool", tool_call_id: "c1", content: "ok" },
      { role: "tool", tool_call_id: "wrong_id", content: "stale" }
    ]
    normalized = Rubik::LLM::MessageSanitizer.normalize(history)

    openai = Rubik::LLM::OpenAIFormatter.new.format_messages(normalized)
    assert_equal(["user", "assistant", "tool"], openai.map { |m| m["role"] })
    assert_equal("c1", openai.last["tool_call_id"])

    anthropic = Rubik::LLM::AnthropicFormatter.new.format_messages(normalized)
    tool_results = anthropic.flat_map { |m| m["content"].is_a?(Array) ? m["content"].select { |b| b["type"] == "tool_result" } : [] }
    assert_equal(["c1"], tool_results.map { |b| b["tool_use_id"] })

    _instructions, items = Rubik::LLM::ResponsesFormatter.new.format_input(normalized)
    outputs = items.select { |item| item["type"] == "function_call_output" }
    assert_equal(["c1"], outputs.map { |item| item["call_id"] })
  end

  # Issue #1302: after MessageSanitizer.normalize, unanswered single and
  # parallel tool_calls emit paired tool results across OpenAI, Anthropic,
  # and Responses dialects so strict providers never 400 on missing outputs.
  def test_normalized_interrupted_tool_calls_emit_paired_results_across_dialects
    history = [
      { role: "user", content: "inspect" },
      { role: "assistant", content: "starting",
        tool_calls: [{ id: "c1", tool: "read_file", args: {} }, { id: "c2", tool: "run_tests", args: {} }] },
      { role: "tool", tool_call_id: "c1", tool_name: "read_file", content: "ok" },
      { role: "user", content: "continue" },
      { role: "assistant", content: nil, tool_calls: [{ id: "c3", tool: "grep_search", args: {} }] }
    ]
    normalized = Rubik::LLM::MessageSanitizer.normalize(history)

    openai = Rubik::LLM::OpenAIFormatter.new.format_messages(normalized)
    assert_equal(["user", "assistant", "tool", "tool", "user", "assistant", "tool"], openai.map { |m| m["role"] })
    openai_calls = openai.flat_map { |m| Array(m["tool_calls"]).map { |tc| tc["id"] } }
    openai_results = openai.select { |m| m["role"] == "tool" }.map { |m| m["tool_call_id"] }
    assert_equal(["c1", "c2", "c3"], openai_calls)
    assert_equal(openai_calls, openai_results)

    anthropic = Rubik::LLM::AnthropicFormatter.new.format_messages(normalized)
    anth_uses = anthropic.flat_map { |m| m["content"].is_a?(Array) ? m["content"].select { |b| b["type"] == "tool_use" }.map { |b| b["id"] } : [] }
    anth_results = anthropic.flat_map { |m| m["content"].is_a?(Array) ? m["content"].select { |b| b["type"] == "tool_result" }.map { |b| b["tool_use_id"] } : [] }
    assert_equal(["c1", "c2", "c3"], anth_uses)
    assert_equal(anth_uses, anth_results)

    _instructions, items = Rubik::LLM::ResponsesFormatter.new.format_input(normalized)
    resp_calls = items.select { |i| i["type"] == "function_call" }.map { |i| i["call_id"] }
    resp_outputs = items.select { |i| i["type"] == "function_call_output" }.map { |i| i["call_id"] }
    assert_equal(["c1", "c2", "c3"], resp_calls)
    assert_equal(resp_calls, resp_outputs)
  end

  def test_normalized_idless_interrupted_tool_calls_pair_across_dialects
    history = [
      { role: "user", content: "run" },
      { role: "assistant", content: nil,
        tool_calls: [{ "id" => "c1", "tool" => "a", "args" => {} }, { "tool" => "b", "args" => {} }] },
      { role: "tool", content: "anon-ok" }
    ]
    normalized = Rubik::LLM::MessageSanitizer.normalize(history)

    openai = Rubik::LLM::OpenAIFormatter.new.format_messages(normalized)
    openai_calls = openai.flat_map { |m| Array(m["tool_calls"]).map { |tc| tc["id"] } }
    openai_results = openai.select { |m| m["role"] == "tool" }.map { |m| m["tool_call_id"] }
    assert_equal(openai_calls, openai_results)

    anthropic = Rubik::LLM::AnthropicFormatter.new.format_messages(normalized)
    anth_uses = anthropic.flat_map { |m| m["content"].is_a?(Array) ? m["content"].select { |b| b["type"] == "tool_use" }.map { |b| b["id"] } : [] }
    anth_results = anthropic.flat_map { |m| m["content"].is_a?(Array) ? m["content"].select { |b| b["type"] == "tool_result" }.map { |b| b["tool_use_id"] } : [] }
    assert_equal(anth_uses, anth_results)

    _instructions, items = Rubik::LLM::ResponsesFormatter.new.format_input(normalized)
    resp_calls = items.select { |i| i["type"] == "function_call" }.map { |i| i["call_id"] }
    resp_outputs = items.select { |i| i["type"] == "function_call_output" }.map { |i| i["call_id"] }
    assert_equal(resp_calls, resp_outputs)
  end
end
