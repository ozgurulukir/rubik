# frozen_string_literal: true

require_relative "../test_helper"
require "open3"
require "rbconfig"

# Issue #744: the batch `complete` path must surface provider errors returned
# in-band on an HTTP 200 the same way the streaming path does, and each
# provider file must be loadable on its own.
class TestLLMBatchInBandErrors < Minitest::Test
  def test_openai_compatible_batch_in_band_error_raises_client_error
    response = { "error" => { "message" => "Insufficient credits", "type" => "insufficient_quota" } }

    Rubik::LLM::HTTPClient.stub :post_json, response do
      error = assert_raises(Rubik::LLM::ClientError) do
        Rubik::LLM::OpenAICompatibleProvider.new(api_key: "sk-test").complete([{ role: "user", content: "hi" }])
      end

      assert_equal "Insufficient credits", error.message
    end
  end

  def test_openai_compatible_batch_in_band_error_inside_data_wrapper_raises
    response = { "data" => { "error" => { "message" => "quota exhausted" } } }

    Rubik::LLM::HTTPClient.stub :post_json, response do
      error = assert_raises(Rubik::LLM::ClientError) do
        Rubik::LLM::OpenAICompatibleProvider.new(api_key: "sk-test").complete([{ role: "user", content: "hi" }])
      end

      assert_equal "quota exhausted", error.message
    end
  end

  def test_ollama_batch_in_band_error_raises_client_error
    Rubik::LLM::HTTPClient.stub :post_json, { "error" => "model not found" } do
      error = assert_raises(Rubik::LLM::ClientError) do
        Rubik::LLM::OllamaProvider.new.complete([{ role: "user", content: "hi" }])
      end

      assert_equal "model not found", error.message
    end
  end

  def test_empty_openai_in_band_error_is_not_treated_as_a_failure
    response = { "error" => {}, "choices" => [{ "message" => { "content" => "ok" } }] }

    Rubik::LLM::HTTPClient.stub :post_json, response do
      result = Rubik::LLM::OpenAICompatibleProvider.new(api_key: "sk-test").complete([{ role: "user", content: "hi" }])
      assert_equal "ok", result.text
    end
  end

  def test_empty_ollama_in_band_error_is_not_treated_as_a_failure
    Rubik::LLM::HTTPClient.stub :post_json, { "error" => "", "message" => { "content" => "ok" } } do
      result = Rubik::LLM::OllamaProvider.new.complete([{ role: "user", content: "hi" }])
      assert_equal "ok", result.text
    end
  end

  def test_openai_compatible_loads_standalone_with_message_sanitizer
    assert_provider_loads("rubik/llm/openai_compatible")
  end

  def test_anthropic_loads_standalone_with_message_sanitizer
    assert_provider_loads("rubik/llm/anthropic")
  end

  private

  def assert_provider_loads(feature)
    script = <<~RUBY
      require "#{feature}"
      abort "MessageSanitizer missing" unless defined?(Rubik::LLM::MessageSanitizer)
    RUBY
    _out, err, status = Open3.capture3(RbConfig.ruby, "-Ilib", "-e", script, chdir: File.expand_path("../..", __dir__))

    assert status.success?, "#{feature} is not loadable standalone: #{err}"
  end
end
