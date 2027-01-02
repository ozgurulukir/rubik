# frozen_string_literal: true

require_relative "../test_helper"

# Plan: komut-allowlist-güvenlik-kapısı (2026-09-14) — Paket A/C/F kilidi.
# Operator-controlled command allowlist gate in Guard#verify_command_safety!.
class TestCommandAllowlist < Minitest::Test
  def setup
    @tmp = Dir.mktmpdir("rubik_allowlist_test")
    @audit = File.join(@tmp, "audit.log")
    @guard = Rubik::Security::Guard.new(
      command_allowlist: ["node .gitnexus/run.cjs"],
      audit_log_path: @audit
    )
  end

  def teardown
    FileUtils.remove_entry(@tmp) if @tmp && File.directory?(@tmp)
  rescue StandardError
    nil
  end

  def test_allowlisted_prefix_passes
    assert @guard.verify_command_safety!('node .gitnexus/run.cjs impact "x" --repo .')
  end

  def test_non_allowlisted_binary_still_blocked
    assert_raises(Rubik::Security::BlockedWriteError) do
      @guard.verify_command_safety!("node evil.js")
    end
  end

  def test_narrow_prefix_does_not_cover_other_subcommands
    # "node .gitnexus/run.cjs" must not rescue "node" alone
    assert_raises(Rubik::Security::BlockedWriteError) do
      @guard.verify_command_safety!("node .gitnexus/other.js")
    end
  end

  def test_catastrophic_fallback_regex_not_bypassed_by_allowlist
    assert_raises(Rubik::Security::BlockedWriteError) do
      @guard.verify_command_safety!("node .gitnexus/run.cjs impact x ; rm -rf /")
    end
  end

  def test_partial_allowlist_cannot_rescue_dangerous_chain_sibling
    assert_raises(Rubik::Security::BlockedWriteError) do
      @guard.verify_command_safety!("node .gitnexus/run.cjs impact x && node evil.js")
    end
  end

  def test_dangerous_builtin_source_never_rescuable
    @guard.set_allowed_commands(["source"])
    assert_raises(Rubik::Security::BlockedWriteError) do
      @guard.verify_command_safety!("source ~/.bashrc")
    end
  end

  def test_set_allowed_commands_reconfigures_live
    @guard.set_allowed_commands(["git push"])
    assert_raises(Rubik::Security::BlockedWriteError) do
      @guard.verify_command_safety!("node .gitnexus/run.cjs status")
    end
    @guard.set_allowed_commands(["node .gitnexus/run.cjs"])
    assert @guard.verify_command_safety!("node .gitnexus/run.cjs status")
  end

  def test_empty_allowlist_keeps_fail_closed_default
    guard = Rubik::Security::Guard.new(audit_log_path: @audit)
    assert_raises(Rubik::Security::BlockedWriteError) do
      guard.verify_command_safety!("node .gitnexus/run.cjs status")
    end
    assert_equal [], guard.command_allowlist
  end

  def test_audit_log_records_allowed_and_blocked_actions
    @guard.verify_command_safety!("node .gitnexus/run.cjs status")
    begin
      @guard.verify_command_safety!("node evil.js")
    rescue Rubik::Security::BlockedWriteError
      nil
    end
    actions = File.readlines(@audit).filter_map do |l|
      JSON.parse(l)["action"]
    rescue StandardError
      nil
    end
    assert_includes actions, "allowed_command"
    assert_includes actions, "blocked_command"
  end

  # Issue #1003: the allowlist pass records the exact prefix that opened
  # the gate, mirroring the broker's envelope_prefix audit field.
  def test_allowed_command_audit_names_the_matching_prefix
    @guard.verify_command_safety!("node .gitnexus/run.cjs status")

    entry = File.readlines(@audit).filter_map { |l| JSON.parse(l) }
                .find { |e| e["action"] == "allowed_command" && e.dig("details", "reason") == "operator_allowlist" }
    refute_nil entry
    assert_equal "node .gitnexus/run.cjs", entry.dig("details", "allowlist_prefix")
  end

  def test_allowlist_prefix_audit_survives_system_stack_error
    boom = Object.new
    def boom.allowlist_match_entry(_argv)
      raise SystemStackError, "stack level too deep"
    end
    gate = @guard.instance_variable_get(:@command_gate)
    gate.instance_variable_set(:@allowlist, boom)

    assert_nil gate.send(:allowlist_prefix_for, ["node", ".gitnexus/run.cjs"])
  end

  # Paket C: the blocked-command guidance must point at the correct,
  # operator-only command gate — not the directory fence. (The per-situation
  # variants only mention !allow-cmd; !allow-dir belongs to the sandbox-gate
  # message, not command blocks.)
  def test_run_command_tool_blocked_message_points_to_allow_cmd
    out = StringIO.new
    cfg = Rubik::Config.new(root_dir: @tmp, home_dir: File.join(@tmp, "home"))
    shell = Rubik::REPL::Shell.new(config: cfg, output: out, root_dir: @tmp)

    tool = Rubik::Tools::RunCommandTool.new(guard: shell.guard, runner: shell.sandbox_runner, root_dir: @tmp)
    result = tool.execute("command" => "node definitely-not-allowlisted.js").to_s

    assert_includes result, "Security blocked"
    assert_includes result, '!allow-cmd add "node definitely-not-allowlisted.js"'
    refute_includes result, "!allow-dir"
  end

  # Paket F: tool contract advertises the operator gate (not the agent gate).
  def test_run_command_tool_description_documents_operator_allowlist
    registry = Rubik::Tools::Registry.new
    registry.register(Rubik::Tools::RunCommandTool.new(guard: @guard, runner: Rubik::Sandbox::Runner.new(root_dir: @tmp), root_dir: @tmp))
    desc = registry.get("run_command").description

    assert_includes desc, "!allow-cmd"
    assert_includes desc, "human operator"
  end

  def test_repl_allow_cmd_add_and_audit_logging
    out = StringIO.new
    cfg = Rubik::Config.new(root_dir: @tmp, home_dir: File.join(@tmp, "home"))
    guard = Rubik::Security::Guard.new(audit_log_path: @audit)
    parts = Rubik::REPL::Composition.build(config: cfg)
    parts.guard = guard
    shell = Rubik::REPL::Shell.new(config: cfg, output: out, root_dir: @tmp, parts: parts)

    shell.execute_input('!allow-cmd add "bash --version"')
    entries = shell.config.fetch("security.command_allowlist", [])
    assert_includes entries, "bash --version"

    actions = File.readlines(@audit).filter_map do |l|
      JSON.parse(l)["action"]
    rescue StandardError
      nil
    end
    assert_includes actions, "allowlist_add"
  end

  def test_repl_allow_cmd_help_does_not_add_help_command
    out = StringIO.new
    cfg = Rubik::Config.new(root_dir: @tmp, home_dir: File.join(@tmp, "home"))
    shell = Rubik::REPL::Shell.new(config: cfg, output: out, root_dir: @tmp)

    shell.execute_input("!allow-cmd help")
    entries = shell.config.fetch("security.command_allowlist", [])
    refute_includes entries, "help"
    assert_includes out.string, "Usage: !allow-cmd"
  end

  def test_allowlist_matches_windows_exe_extension
    mock_ast = Struct.new(:commands).new([Struct.new(:argv).new(["node.exe", ".gitnexus/run.cjs"])])
    Rubik::Platform.stub :windows?, true do
      assert @guard.command_allowlisted?(mock_ast)
    end
  end

  def test_repl_allow_cmd_shorthand_broad_without_force_is_blocked
    out = StringIO.new
    cfg = Rubik::Config.new(root_dir: @tmp, home_dir: File.join(@tmp, "home"))
    shell = Rubik::REPL::Shell.new(config: cfg, output: out, root_dir: @tmp)

    shell.execute_input('!allow-cmd "node"')
    entries = shell.config.fetch("security.command_allowlist", [])
    refute_includes entries, "node"
    # A broad single-token dangerous entry (e.g. "node") is blocked
    # fail-closed regardless of --force — see test_repl_allow_cmd_shorthand_broad_single_token_blocked_even_with_force.
    assert_includes out.string, "broad, single-token dangerous command"
  end

  # Fix (Cluster A): even --force cannot allowlist a broad, single-token
  # dangerous entry — it grants unbounded command execution (e.g. `node -e
  # 'malicious()'` RCE). Forced broad single-token entries are now blocked
  # fail-closed. Use a narrow prefix (e.g. "node .gitnexus/run.cjs").
  def test_repl_allow_cmd_shorthand_broad_single_token_blocked_even_with_force
    out = StringIO.new
    cfg = Rubik::Config.new(root_dir: @tmp, home_dir: File.join(@tmp, "home"))
    shell = Rubik::REPL::Shell.new(config: cfg, output: out, root_dir: @tmp)

    shell.execute_input('!allow-cmd "node" --force')
    entries = shell.config.fetch("security.command_allowlist", [])
    refute_includes entries, "node"
    assert_includes out.string, "broad, single-token dangerous command"
  end

  def test_guard_safe_probe_requires_clean_ast_without_parse_warnings
    # When Classifier returns dangerous with parse_warnings, safe-probe exemption must not apply
    mock_cmd = Struct.new(:classification, :argv, :inner_commands, :matched_rule,
                          :classification_reason, :overriding_option, :command).new(
                            :dangerous, ["bash", "--version"], [],
                            "bash", "blocked by default rule: bash", nil, ["bash"]
                          )
    mock_ast = Struct.new(:classification, :commands, :parse_warnings).new(
      :dangerous,
      [mock_cmd],
      ["syntax error in probe expression"]
    )

    Rubik::Security::Classifier.stub :classify, mock_ast do
      assert_raises(Rubik::Security::BlockedWriteError) do
        @guard.verify_command_safety!("bash --version")
      end
    end
  end

  def test_process_driver_cmd_constructs_allows_npm_start_and_blocks_start
    driver = Rubik::Sandbox::Driver::ProcessDriver.new
    Rubik::Platform.stub :windows?, true do
      # Harmless commands with "start" as an argument must NOT be blocked
      assert_nil driver.send(:verify_cmd_specific_safe!, "npm start")
      assert_nil driver.send(:verify_cmd_specific_safe!, "yarn start")
      assert_nil driver.send(:verify_cmd_specific_safe!, "git start")

      # Actual invocations of the cmd.exe start builtin must be blocked
      assert_raises(Rubik::Security::BlockedWriteError) do
        driver.send(:verify_cmd_specific_safe!, "start calc.exe")
      end
      assert_raises(Rubik::Security::BlockedWriteError) do
        driver.send(:verify_cmd_specific_safe!, "dir & start evil.exe")
      end
    end
  end

  def test_repl_allow_cmd_catastrophic_pattern_blocked_always
    out = StringIO.new
    cfg = Rubik::Config.new(root_dir: @tmp, home_dir: File.join(@tmp, "home"))
    shell = Rubik::REPL::Shell.new(config: cfg, output: out, root_dir: @tmp)

    shell.execute_input('!allow-cmd "rm -rf /" --force')
    entries = shell.config.fetch("security.command_allowlist", [])
    refute_includes entries, "rm -rf /"
    assert_includes out.string, "matches a catastrophic destructive pattern"
  end

  # Regression for HIGH finding: the global classifier/allowlist check inside
  # ProcessDriver#verify_cmd_safe! must run BEFORE the cmd-specific approval, so
  # a cmd-specific construct can never re-authorize a command the classifier
  # rejected. If the two calls were ever swapped back (cmd-specific first),
  # approving verify_cmd_specific_safe! would let the command reach the spawn
  # path. The stub here makes verify_cmd_specific_safe! unconditionally approve,
  # so the only thing that can still reject is the classifier gate running first.
  def test_cmd_specific_cannot_authorize_classifier_rejected_command
    driver = Rubik::Sandbox::Driver::ProcessDriver.new
    mock_cmd = Struct.new(:classification, :argv, :inner_commands, :matched_rule,
                          :classification_reason, :overriding_option, :command).new(
                            :dangerous, ["node", "evil.js"], [],
                            "node", "blocked by default rule: node", nil, ["node"]
                          )
    mock_ast = Struct.new(:classification, :commands, :parse_warnings).new(
      :dangerous,
      [mock_cmd],
      []
    )
    # The classifier refuses `node evil.js` (not allowlisted, dangerous).
    Rubik::Security::Classifier.stub :classify, mock_ast do
      # The cmd-specific approval is forced to always pass. If it ran before the
      # classifier, this would return [cmd] and reach the spawn path; the guard
      # gate must raise first.
      driver.stub :verify_cmd_specific_safe!, nil do
        assert_raises(Rubik::Security::BlockedWriteError) do
          driver.send(:verify_cmd_safe, "node evil.js")
        end
      end
    end
  end

  def test_wrapper_inner_commands_must_be_allowlisted
    @guard.set_allowed_commands(["bash -c"])
    # bash -c is allowlisted, but inner rm -rf / is dangerous and not allowlisted
    mock_inner = Struct.new(:classification, :argv, :inner_commands).new(:dangerous, ["rm", "-rf", "/"], [])
    mock_wrapper = Struct.new(:classification, :argv, :inner_commands).new(:dangerous, ["bash", "-c", "rm -rf /"], [mock_inner])
    mock_ast = Struct.new(:classification, :commands, :parse_warnings).new(:dangerous, [mock_wrapper], [])

    refute @guard.command_allowlisted?(mock_ast),
           "Inner commands wrapped by an allowlisted prefix must also be allowlisted"
  end

  def test_allowlist_does_not_strip_extensions_arbitrarily
    @guard.set_allowed_commands(["git"])
    # "git.evil" should not match "git" just because basename without extension is "git"
    mock_cmd = Struct.new(:classification, :argv, :inner_commands).new(:dangerous, ["git.evil", "status"], [])
    mock_ast = Struct.new(:classification, :commands, :parse_warnings).new(:dangerous, [mock_cmd], [])

    refute @guard.command_allowlisted?(mock_ast),
           "Arbitrary extensions should not match bare command"
  end

  # Issue #1386: the entry suggested by the gate must actually open the gate.
  def test_delegating_wrapper_entry_alone_admits_bundle_exec_nanoc_compile
    @guard.set_allowed_commands(["bundle exec nanoc compile"])
    assert @guard.verify_command_safety!("bundle exec nanoc compile")
  end

  def test_delegating_wrapper_entry_preserves_prefix_semantics_and_blocks_other_inners
    @guard.set_allowed_commands(["bundle exec nanoc compile"])

    ["bundle exec nanoc evil", "bundle exec nanoc compile && echo done", "nanoc compile", "bundle exec nanoc"].each do |cmd|
      assert_raises(Rubik::Security::BlockedWriteError, "must block #{cmd.inspect}") do
        @guard.verify_command_safety!(cmd)
      end
    end

    # The allowlist itself never covers a different delegated inner either
    # (independent of the classifier's allow classification for rm -rf /tmp/x).
    refute @guard.command_allowlisted?(Rubik::Security::Classifier.classify("bundle exec rm -rf /tmp/x && echo done"))

    # Trailing arguments beyond an approved prefix remain allowed (unchanged
    # token-prefix contract), but a different token at an approved position
    # never matches.
    @guard.set_allowed_commands(["bundle exec nanoc"])
    assert @guard.verify_command_safety!("bundle exec nanoc compile")
    assert_raises(Rubik::Security::BlockedWriteError) do
      @guard.verify_command_safety!("bundle exec nanoc2 compile")
    end
  end

  def test_compound_entry_admits_compound_delegating_command
    @guard.set_allowed_commands(["cd website && bundle exec nanoc compile"])
    assert @guard.verify_command_safety!("cd website && bundle exec nanoc compile")

    entry = File.readlines(@audit).filter_map { |l| JSON.parse(l) }
                .find { |e| e["action"] == "allowed_command" && e.dig("details", "reason") == "operator_allowlist" }
    assert_equal "cd website && bundle exec nanoc compile", entry.dig("details", "allowlist_prefix")
  end

  def test_compound_entry_does_not_widen_beyond_its_own_segments
    @guard.set_allowed_commands(["cd website && bundle exec nanoc compile"])

    [
      "cd /etc && bundle exec nanoc compile",
      "cd website && bundle exec nanoc evil",
      "cd website && bundle exec nanoc compile && echo done",
      "bundle exec nanoc compile",
      "cd website ; bundle exec nanoc compile"
    ].each do |cmd|
      assert_raises(Rubik::Security::BlockedWriteError, "must block #{cmd.inspect}") do
        @guard.verify_command_safety!(cmd)
      end
    end
  end

  def test_wrapper_flag_variant_admits_only_its_own_inner
    @guard.set_allowed_commands(["bundle exec --gemfile=website/Gemfile nanoc compile"])
    assert @guard.verify_command_safety!("bundle exec --gemfile=website/Gemfile nanoc compile")
    assert_raises(Rubik::Security::BlockedWriteError) do
      @guard.verify_command_safety!("bundle exec --gemfile=website/Gemfile nanoc evil")
    end
  end

  def test_tail_inner_rule_does_not_rescue_expression_or_env_payloads
    @guard.set_allowed_commands(["bash -c", "git push"])

    assert_raises(Rubik::Security::BlockedWriteError) do
      @guard.verify_command_safety!('bash -c "nanoc compile"')
    end
    assert_raises(Rubik::Security::BlockedWriteError) do
      @guard.verify_command_safety!('GIT_SSH_COMMAND="node -e evil" git push')
    end
  end

  # Single-token expression/env payloads are never argv tails of their outer
  # command; tail coverage must not rescue them under bare delegating entries.
  def test_expression_and_env_assignment_payloads_require_their_own_entry
    [["bash -c", "bash -c shutdown"], ["bash -c", "bash -c reboot"],
     ["eval", "eval halt"], ["env", "env GIT_SSH_COMMAND=shutdown shutdown"]].each do |entries, cmd|
      @guard.set_allowed_commands(entries)
      assert_raises(Rubik::Security::BlockedWriteError, "must block #{cmd.inspect} under #{entries.inspect}") do
        @guard.verify_command_safety!(cmd)
      end
      refute @guard.command_allowlisted?(Rubik::Security::Classifier.classify(cmd)),
             "allowlist alone must block #{cmd.inspect} under #{entries.inspect}"
    end
  end

  # A bare delegating entry stops before the delegated inner's first token,
  # so it can never cover the inner command's argv.
  def test_bare_delegating_entries_do_not_cover_delegated_payloads
    [["sudo", "sudo rm -rf /tmp/x"], ["timeout", "timeout 5 shutdown"],
     ["bundle exec", "bundle exec nanoc compile"]].each do |entries, cmd|
      @guard.set_allowed_commands(entries)
      assert_raises(Rubik::Security::BlockedWriteError, "must block #{cmd.inspect} under #{entries.inspect}") do
        @guard.verify_command_safety!(cmd)
      end
      refute @guard.command_allowlisted?(Rubik::Security::Classifier.classify(cmd)),
             "allowlist alone must block #{cmd.inspect} under #{entries.inspect}"
    end

    @guard.set_allowed_commands(["timeout"])
    refute @guard.command_allowlisted?(Rubik::Security::Classifier.classify("timeout 5 rm -rf /tmp/x"))
  end

  # Coverage requires the matched entry to reach the inner's first token, and
  # the same covering entry propagates through nested argv delegations.
  def test_entry_reaching_inner_first_token_covers_nested_delegations
    @guard.set_allowed_commands(["bundle exec nanoc compile"])
    assert @guard.verify_command_safety!("bundle exec nanoc compile")
    assert @guard.verify_command_safety!("bundle exec bundle exec nanoc compile")
    assert_raises(Rubik::Security::BlockedWriteError) do
      @guard.verify_command_safety!("bundle exec bundle exec nanoc evil")
    end

    @guard.set_allowed_commands(["bundle exec nanoc"])
    assert @guard.verify_command_safety!("bundle exec nanoc compile --flag")
  end

  # Wrapper-agnostic tail seeding: an entry must prefix-match the OUTER argv
  # from offset 0; coverage reaches an inner only through a propagated
  # (entry, entry_pos) state, never by scanning for the entry at an inner tail.
  def test_wrapper_prefix_cannot_be_bypassed_by_inner_tail_match
    [
      [["shutdown"], "sudo shutdown"],
      [["shutdown"], "timeout 5 shutdown"],
      [["rm"], "sudo rm -rf /tmp/x"],
      [["bundle exec nanoc compile"], "sudo bundle exec nanoc compile"],
      [["bundle exec nanoc compile"], "timeout 5 bundle exec nanoc compile"],
      [["nanoc compile"], "bundle exec nanoc compile"]
    ].each do |entries, cmd|
      @guard.set_allowed_commands(entries)
      refute @guard.command_allowlisted?(Rubik::Security::Classifier.classify(cmd)),
             "allowlist alone must block #{cmd.inspect} under #{entries.inspect}"
      assert_raises(Rubik::Security::BlockedWriteError, "must block #{cmd.inspect} under #{entries.inspect}") do
        @guard.verify_command_safety!(cmd)
      end
    end
  end

  # Pinned after_separator delegation coverage: an entry reaching into the
  # inner argv covers it (including trailing args); an entry stopping at the
  # separator leaves no suffix for the inner and fails closed.
  def test_after_separator_delegation_coverage_pin
    @guard.set_allowed_commands(["snip run -- echo"])
    assert @guard.command_allowlisted?(Rubik::Security::Classifier.classify("snip run -- echo hi"))
    @guard.set_allowed_commands(["snip run -- echo hi"])
    assert @guard.command_allowlisted?(Rubik::Security::Classifier.classify("snip run -- echo hi"))

    @guard.set_allowed_commands(["snip run --"])
    # Fail-closed: entry ends at "--", so no remaining entry suffix covers
    # the delegated inner argv ["echo", "hi"].
    refute @guard.command_allowlisted?(Rubik::Security::Classifier.classify("snip run -- echo hi"))
  end

  # Pinned terminated_argv delegation coverage: find's option matcher strips
  # `{}` from delegation_tokens, so the inner argv ["rm"] is not a contiguous
  # suffix of the outer argv and cannot inherit coverage — fail-closed even
  # when the entry names the whole find expression.
  def test_terminated_argv_delegation_coverage_pin
    ["find . -exec rm {} +", "find . -exec rm {} ;"].each do |cmd|
      @guard.set_allowed_commands(["find . -exec rm"])
      refute @guard.command_allowlisted?(Rubik::Security::Classifier.classify(cmd))
      @guard.set_allowed_commands([cmd])
      refute @guard.command_allowlisted?(Rubik::Security::Classifier.classify(cmd))
    end
  end

  # Pinned env delegation coverage: with `env -i FOO=bar shutdown` and
  # `env FOO=bar shutdown`, the delegated inner argv ["shutdown"] starts after
  # tokens the entry `env shutdown` never matched, so coverage is not
  # propagated and the inner has no entry of its own — fail-closed.
  def test_env_delegation_coverage_pin
    @guard.set_allowed_commands(["env shutdown"])
    assert @guard.command_allowlisted?(Rubik::Security::Classifier.classify("env shutdown"))
    ["env -i FOO=bar shutdown", "env FOO=bar shutdown"].each do |cmd|
      refute @guard.command_allowlisted?(Rubik::Security::Classifier.classify(cmd))
    end

    # A separate entry for the inner argv covers it on its own terms.
    @guard.set_allowed_commands(["env", "shutdown"])
    assert @guard.command_allowlisted?(Rubik::Security::Classifier.classify("env FOO=bar shutdown"))
  end

  # Compound entries are fail-closed: only distinguishable toplevel &&, ||, ;
  # separators with identical redirects and assignments are representable.
  def test_compound_entry_is_fail_closed_on_ambiguous_separators_and_extra_redirects
    @guard.set_allowed_commands(["a && b"])
    refute @guard.command_allowlisted?(Rubik::Security::Classifier.classify("a | b"))
    refute @guard.command_allowlisted?(Rubik::Security::Classifier.classify("a\nb"))
    refute @guard.command_allowlisted?(Rubik::Security::Classifier.classify("a & b"))
    refute @guard.command_allowlisted?(Rubik::Security::Classifier.classify("a && (b || c)"))
    assert_raises(Rubik::Security::BlockedWriteError) { @guard.verify_command_safety!("a | b") }
    assert_raises(Rubik::Security::BlockedWriteError) { @guard.verify_command_safety!("a\nb") }

    @guard.set_allowed_commands(["a & b"])
    refute @guard.command_allowlisted?(Rubik::Security::Classifier.classify("a | b"))
    refute @guard.command_allowlisted?(Rubik::Security::Classifier.classify("a & b"))

    @guard.set_allowed_commands(["echo a && echo b"])
    refute @guard.command_allowlisted?(Rubik::Security::Classifier.classify("echo a && echo b >f"))
    refute @guard.command_allowlisted?(Rubik::Security::Classifier.classify("FOO=1 echo a && echo b"))
    assert @guard.command_allowlisted?(Rubik::Security::Classifier.classify("echo a && echo b"))

    @guard.set_allowed_commands(["echo a >f && echo b"])
    assert @guard.command_allowlisted?(Rubik::Security::Classifier.classify("echo a >f && echo b"))
  end

  def test_compound_entry_keeps_quoted_operator_inside_a_token
    @guard.set_allowed_commands(['echo "a|b" && cmd'])
    assert @guard.command_allowlisted?(Rubik::Security::Classifier.classify('echo "a|b" && cmd'))
  end

  # Dangerous shell builtins must never be rescuable by an allowlist entry at
  # any level: seed, propagated delegating inner, or compound segment.
  def test_dangerous_builtin_never_rescuable_through_delegation
    [
      [["source x"], "source x"],
      [["bundle exec source"], "bundle exec source /tmp/evil.sh"],
      [["sudo ."], "sudo . /tmp/evil.sh"],
      [["cd x && bundle exec source y"], "cd x && bundle exec source y"]
    ].each do |entries, cmd|
      @guard.set_allowed_commands(entries)
      refute @guard.command_allowlisted?(Rubik::Security::Classifier.classify(cmd)),
             "allowlist alone must block #{cmd.inspect} under #{entries.inspect}"
    end
  end

  # Replay guard at entry_pos > 0 aligns argv[0...tail_start] with
  # covering_entry[entry_pos...entry_pos + tail_start], so re-anchoring the
  # inner at 0 is attempted when the wrapper consumed the matched prefix.
  # The re-anchored inner still must consume the full entry from offset 0, so
  # this never widens coverage; nested same-wrapper replays stay allowed.
  def test_entry_pos_aligned_replay_pin
    @guard.set_allowed_commands(["sudo env nanoc compile"])
    assert @guard.command_allowlisted?(Rubik::Security::Classifier.classify("sudo env nanoc compile"))
    # At entry_pos=1 the `env` wrapper aligns with the entry slice, but the
    # inner ["nanoc", "evil"] does not match the entry from offset 0.
    refute @guard.command_allowlisted?(Rubik::Security::Classifier.classify("sudo env nanoc evil"))

    @guard.set_allowed_commands(["bundle exec nanoc compile"])
    assert @guard.verify_command_safety!("bundle exec bundle exec nanoc compile")
    assert @guard.verify_command_safety!("bundle exec bundle exec bundle exec nanoc compile")
  end

  # Classifier-crash raw fallback: no AST delegation structure exists, so a
  # dangerous builtin token after position 0 may be a delegated inner command
  # and must fail closed instead of being swallowed as a plain argument.
  def test_raw_allowlist_refuses_dangerous_builtins_after_first_token
    [
      [["bundle exec source"], "bundle exec source /tmp/evil.sh"],
      [["sudo ."], "sudo . /tmp/evil.sh"]
    ].each do |entries, cmd|
      allowlist = Rubik::Security::Allowlist.new(entries)
      refute allowlist.command_allowlisted_raw?(cmd),
             "raw gate must refuse #{cmd.inspect} under #{entries.inspect}"
    end
  end

  def test_raw_allowlist_still_admits_innocuous_delegations
    allowlist = Rubik::Security::Allowlist.new(["bundle exec nanoc compile"])
    assert allowlist.command_allowlisted_raw?("bundle exec nanoc compile")
  end

  # Accepted over-block: raw mode cannot distinguish a delegation position
  # from a benign argument that happens to equal a dangerous builtin name, so
  # blanket tail refusal also blocks `echo source`. This path only runs when
  # classification crashes; normal operation uses the AST path.
  def test_raw_allowlist_refuses_benign_builtin_name_coincidence
    allowlist = Rubik::Security::Allowlist.new(["echo source"])
    refute allowlist.command_allowlisted_raw?("echo source")
  end
end
