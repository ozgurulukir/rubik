# frozen_string_literal: true

require_relative "../test_helper"

# G13 remainder: Orchestrator::Loop's defensive-config and tool-call parse
# arms — a hostile config object must degrade to the default, and malformed
# model JSON must parse to nil instead of raising into the step loop.
class TestOrchestratorLoopErrorPaths < Minitest::Test
  class FetchBoomConfig
    def fetch(*) = raise KeyError, "config exploded"
  end

  class NilFetchConfig
    def fetch(*) = nil
  end

  def setup
    @loop = Rubik::Orchestrator::Loop.new(
      provider: Object.new,
      tool_registry: Rubik::Tools::Registry.new,
      max_steps: 5
    )
  end

  def test_safe_config_returns_default_when_fetch_raises
    @loop.instance_variable_set(:@config, FetchBoomConfig.new)

    assert_equal 7, @loop.send(:safe_config, "agent.x", 7)
  end

  def test_safe_config_returns_default_when_fetch_is_nil
    @loop.instance_variable_set(:@config, NilFetchConfig.new)

    assert_equal "dflt", @loop.send(:safe_config, "agent.x", "dflt")
  end

  def test_parse_tool_call_malformed_json_returns_nil
    # Input must both start with "{" and end with "}" to reach JSON.parse at
    # all; otherwise the ternary returns nil before the parser runs.
    assert_nil Rubik::Orchestrator::TurnExecutor.parse_tool_call("{oops}")
    assert_nil Rubik::Orchestrator::TurnExecutor.parse_tool_call("plain assistant prose")
  end

  def test_parse_tool_call_valid_json_parses
    parsed = Rubik::Orchestrator::TurnExecutor.parse_tool_call('{"tool": "read_file"}')

    assert_equal({ "tool" => "read_file" }, parsed)
  end

  def test_parse_tool_call_keeps_a_newline_escape_inside_a_string_value
    # Issue #750: the pre-pass rewrote "\n" (a valid JSON escape) into a raw
    # newline inside the string, so the fragment became invalid JSON and the
    # fallback returned nil — the tool never ran. Both the bare and fenced
    # shapes must parse to the call with the real multi-line value intact.
    bare = '{"tool":"write_file","args":{"content":"line1\\nline2"}}'
    parsed = Rubik::Orchestrator::TurnExecutor.parse_tool_call(bare)
    refute_nil parsed
    assert_equal "line1\nline2", parsed.dig("args", "content")

    fenced = "```json\n#{bare}\n```"
    parsed = Rubik::Orchestrator::TurnExecutor.parse_tool_call(fenced)
    refute_nil parsed
    assert_equal "line1\nline2", parsed.dig("args", "content")
  end

  def test_parse_tool_call_repairs_bare_newlines_outside_strings_only_once
    # A literal "\n" between members (outside strings) is a repair candidate;
    # when the repaired copy is still invalid the fallback returns nil — a
    # second parser error must never escape into the step loop.
    repaired = Rubik::Orchestrator::TurnExecutor.parse_tool_call("{\"tool\":\"x\",\\n\"args\":{}}")
    assert_equal({ "tool" => "x", "args" => {} }, repaired)

    assert_nil Rubik::Orchestrator::TurnExecutor.parse_tool_call("{\"tool\":\"x\",\\n\"args\": }")
  end
end
