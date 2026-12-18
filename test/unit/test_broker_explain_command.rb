# frozen_string_literal: true

require_relative "../test_helper"

# Issue #1004: `!broker explain` is a read-only, operator-only dry run of the
# gate's adjudication. It must show the five ingredients and a one-line
# summary without executing anything, writing config or auditing.
class TestBrokerExplainCommand < Minitest::Test
  def setup
    @tmp = Dir.mktmpdir("rubik_broker_explain")
    @out = StringIO.new
    @cfg = Rubik::Config.new(root_dir: @tmp, home_dir: File.join(@tmp, "home"))
    @shell = Rubik::REPL::Shell.new(config: @cfg, output: @out, root_dir: @tmp)
    @audit_calls = []
    calls = @audit_calls
    @shell.guard.define_singleton_method(:log_audit) do |*args, **kwargs|
      calls << [args, kwargs]
    end
  end

  def teardown
    remove_temp_dir(@tmp) if @tmp && File.directory?(@tmp)
  rescue StandardError
    nil
  end

  def test_explain_emits_five_infos_and_one_line_summary
    @cfg.set("security.approval_mode", "auto")
    @cfg.set("security.auto_approve", ["rubik_unlisted_probe"])
    @cfg.set("security.command_allowlist", ["node .gitnexus/run.cjs"])

    @shell.execute_input('!broker explain "rubik_unlisted_probe --dry-run"')

    assert_includes @out.string, "=== !broker explain: rubik_unlisted_probe --dry-run ==="
    assert_includes @out.string, "  classification phase: unknown"
    assert_includes @out.string, "  matching allowlist entry: (none)"
    assert_includes @out.string, "  matching envelope prefix: rubik_unlisted_probe"
    assert_includes @out.string, "  fallback regex: no match"
    assert_includes @out.string, "  decision by modeled valves: allowed — envelope entry"
    assert_includes @out.string, "  Summary: rubik_unlisted_probe --dry-run → allowed"
    assert_includes @out.string, "safe-probe and workspace-trust discovery exemptions are not modeled and may allow this command"
    assert_includes @out.string, "Nothing was executed; no config or audit changes."
  end

  def test_explain_names_matching_allowlist_entry
    @cfg.set("security.command_allowlist", ["node .gitnexus/run.cjs"])

    @shell.execute_input('!broker explain "node .gitnexus/run.cjs status"')

    assert_includes @out.string, "  matching allowlist entry: node .gitnexus/run.cjs"
    assert_includes @out.string, "  decision by modeled valves: allowed — operator allowlist entry"
  end

  def test_explain_dangerous_command_reports_fallback_regex_and_block
    @shell.execute_input('!broker explain "rm -rf /"')

    assert_includes @out.string, "  classification phase: dangerous"
    assert_includes @out.string, "  fallback regex: match"
    assert_includes @out.string, "  decision by modeled valves: blocked — catastrophic fallback regex"
  end

  def test_explain_dangerous_command_without_envelope_shows_no_valve
    @cfg.set("security.approval_mode", "auto")

    @shell.execute_input('!broker explain "bash bin/watch.sh"')

    assert_includes @out.string, "  classification phase: dangerous"
    assert_includes @out.string, "  matching envelope prefix: (none)"
    assert_includes @out.string, "  fallback regex: no match"
    assert_includes @out.string, "  decision by modeled valves: blocked — dangerous classification"
  end

  # The dry run models only the enumerated valves. A safe probe is allowed by
  # the live gate's exemption but reported as blocked here — label it as a
  # modeled-valve decision and say plainly that unmodeled exemptions may
  # allow the command, so it is never mistaken for the live verdict (#1047).
  def test_explain_safe_probe_is_not_mistaken_for_final_decision
    @shell.execute_input('!broker explain "bash --version"')

    assert_includes @out.string, "  classification phase: dangerous"
    assert_includes @out.string, "  decision by modeled valves: blocked — dangerous classification"
    assert_includes @out.string, "safe-probe and workspace-trust discovery exemptions are not modeled and may allow this command"
    refute_includes @out.string, "final decision:"
  end

  def test_explain_does_not_execute_write_config_or_audit
    target = File.join(@tmp, "should-not-exist.txt")
    before = {
      envelope: @cfg.fetch("security.auto_approve", []),
      allowlist: @cfg.fetch("security.command_allowlist", []),
      mode: @cfg.fetch("security.approval_mode", "deny")
    }

    @shell.execute_input(%( !broker explain "ruby -e 'File.write(\\"#{target}\\", \\"x\\")'"))

    refute File.exist?(target), "explain must never run the command"
    assert_equal before[:envelope], @cfg.fetch("security.auto_approve", [])
    assert_equal before[:allowlist], @cfg.fetch("security.command_allowlist", [])
    assert_equal before[:mode], @cfg.fetch("security.approval_mode", "deny")
    assert_empty @audit_calls, "explain must not write an audit record"
    refute File.exist?(@cfg.project_config_path)
  end

  def test_explain_without_command_prints_usage_and_stays_read_only
    @shell.execute_input("!broker explain")

    assert_includes @out.string, 'Usage: !broker explain "<command>"'
    assert_empty @audit_calls
  end

  def test_agent_call_is_denied_by_audience_gate
    registry = Rubik::Tools::Registry.new
    registry.register(Rubik::Tools::ExecReplCommandTool.new(@shell))
    result = registry.get("exec_repl_command").execute("command" => '!broker explain "echo hi"')

    assert_includes result, "reserved for the human operator"
    assert_empty @audit_calls
  end

  def test_broker_still_defaults_to_human_audience_and_show_is_unchanged
    assert_equal :human, @shell.commands["broker"][:audience]
    assert_includes Rubik::REPL::Commands::Workspace::USAGE_BROKER, "explain"

    @shell.execute_input("!broker show")
    assert_includes @out.string, "=== Approval Broker (operator envelope) ==="
    refute_includes @out.string, "classification phase:"
  end
end
