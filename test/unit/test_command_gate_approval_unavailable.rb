# frozen_string_literal: true

require "json"
require_relative "../test_helper"

# Issue #805: the unknown-command gate must let callers distinguish "the
# operator was asked and declined" (kind :unknown_command, unchanged) from
# "nobody could be asked" (kind :approval_unavailable) — a non-interactive
# session has no approval channel, so dead-end operator guidance gets its own
# kind. The fail-closed UNKNOWN classification itself is untouched.
class TestCommandGateApprovalUnavailable < Minitest::Test
  UNKNOWN_CMD = "nmap -sS 10.0.0.1"

  def setup
    @temp_dir = Dir.mktmpdir("rubik_gate_approval")
    @audit_file = File.join(@temp_dir, "audit.log")
    @guard = Rubik::Security::Guard.new(audit_log_path: @audit_file)
  end

  def teardown
    FileUtils.remove_entry(@temp_dir)
  end

  def audit_reasons
    return [] unless File.exist?(@audit_file)

    File.readlines(@audit_file).filter_map do |line|
      entry = JSON.parse(line)
      entry["action"] == "blocked_command" ? entry.dig("details", "reason") : nil
    end
  end

  def test_non_interactive_session_raises_approval_unavailable
    error = assert_raises(Rubik::Security::BlockedWriteError, "non-interactive unknown must stay blocked") do
      @guard.verify_command_safety!(UNKNOWN_CMD)
    end

    assert_equal :approval_unavailable, error.kind
    assert_equal "approval_unavailable", error.rule_name
    assert_equal UNKNOWN_CMD, error.blocked_command, "the command string must stay on the error for escalation"
  end

  def test_non_interactive_message_names_operator_remedies_only
    error = assert_raises(Rubik::Security::BlockedWriteError) do
      @guard.verify_command_safety!(UNKNOWN_CMD)
    end

    assert_includes error.message, "!allow-cmd"
    assert_includes error.message, "!allow-dir"
    assert_includes error.message, "!workspace add"
    assert_includes error.message, "no interactive approval"
    assert_includes error.message, "Surface the request to the operator"
    assert_includes error.message, "cannot run these commands"
    refute_includes error.message, "you can run",
                    "guidance must never imply the agent itself can run operator commands"
  end

  def test_non_interactive_block_is_audit_logged
    assert_raises(Rubik::Security::BlockedWriteError) do
      @guard.verify_command_safety!(UNKNOWN_CMD)
    end

    assert_includes audit_reasons, "approval_unavailable", "the block must stay on the audit record"
  end

  def test_interactive_denial_keeps_unknown_command_semantics
    fake_shell = Object.new
    fake_shell.define_singleton_method(:interactive_input?) { true }

    error = nil
    Rubik::UI::Approvals.stub(:keypress_yes_no, ->(*) { "n" }) do
      error = assert_raises(Rubik::Security::BlockedWriteError) do
        @guard.verify_command_safety!(UNKNOWN_CMD, shell: fake_shell)
      end
    end

    assert_equal :unknown_command, error.kind, "an operator who SAW the prompt and declined keeps the legacy kind"
    assert_equal "unknown_command", error.rule_name
    assert_includes audit_reasons, "unknown_command"
  end

  def test_interactive_approval_still_admits_the_command
    fake_shell = Object.new
    fake_shell.define_singleton_method(:interactive_input?) { true }

    Rubik::UI::Approvals.stub(:keypress_yes_no, ->(*) { "y" }) do
      assert @guard.verify_command_safety!(UNKNOWN_CMD, shell: fake_shell),
             "the interactive approval valve itself must remain functional"
    end
  end

  def test_guidance_renders_approval_unavailable_variant
    error = assert_raises(Rubik::Security::BlockedWriteError) do
      @guard.verify_command_safety!(UNKNOWN_CMD)
    end

    rendered = Rubik::Tools::RunCommandTool.blocked_guidance(error)
    assert_includes rendered, "Security blocked:"
    assert_includes rendered, "nobody could be asked"
    assert_includes rendered, "ask the operator"
    assert_includes rendered, %(!allow-cmd add "#{UNKNOWN_CMD}")
  end

  # Issue #1059: a catastrophic command classified UNKNOWN in a non-interactive
  # deny session reaches this block before the broker's defense-in-depth regex.
  # Neither its message nor its guidance may name a valve that cannot open the
  # gate; non-catastrophic unknown commands keep the operator remedies above.
  def test_catastrophic_approval_unavailable_names_no_valve
    error = assert_raises(Rubik::Security::BlockedWriteError) do
      @guard.verify_command_safety!(":(){ :|:& };:")
    end

    assert_equal :approval_unavailable, error.kind
    assert_equal true, error.catastrophic
    refute_includes error.message, "!allow-cmd"
    refute_includes error.message, "!allow-dir"
    assert_nil Rubik::Security::BlockedGuidance.hint(error)

    rendered = Rubik::Security::BlockedGuidance.render(error)
    refute_includes rendered, "!allow-cmd add"
    assert_includes rendered, "No operator valve can admit this command"
    assert_includes rendered, "Restructure the command"
  end

  # Issue #1001: the hint is derived from structured fields, not scraped
  # from the rendered message. :approval_unavailable is broker-reachable,
  # so its hint names the envelope valve with the exact capability.
  def test_structured_hint_names_broker_valve_for_broker_eligible_denial
    error = assert_raises(Rubik::Security::BlockedWriteError) do
      @guard.verify_command_safety!(UNKNOWN_CMD)
    end

    assert_equal true, error.broker_eligible
    assert_equal %(!broker allow "#{UNKNOWN_CMD}"), Rubik::Security::BlockedGuidance.hint(error)
    refute_includes Rubik::Security::BlockedGuidance.hint(error), "!allow-cmd"
  end

  def test_exec_result_carries_structured_hint_in_metadata
    tool = Rubik::Tools::RunCommandTool.new(
      guard: @guard, runner: Rubik::Sandbox::Runner.new(root_dir: @temp_dir), root_dir: @temp_dir
    )

    result = tool.execute("command" => UNKNOWN_CMD)
    assert_equal :error, result.status
    assert_equal %(!broker allow "#{UNKNOWN_CMD}"), result.metadata["remediation_hint"]
    assert_equal false, result.metadata["executed"]
  end
end
