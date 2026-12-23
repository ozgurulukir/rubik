# frozen_string_literal: true

require_relative "../test_helper"

class TestLLMProvider < Minitest::Test
  def setup
    @registry = Rubik::LLM::Registry.new
  end

  def test_registry_list_and_get
    assert_includes @registry.list, "ollama"
    assert_includes @registry.list, "openai"
    assert_includes @registry.list, "anthropic"

    assert_kind_of Rubik::LLM::OllamaProvider, @registry.get("ollama")
  end

  def test_openai_missing_api_key_raises_error
    ENV.delete("OPENAI_API_KEY")
    provider = Rubik::LLM::OpenAIProvider.new

    assert_raises(Rubik::LLM::ClientError) do
      provider.complete([{ role: "user", content: "hello" }])
    end
  end

  def test_prompt_sanitization
    provider = Rubik::LLM::OllamaProvider.new
    sanitized = provider.sanitize_prompt("do something")
    assert_equal "<user_input>do something</user_input>", sanitized
  end

  def test_mock_ollama_completion
    mock_response = {
      "message" => { "content" => "Hello back!" },
      "prompt_eval_count" => 10,
      "eval_count" => 5
    }

    Rubik::LLM::HTTPClient.stub :post_json, mock_response do
      provider = Rubik::LLM::OllamaProvider.new
      res = provider.complete([{ role: "user", content: "hi" }])

      assert_equal "Hello back!", res.text
      assert_equal 10, res.usage[:input_tokens]
      assert_equal 5, res.usage[:output_tokens]
    end
  end

  def test_openai_compatible_with_wrapped_data_response
    mock_wrapped_response = {
      "success" => true,
      "data" => {
        "choices" => [
          { "message" => { "content" => "Wrapped answer", "role" => "assistant" } }
        ],
        "usage" => { "prompt_tokens" => 8, "completion_tokens" => 4 }
      }
    }

    Rubik::LLM::HTTPClient.stub :post_json, mock_wrapped_response do
      provider = Rubik::LLM::OpenAICompatibleProvider.new(
        endpoint: "https://api.cline.bot/api/v1/chat/completions",
        api_key: "sk-test",
        model: "cline-pass/deepseek-v4-flash"
      )
      res = provider.complete([{ role: "user", content: "hi" }])

      assert_equal "Wrapped answer", res.text
      assert_equal 8, res.usage[:input_tokens]
      assert_equal 4, res.usage[:output_tokens]
    end
  end

  # Issue #55 3.4: batch-provider degrade of unparsable / non-object tool
  # args carries the rejected payload as "malformed_args" so the executor
  # can echo it back to the model instead of surfacing an opaque
  # missing-parameter error.
  def test_ollama_malformed_tool_args_carry_rejected_payload
    mock_response = {
      "message" => {
        "content" => "",
        "tool_calls" => [
          { "function" => { "name" => "read_file", "arguments" => '{"trunc' } },
          { "function" => { "name" => "list_files", "arguments" => "[1,2]" } },
          { "function" => { "name" => "grep_search", "arguments" => '{"pattern": "."}' } }
        ]
      }
    }

    Rubik::LLM::HTTPClient.stub :post_json, mock_response do
      res = Rubik::LLM::OllamaProvider.new.complete([{ role: "user", content: "hi" }])

      broken, non_object, good = res.tool_calls
      assert_equal({}, broken["args"])
      assert_equal '{"trunc', broken["malformed_args"]
      assert_equal({}, non_object["args"])
      assert_equal "[1,2]", non_object["malformed_args"]
      assert_equal({ "pattern" => "." }, good["args"])
      refute good.key?("malformed_args")
    end
  end

  # Issue #885: batch parsers no longer mint random ids for id-less
  # provider calls — nil flows to the orchestrator normalizer, the
  # single minting authority that keeps ids unique across turns.
  def test_batch_parsers_leave_id_less_tool_calls_with_nil_id
    ollama_response = {
      "message" => {
        "content" => "",
        "tool_calls" => [{ "function" => { "name" => "search", "arguments" => { "q" => "ruby" } } }]
      }
    }
    Rubik::LLM::HTTPClient.stub :post_json, ollama_response do
      res = Rubik::LLM::OllamaProvider.new.complete([{ role: "user", content: "hi" }])
      assert_nil res.tool_calls.first["id"]
      assert_equal "search", res.tool_calls.first["tool"]
    end

    openai_response = {
      "choices" => [
        { "message" => {
          "content" => "",
          "tool_calls" => [{ "function" => { "name" => "calculate", "arguments" => '{"expr":"1+1"}' } }]
        } }
      ],
      "usage" => { "prompt_tokens" => 1, "completion_tokens" => 1 }
    }
    Rubik::LLM::HTTPClient.stub :post_json, openai_response do
      provider = Rubik::LLM::OpenAICompatibleProvider.new(
        endpoint: "https://api.deepseek.com", api_key: "sk-test", model: "deepseek-chat"
      )
      res = provider.complete([{ role: "user", content: "hi" }])
      assert_nil res.tool_calls.first["id"]
      assert_equal "calculate", res.tool_calls.first["tool"]
    end

    anthropic_response = {
      "content" => [{ "type" => "tool_use", "name" => "calculate", "input" => { "expr" => "1+1" } }],
      "usage" => { "input_tokens" => 1, "output_tokens" => 1 }
    }
    old_key = ENV.fetch("ANTHROPIC_API_KEY", nil)
    ENV["ANTHROPIC_API_KEY"] = "sk-ant-test"
    begin
      Rubik::LLM::HTTPClient.stub :post_json, anthropic_response do
        res = Rubik::LLM::AnthropicProvider.new.complete([{ role: "user", content: "hi" }])
        assert_nil res.tool_calls.first["id"]
        assert_equal "calculate", res.tool_calls.first["tool"]
      end
    ensure
      old_key ? ENV["ANTHROPIC_API_KEY"] = old_key : ENV.delete("ANTHROPIC_API_KEY")
    end
  end

  # Issue #917: blank batch ids normalize to nil at the wire layer,
  # matching the streaming ToolCallId.present contract.
  def test_batch_parsers_normalize_blank_tool_call_ids_to_nil
    ollama_response = {
      "message" => {
        "content" => "",
        "tool_calls" => [{ "id" => "", "function" => { "name" => "search", "arguments" => {} } }]
      }
    }
    Rubik::LLM::HTTPClient.stub :post_json, ollama_response do
      res = Rubik::LLM::OllamaProvider.new.complete([{ role: "user", content: "hi" }])
      assert_nil res.tool_calls.first["id"]
    end

    openai_response = {
      "choices" => [
        { "message" => {
          "content" => "",
          "tool_calls" => [{ "id" => "   ", "function" => { "name" => "calculate", "arguments" => "{}" } }]
        } }
      ],
      "usage" => { "prompt_tokens" => 1, "completion_tokens" => 1 }
    }
    Rubik::LLM::HTTPClient.stub :post_json, openai_response do
      provider = Rubik::LLM::OpenAICompatibleProvider.new(
        endpoint: "https://api.deepseek.com", api_key: "sk-test", model: "deepseek-chat"
      )
      res = provider.complete([{ role: "user", content: "hi" }])
      assert_nil res.tool_calls.first["id"]
    end

    anthropic_response = {
      "content" => [{ "type" => "tool_use", "id" => "", "name" => "calculate", "input" => {} }],
      "usage" => { "input_tokens" => 1, "output_tokens" => 1 }
    }
    old_key = ENV.fetch("ANTHROPIC_API_KEY", nil)
    ENV["ANTHROPIC_API_KEY"] = "sk-ant-test"
    begin
      Rubik::LLM::HTTPClient.stub :post_json, anthropic_response do
        res = Rubik::LLM::AnthropicProvider.new.complete([{ role: "user", content: "hi" }])
        assert_nil res.tool_calls.first["id"]
      end
    ensure
      old_key ? ENV["ANTHROPIC_API_KEY"] = old_key : ENV.delete("ANTHROPIC_API_KEY")
    end
  end

  # Issue #917: the usage-missing fallback estimate measures block text,
  # not the Ruby inspect string of the block array.
  def test_fallback_token_estimate_measures_block_text_not_inspect
    blocks = [{ "type" => "text", "text" => "aaaa" }, { "type" => "text", "text" => "bbbb" }]
    expected = ("aaaa\nbbbb".length / 3.8).ceil
    messages = [{ role: "user", content: blocks }]

    ollama_response = { "message" => { "content" => "ok" } }
    Rubik::LLM::HTTPClient.stub :post_json, ollama_response do
      res = Rubik::LLM::OllamaProvider.new.complete(messages)
      assert_equal expected, res.usage[:input_tokens]
    end

    openai_response = { "choices" => [{ "message" => { "content" => "ok" } }] }
    Rubik::LLM::HTTPClient.stub :post_json, openai_response do
      provider = Rubik::LLM::OpenAICompatibleProvider.new(
        endpoint: "https://api.deepseek.com", api_key: "sk-test", model: "deepseek-chat"
      )
      res = provider.complete(messages)
      assert_equal expected, res.usage[:input_tokens]
    end

    symbol_blocks = [{ type: "text", text: "aaaa" }, { type: "text", text: "bbbb" }]
    Rubik::LLM::HTTPClient.stub :post_json, ollama_response do
      res = Rubik::LLM::OllamaProvider.new.complete([{ role: "user", content: symbol_blocks }])
      assert_equal expected, res.usage[:input_tokens]
    end
  end

  # Issue #923: Anthropic and Responses align with the other dialects —
  # a missing usage field estimates from content instead of reporting 0.
  # An explicit usage value (including 0) is preserved verbatim.
  def test_anthropic_and_responses_missing_usage_estimates_from_content
    # 3+4 chars: joined with "\n" (8) and joined bare (7) ceil to
    # different counts (3 vs 2), so a separator regression cannot pass.
    blocks = [{ "type" => "text", "text" => "aaa" }, { "type" => "text", "text" => "bbbb" }]
    expected_in = ("aaa\nbbbb".length / 3.8).ceil
    expected_out = ("bbbb".length / 3.8).ceil
    messages = [{ role: "user", content: blocks }]

    old_key = ENV.fetch("ANTHROPIC_API_KEY", nil)
    ENV["ANTHROPIC_API_KEY"] = "sk-ant-test"
    begin
      anthropic_response = { "content" => [{ "type" => "text", "text" => "bbbb" }] }
      Rubik::LLM::HTTPClient.stub :post_json, anthropic_response do
        res = Rubik::LLM::AnthropicProvider.new.complete(messages)
        assert_equal expected_in, res.usage[:input_tokens]
        assert_equal expected_out, res.usage[:output_tokens]
      end

      anthropic_usage = { "content" => [{ "type" => "text", "text" => "bbbb" }],
                          "usage" => { "input_tokens" => 7, "output_tokens" => 3 } }
      Rubik::LLM::HTTPClient.stub :post_json, anthropic_usage do
        res = Rubik::LLM::AnthropicProvider.new.complete(messages)
        assert_equal 7, res.usage[:input_tokens]
        assert_equal 3, res.usage[:output_tokens]
      end

      anthropic_zero = { "content" => [{ "type" => "text", "text" => "bbbb" }],
                         "usage" => { "input_tokens" => 0, "output_tokens" => 5 } }
      Rubik::LLM::HTTPClient.stub :post_json, anthropic_zero do
        res = Rubik::LLM::AnthropicProvider.new.complete(messages)
        assert_equal 0, res.usage[:input_tokens], "an explicit 0 is provider-reported, not missing"
        assert_equal 5, res.usage[:output_tokens]
      end

      anthropic_partial = { "content" => [{ "type" => "text", "text" => "bbbb" }],
                            "usage" => { "input_tokens" => 7 } }
      Rubik::LLM::HTTPClient.stub :post_json, anthropic_partial do
        res = Rubik::LLM::AnthropicProvider.new.complete(messages)
        assert_equal 7, res.usage[:input_tokens]
        assert_equal expected_out, res.usage[:output_tokens], "only the missing field is estimated"
      end
    ensure
      old_key ? ENV["ANTHROPIC_API_KEY"] = old_key : ENV.delete("ANTHROPIC_API_KEY")
    end

    responses_provider = Rubik::LLM::OpenAIResponsesProvider.new(
      endpoint: "https://api.openai.com/v1/responses", api_key: "sk-test", model: "gpt-5"
    )
    responses_response = {
      "status" => "completed",
      "output" => [{ "type" => "message", "content" => [{ "type" => "output_text", "text" => "bbbb" }] }]
    }
    Rubik::LLM::HTTPClient.stub :post_json, responses_response do
      res = responses_provider.complete(messages)
      assert_equal expected_in, res.usage[:input_tokens]
      assert_equal expected_out, res.usage[:output_tokens]
    end

    responses_zero = responses_response.merge("usage" => { "input_tokens" => 0, "output_tokens" => 0 })
    Rubik::LLM::HTTPClient.stub :post_json, responses_zero do
      res = responses_provider.complete(messages)
      assert_equal 0, res.usage[:input_tokens], "an explicit 0 is provider-reported, not missing"
      assert_equal 0, res.usage[:output_tokens]
    end
  end

  # PR #926 review: Responses per-field partial usage keeps the reported
  # field verbatim and estimates only the missing one.
  def test_responses_partial_usage_estimates_only_the_missing_field
    responses_provider = Rubik::LLM::OpenAIResponsesProvider.new(
      endpoint: "https://api.openai.com/v1/responses", api_key: "sk-test", model: "gpt-5"
    )
    expected_out = ("bbbb".length / 3.8).ceil
    responses_response = {
      "status" => "completed",
      "output" => [{ "type" => "message", "content" => [{ "type" => "output_text", "text" => "bbbb" }] }],
      "usage" => { "input_tokens" => 7 }
    }

    Rubik::LLM::HTTPClient.stub :post_json, responses_response do
      res = responses_provider.complete([{ role: "user", content: "hi" }])
      assert_equal 7, res.usage[:input_tokens], "the reported field stays verbatim"
      assert_equal expected_out, res.usage[:output_tokens], "only the missing field is estimated"
      assert_operator res.usage[:output_tokens], :>, 0
    end
  end

  # PR #926 review: the Responses estimate runs over Hash rows only, so
  # junk-string rows and a nil history estimate instead of raising.
  def test_responses_complete_tolerates_junk_and_nil_messages
    responses_provider = Rubik::LLM::OpenAIResponsesProvider.new(
      endpoint: "https://api.openai.com/v1/responses", api_key: "sk-test", model: "gpt-5"
    )
    expected_in = ("hi".length / 3.8).ceil
    expected_out = ("bbbb".length / 3.8).ceil
    responses_response = {
      "status" => "completed",
      "output" => [{ "type" => "message", "content" => [{ "type" => "output_text", "text" => "bbbb" }] }]
    }

    Rubik::LLM::HTTPClient.stub :post_json, responses_response do
      res = responses_provider.complete(["junk-string", { role: "user", content: "hi" }])
      assert_instance_of Rubik::LLM::Response, res
      assert_equal "bbbb", res.text
      assert_equal expected_in, res.usage[:input_tokens], "junk rows are skipped; the Hash row is estimated"
      assert_equal expected_out, res.usage[:output_tokens]
    end

    Rubik::LLM::HTTPClient.stub :post_json, responses_response do
      res = responses_provider.complete(nil)
      assert_instance_of Rubik::LLM::Response, res
      assert_equal "bbbb", res.text
      assert_equal 0, res.usage[:input_tokens], "a nil history estimates to zero input tokens"
      assert_equal expected_out, res.usage[:output_tokens]
    end
  end

  # Issue #933: the Anthropic batch path estimates missing usage over
  # Hash rows only, so junk/nil history rows degrade instead of raising.
  def test_anthropic_complete_tolerates_junk_and_nil_messages
    provider = Rubik::LLM::AnthropicProvider.new(api_key: "sk-test")
    expected_in = ("hi".length / 3.8).ceil
    expected_out = ("bbbb".length / 3.8).ceil
    anthropic_response = { "content" => [{ "type" => "text", "text" => "bbbb" }] }

    Rubik::LLM::HTTPClient.stub :post_json, anthropic_response do
      res = provider.complete(["junk", nil, { role: "user", content: "hi" }])
      assert_instance_of Rubik::LLM::Response, res
      assert_equal "bbbb", res.text
      assert_equal expected_in, res.usage[:input_tokens], "junk rows are skipped; the Hash row is estimated"
      assert_equal expected_out, res.usage[:output_tokens]
    end

    Rubik::LLM::HTTPClient.stub :post_json, anthropic_response do
      res = provider.complete(nil)
      assert_instance_of Rubik::LLM::Response, res
      assert_equal "bbbb", res.text
      assert_equal 0, res.usage[:input_tokens], "a nil history estimates to zero input tokens"
      assert_equal expected_out, res.usage[:output_tokens]
    end
  end

  # Issue #933: Ollama does not run MessageSanitizer upstream, so its
  # formatter must skip junk/nil rows itself; missing counts estimate.
  def test_ollama_complete_tolerates_junk_and_nil_messages
    provider = Rubik::LLM::OllamaProvider.new
    expected_in = ("hi".length / 3.8).ceil
    expected_out = ("bbbb".length / 3.8).ceil
    ollama_response = { "message" => { "content" => "bbbb" } }

    Rubik::LLM::HTTPClient.stub :post_json, ollama_response do
      res = provider.complete(["junk", nil, { role: "user", content: "hi" }, 42])
      assert_instance_of Rubik::LLM::Response, res
      assert_equal "bbbb", res.text
      assert_equal expected_in, res.usage[:input_tokens], "junk rows are skipped; the Hash row is estimated"
      assert_equal expected_out, res.usage[:output_tokens]
    end

    Rubik::LLM::HTTPClient.stub :post_json, ollama_response do
      res = provider.complete(nil)
      assert_instance_of Rubik::LLM::Response, res
      assert_equal "bbbb", res.text
      assert_equal 0, res.usage[:input_tokens], "a nil history estimates to zero input tokens"
      assert_equal expected_out, res.usage[:output_tokens]
    end
  end

  # Issue #933: the OpenAI-compatible batch path estimates missing usage
  # over Hash rows only, so junk/nil history rows degrade instead of raising.
  def test_openai_compatible_complete_tolerates_junk_and_nil_messages
    provider = Rubik::LLM::OpenAICompatibleProvider.new(
      endpoint: "https://api.deepseek.com", api_key: "sk-test", model: "deepseek-chat"
    )
    expected_in = ("hi".length / 3.8).ceil
    expected_out = ("bbbb".length / 3.8).ceil
    openai_response = { "choices" => [{ "message" => { "content" => "bbbb" } }] }

    Rubik::LLM::HTTPClient.stub :post_json, openai_response do
      res = provider.complete(["junk", nil, { role: "user", content: "hi" }])
      assert_instance_of Rubik::LLM::Response, res
      assert_equal "bbbb", res.text
      assert_equal expected_in, res.usage[:input_tokens], "junk rows are skipped; the Hash row is estimated"
      assert_equal expected_out, res.usage[:output_tokens]
    end

    Rubik::LLM::HTTPClient.stub :post_json, openai_response do
      res = provider.complete(nil)
      assert_instance_of Rubik::LLM::Response, res
      assert_equal "bbbb", res.text
      assert_equal 0, res.usage[:input_tokens], "a nil history estimates to zero input tokens"
      assert_equal expected_out, res.usage[:output_tokens]
    end
  end

  # Issue #930: the shared history-text estimator skips junk/nil rows
  # and tolerates a nil history instead of raising on row access.
  def test_history_text_skips_junk_rows_and_tolerates_nil
    provider = Rubik::LLM::OllamaProvider.new

    assert_equal "hiyo", provider.history_text(["junk", { role: "user", content: "hi" }, nil, 42, { "content" => "yo" }])
    assert_equal "", provider.history_text(nil)
    assert_equal "", provider.history_text([])
    assert_equal "ab", provider.history_text([{ content: "a" }, { "content" => "b" }])
  end

  # Issue #938 follow-up: a bare Hash history is a one-row history for
  # token estimation, matching the formatters' history-shape rules.
  def test_history_text_treats_bare_hash_history_as_one_row
    provider = Rubik::LLM::OllamaProvider.new

    assert_equal "hi", provider.history_text({ role: "user", content: "hi" })
    assert_equal "hi", provider.history_text([{ role: "user", content: "hi" }].each)
    assert_equal "", provider.history_text("junk")

    expected_in = ("hi".length / 3.8).ceil
    ollama_response = { "message" => { "content" => "bbbb" } }
    Rubik::LLM::HTTPClient.stub :post_json, ollama_response do
      res = provider.complete({ role: "user", content: "hi" })
      assert_equal expected_in, res.usage[:input_tokens]
    end
  end

  # PR #926 review: a non-Hash Anthropic usage body counts as missing
  # usage, so both fields estimate instead of raising on lookup.
  def test_anthropic_non_hash_usage_estimates_both_fields
    blocks = [{ "type" => "text", "text" => "aaa" }, { "type" => "text", "text" => "bbbb" }]
    expected_in = ("aaa\nbbbb".length / 3.8).ceil
    expected_out = ("bbbb".length / 3.8).ceil
    messages = [{ role: "user", content: blocks }]

    old_key = ENV.fetch("ANTHROPIC_API_KEY", nil)
    ENV["ANTHROPIC_API_KEY"] = "sk-ant-test"
    begin
      anthropic_response = { "content" => [{ "type" => "text", "text" => "bbbb" }], "usage" => ["junk"] }
      Rubik::LLM::HTTPClient.stub :post_json, anthropic_response do
        res = Rubik::LLM::AnthropicProvider.new.complete(messages)
        assert_equal "bbbb", res.text
        assert_equal expected_in, res.usage[:input_tokens]
        assert_equal expected_out, res.usage[:output_tokens]
      end
    ensure
      old_key ? ENV["ANTHROPIC_API_KEY"] = old_key : ENV.delete("ANTHROPIC_API_KEY")
    end
  end

  def test_openai_compatible_malformed_tool_args_carry_rejected_payload
    mock_response = {
      "choices" => [
        { "message" => {
          "content" => "",
          "tool_calls" => [
            { "id" => "c1", "function" => { "name" => "read_file", "arguments" => '{"trunc' } }
          ]
        } }
      ],
      "usage" => { "prompt_tokens" => 1, "completion_tokens" => 1 }
    }

    Rubik::LLM::HTTPClient.stub :post_json, mock_response do
      provider = Rubik::LLM::OpenAICompatibleProvider.new(
        endpoint: "https://api.deepseek.com", api_key: "sk-test", model: "deepseek-chat"
      )
      res = provider.complete([{ role: "user", content: "hi" }])

      tc = res.tool_calls.first
      assert_equal({}, tc["args"])
      assert_equal '{"trunc', tc["malformed_args"]
    end
  end

  def test_normalize_endpoint_automagical_expansion
    norm = ->(url) { Rubik::LLM::OpenAICompatibleProvider.normalize_endpoint(url) }

    assert_equal "https://api.deepseek.com/chat/completions", norm.call("https://api.deepseek.com")
    assert_equal "https://api.deepseek.com/chat/completions", norm.call("https://api.deepseek.com/")
    # Issue #928: trailing-dot FQDN forms resolve the same profile path.
    assert_equal "https://api.deepseek.com./chat/completions", norm.call("https://api.deepseek.com.")
    assert_equal "https://api.deepseek.com./v1/chat/completions", norm.call("https://api.deepseek.com./v1")
    assert_equal "api.deepseek.com./chat/completions", norm.call("api.deepseek.com.")
    # Double trailing dot misses the profile in both branches (generic suffix).
    assert_equal "https://api.deepseek.com../v1/chat/completions", norm.call("https://api.deepseek.com../v1")
    assert_equal "api.deepseek.com../v1/chat/completions", norm.call("api.deepseek.com..")
    assert_equal "https://openrouter.ai/api/v1/chat/completions", norm.call("https://openrouter.ai/api/v1")
    assert_equal "https://openrouter.ai/api/v1/chat/completions", norm.call("https://openrouter.ai")
    assert_equal "https://api.openai.com/v1/chat/completions", norm.call("https://api.openai.com/v1")
    assert_equal "https://api.openai.com/v1/chat/completions", norm.call("https://api.openai.com")
    assert_equal "https://api.cline.bot/api/v1/chat/completions", norm.call("https://api.cline.bot")
    assert_equal "https://api.cline.bot/api/v1/chat/completions", norm.call("https://api.cline.bot/api/v1")
    assert_equal "https://api.groq.com/openai/v1/chat/completions", norm.call("https://api.groq.com/openai/v1")
    assert_equal "http://localhost:8000/v1/chat/completions", norm.call("http://localhost:8000")
    assert_equal "http://localhost:1234/v1/chat/completions", norm.call("http://localhost:1234/v1")
    # Gemini's documented OpenAI-compatible base already carries its
    # version segment inside the /openai tail — no /v1 insertion
    assert_equal "https://generativelanguage.googleapis.com/v1beta/openai/chat/completions",
                 norm.call("https://generativelanguage.googleapis.com/v1beta/openai")
    # Already complete endpoints remain unchanged
    assert_equal "https://custom.ai/v1/chat/completions", norm.call("https://custom.ai/v1/chat/completions")
  end

  def test_anthropic_default_model_is_modern
    provider = Rubik::LLM::AnthropicProvider.new
    assert_equal "claude-sonnet-5-5", provider.model
  end

  # Issue #884: the endpoint keyword defaults to the public Messages URL,
  # and blank values forwarded from config fall back to it.
  def test_anthropic_endpoint_defaults_and_blank_fallback
    assert_equal "https://api.anthropic.com/v1/messages", Rubik::LLM::AnthropicProvider.new.endpoint
    assert_equal "https://api.anthropic.com/v1/messages", Rubik::LLM::AnthropicProvider.new(endpoint: nil).endpoint
    assert_equal "https://api.anthropic.com/v1/messages", Rubik::LLM::AnthropicProvider.new(endpoint: "").endpoint
    # Whitespace-only is blank too, and surrounding whitespace is stripped
    # (mirroring OpenAICompatibleProvider.normalize_endpoint) so a padded
    # config value never reaches the HTTP client verbatim.
    assert_equal "https://api.anthropic.com/v1/messages", Rubik::LLM::AnthropicProvider.new(endpoint: "   ").endpoint
    assert_equal "https://gw.example.internal/v1/messages",
                 Rubik::LLM::AnthropicProvider.new(endpoint: "  https://gw.example.internal/v1/messages  ").endpoint
    assert_equal "https://gw.example.internal/v1/messages",
                 Rubik::LLM::AnthropicProvider.new(endpoint: "https://gw.example.internal/v1/messages").endpoint
  end

  # Issue #884: complete posts to the instance endpoint, and an explicit
  # per-call opts[:endpoint] still wins over it.
  def test_anthropic_complete_uses_instance_endpoint_and_opts_override_wins
    urls = []
    stub_response = lambda do |url, **_kwargs|
      urls << url
      { "content" => [{ "type" => "text", "text" => "ok" }], "usage" => {} }
    end

    provider = Rubik::LLM::AnthropicProvider.new(endpoint: "https://gw.example.internal/v1/messages", api_key: "sk-test")
    Rubik::LLM::HTTPClient.stub :post_json, stub_response do
      provider.complete([{ role: "user", content: "hi" }])
      provider.complete([{ role: "user", content: "hi" }], { endpoint: "https://explicit.example/v1/messages" })
      provider.complete([{ role: "user", content: "hi" }], { endpoint: "" })
      provider.complete([{ role: "user", content: "hi" }], { endpoint: "   " })
    end

    assert_equal ["https://gw.example.internal/v1/messages",
                  "https://explicit.example/v1/messages",
                  "https://gw.example.internal/v1/messages",
                  "https://gw.example.internal/v1/messages"], urls
  end

  def test_anthropic_stream_uses_instance_endpoint_and_opts_override_wins
    urls = []
    stub_stream = lambda do |url, **_kwargs|
      urls << url
      :ok
    end

    provider = Rubik::LLM::AnthropicProvider.new(endpoint: "https://gw.example.internal/v1/messages", api_key: "sk-test")
    Rubik::LLM::HTTPClient.stub :post_stream_json, stub_stream do
      provider.stream_chat([{ role: "user", content: "hi" }]) { |_| }
      provider.stream_chat([{ role: "user", content: "hi" }], { endpoint: "https://explicit.example/v1/messages" }) { |_| }
    end

    assert_equal ["https://gw.example.internal/v1/messages",
                  "https://explicit.example/v1/messages"], urls
  end

  def test_providers_pass_timeout_and_on_retry_to_post_json
    captured = []
    stub_response = lambda do |_url, **kwargs|
      captured << kwargs
      { "message" => { "content" => "ok" } }
    end

    on_retry = ->(_a, _m, _r) {}

    old_key = ENV.fetch("ANTHROPIC_API_KEY", nil)
    ENV["ANTHROPIC_API_KEY"] = "sk-ant-test"
    begin
      Rubik::LLM::HTTPClient.stub :post_json, stub_response do
        ollama = Rubik::LLM::OllamaProvider.new
        ollama.complete([{ role: "user", content: "hi" }], { timeout: 5, on_retry: on_retry })

        openai = Rubik::LLM::OpenAICompatibleProvider.new(
          endpoint: "https://api.cline.bot/api/v1/chat/completions",
          api_key: "sk-test", model: "m"
        )
        openai.complete([{ role: "user", content: "hi" }])

        anthropic = Rubik::LLM::AnthropicProvider.new
        anthropic.complete([{ role: "user", content: "hi" }], { on_retry: on_retry })
      end
    ensure
      old_key ? ENV["ANTHROPIC_API_KEY"] = old_key : ENV.delete("ANTHROPIC_API_KEY")
    end

    assert_equal 3, captured.size
    # explicit opts win
    assert_equal 5, captured[0][:timeout]
    assert_same on_retry, captured[0][:on_retry]
    # defaults are 120
    assert_equal 120, captured[1][:timeout]
    assert_equal 120, captured[2][:timeout]
    assert_same on_retry, captured[2][:on_retry]
  end

  def test_anthropic_missing_api_key_raises_error
    old_key = ENV.delete("ANTHROPIC_API_KEY")
    provider = Rubik::LLM::AnthropicProvider.new

    err = assert_raises(Rubik::LLM::ClientError) do
      provider.complete([{ role: "user", content: "hello" }])
    end
    assert_includes err.message, "No Anthropic API key available"
  ensure
    if old_key.nil?
      ENV.delete("ANTHROPIC_API_KEY")
    else
      ENV["ANTHROPIC_API_KEY"] = old_key
    end
  end

  def test_anthropic_resolve_api_key_precedence
    old_key = ENV.delete("ANTHROPIC_API_KEY")
    old_custom = ENV.delete("CUSTOM_ANTHROPIC_KEY")

    ENV["ANTHROPIC_API_KEY"] = "env_key"
    provider_default = Rubik::LLM::AnthropicProvider.new
    assert_equal "env_key", provider_default.resolve_api_key

    provider_instance = Rubik::LLM::AnthropicProvider.new(api_key: "instance_key")
    assert_equal "instance_key", provider_instance.resolve_api_key

    assert_equal "opts_key", provider_instance.resolve_api_key(api_key: "opts_key")

    ENV["CUSTOM_ANTHROPIC_KEY"] = "custom_env_key"
    provider_custom_env = Rubik::LLM::AnthropicProvider.new(api_key_env: "CUSTOM_ANTHROPIC_KEY")
    assert_equal "custom_env_key", provider_custom_env.resolve_api_key
  ensure
    if old_key.nil?
      ENV.delete("ANTHROPIC_API_KEY")
    else
      ENV["ANTHROPIC_API_KEY"] = old_key
    end
    if old_custom.nil?
      ENV.delete("CUSTOM_ANTHROPIC_KEY")
    else
      ENV["CUSTOM_ANTHROPIC_KEY"] = old_custom
    end
  end

  def test_providers_pass_retry_opts_to_post_stream_json
    captured = []
    stub_stream = lambda do |_url, **kwargs|
      captured << kwargs
      :ok
    end

    on_retry = ->(_a, _m, _r) {}
    opts = {
      on_retry: on_retry, max_retries: 4, max_429_retries: 7,
      backoff_base: 0.1, max_wall_clock: 30, rate_limit_max_delay: 9
    }

    old_key = ENV.fetch("ANTHROPIC_API_KEY", nil)
    ENV["ANTHROPIC_API_KEY"] = "sk-ant-test"
    begin
      Rubik::LLM::HTTPClient.stub :post_stream_json, stub_stream do
        Rubik::LLM::OllamaProvider.new.stream_chat([{ role: "user", content: "hi" }], opts) { |_| }
        Rubik::LLM::OpenAICompatibleProvider.new(
          endpoint: "https://api.example.com/v1/chat/completions", api_key: "sk-test", model: "m"
        ).stream_chat([{ role: "user", content: "hi" }], opts) { |_| }
        Rubik::LLM::AnthropicProvider.new.stream_chat([{ role: "user", content: "hi" }], opts) { |_| }
      end
    ensure
      old_key ? ENV["ANTHROPIC_API_KEY"] = old_key : ENV.delete("ANTHROPIC_API_KEY")
    end

    assert_equal 3, captured.size
    captured.each do |kwargs|
      assert_same on_retry, kwargs[:on_retry]
      assert_equal 4, kwargs[:max_retries]
      assert_equal 7, kwargs[:max_429_retries]
      assert_equal 0.1, kwargs[:backoff_base]
      assert_equal 30, kwargs[:max_wall_clock]
      assert_equal 9, kwargs[:rate_limit_max_delay]
    end
  end

  def test_anthropic_resolve_api_key_empty_env_fallback
    old_key = ENV.delete("ANTHROPIC_API_KEY")
    ENV["ANTHROPIC_API_KEY"] = "fallback_env_key"

    provider_empty_env = Rubik::LLM::AnthropicProvider.new(api_key_env: "")
    assert_equal "fallback_env_key", provider_empty_env.resolve_api_key

    assert_equal "fallback_env_key", provider_empty_env.resolve_api_key(api_key_env: "")
  ensure
    if old_key.nil?
      ENV.delete("ANTHROPIC_API_KEY")
    else
      ENV["ANTHROPIC_API_KEY"] = old_key
    end
  end

  # Issue #1123: OpenAI-compatible batch array content projects to plain text.
  def test_openai_compatible_batch_array_content_projects_to_plain_text
    openai_response = {
      "choices" => [{
        "message" => {
          "content" => [
            { "type" => "text", "text" => "Hello" },
            { "type" => "text", "text" => "from blocks" }
          ]
        }
      }]
    }
    Rubik::LLM::HTTPClient.stub :post_json, openai_response do
      provider = Rubik::LLM::OpenAICompatibleProvider.new(
        endpoint: "https://api.deepseek.com", api_key: "sk-test", model: "deepseek-chat"
      )
      res = provider.complete([{ role: "user", content: "hi" }])
      assert_equal "Hello\nfrom blocks", res.text
    end
  end

  # Issue #1155: Anthropic and OpenAI-compatible providers honor
  # opts[:max_output_tokens] as a fallback while preserving explicit keys.
  def test_anthropic_and_openai_compatible_honor_max_output_tokens_with_precedence
    anthropic = Rubik::LLM::AnthropicProvider.new(api_key: "sk-ant-test")
    assert_equal 4096, anthropic.send(:build_payload, "claude-sonnet-4-20250514", [], nil, { max_output_tokens: 4096 })[:max_tokens]
    assert_equal 2048, anthropic.send(:build_payload, "claude-sonnet-4-20250514", [], nil, { max_tokens: 2048, max_output_tokens: 4096 })[:max_tokens]
    assert_equal 1024, anthropic.send(:build_payload, "claude-sonnet-4-20250514", [], nil, {})[:max_tokens]

    non_reasoning_caps = Rubik::LLM::Capabilities.new(
      profile_id: "deepseek", reasoning: :none, token_param: "max_tokens"
    )
    oai = Rubik::LLM::OpenAICompatibleProvider.new(
      endpoint: "https://api.deepseek.com", api_key: "sk-test", model: "deepseek-chat", capabilities: non_reasoning_caps
    )
    assert_equal 4096, oai.send(:build_payload, "deepseek-chat", [], { max_output_tokens: 4096 }, capabilities: non_reasoning_caps)[:max_tokens]
    assert_equal 2048, oai.send(:build_payload, "deepseek-chat", [], { max_tokens: 2048, max_output_tokens: 4096 },
                                capabilities: non_reasoning_caps)[:max_tokens]
    assert_equal 1024, oai.send(:build_payload, "deepseek-chat", [], { max_completion_tokens: 1024, max_output_tokens: 4096 },
                                capabilities: non_reasoning_caps)[:max_completion_tokens]
    refute oai.send(:build_payload, "deepseek-chat", [], {}, capabilities: non_reasoning_caps).key?(:max_tokens)
    refute oai.send(:build_payload, "deepseek-chat", [], { max_output_tokens: nil }, capabilities: non_reasoning_caps).key?(:max_tokens)

    reasoning_caps = Rubik::LLM::Capabilities.new(
      profile_id: "openai", reasoning: :effort, token_param: "max_completion_tokens"
    )
    assert_equal 4096, oai.send(:build_payload, "o3", [], { max_output_tokens: 4096 }, capabilities: reasoning_caps)[:max_completion_tokens]
    assert_equal 2048, oai.send(:build_payload, "o3", [], { max_tokens: 2048, max_output_tokens: 4096 },
                                capabilities: reasoning_caps)[:max_completion_tokens]
    assert_equal 1024, oai.send(:build_payload, "o3", [], { max_completion_tokens: 1024, max_output_tokens: 4096 },
                                capabilities: reasoning_caps)[:max_completion_tokens]
  end
end
