# frozen_string_literal: true

require_relative "../test_helper"
require_relative "../../lib/rubik/security/classifier/database"
require_relative "../../lib/rubik/security/classifier/matcher"
require_relative "../../lib/rubik/security/classifier/parsers/bash"

class TestCommandClassifierMatcher < Minitest::Test
  Matcher = Rubik::Security::Classifier::Matcher
  Parser = Rubik::Security::Classifier::Parsers::Bash

  def setup
    @db = Rubik::Security::Classifier::CommandDatabase.new
  end

  def match(expr)
    invs, warns = Parser.parse(expr)
    Matcher.match_command(invs[0], @db, warns)
  end

  def test_exposes_present_flags_and_positionals
    res = match("grep -i needle file.txt")

    assert_equal ["-i"], res.options
    assert_equal ["needle", "file.txt"], res.positionals
  end

  def test_matches_git_status_as_readonly
    res = match("git status")
    assert_equal :readonly, res.classification
    assert_equal :low, res.risk
    assert_equal "git.status", res.matched_rule
  end

  def test_strips_global_options_before_subcommand
    res = match("git -C /path status")
    assert_equal :readonly, res.classification
    assert_equal "git.status", res.matched_rule
    assert_equal ["/path"], res.directories
  end

  def test_matches_kubectl_get_pods
    res = match("kubectl get pods -n kube-system")
    assert_equal :readonly, res.classification
    assert_equal :low, res.risk
    assert_equal "kubectl.get", res.matched_rule
  end

  def test_matches_sudo_delegation
    res = match("sudo ls -la /root")
    # sudo has min_classification: DANGEROUS
    assert_equal :dangerous, res.classification
    assert_equal "sudo", res.matched_rule
    assert_equal 1, res.inner_commands.size
    assert_equal ["ls"], res.inner_commands[0].command
  end

  def test_matches_timeout_delegation
    res = match("timeout 5s ls -la /tmp")
    assert_equal :readonly, res.classification
    assert_equal "timeout", res.matched_rule
    assert_equal 1, res.inner_commands.size
    assert_equal ["ls"], res.inner_commands[0].command
  end

  def test_matches_sh_c_delegation
    res = match("sh -c 'git commit -m \"msg\"'")
    assert_equal :local_effects, res.classification
    assert_equal 1, res.inner_commands.size
    assert_equal ["git", "commit"], res.inner_commands[0].command
  end

  def test_matches_find_exec_delegation
    res = match("find . -name '*.rb' -exec ls -l {} \\;")
    assert_equal :readonly, res.classification
    assert_equal 1, res.inner_commands.size
    assert_equal ["ls"], res.inner_commands[0].command
  end

  def test_classification_reason_distinguishes_base_vs_blocked
    res_readonly = match("cat file.txt")
    assert_equal :readonly, res_readonly.classification
    assert_match(/^base rule: cat/, res_readonly.classification_reason)

    res_dangerous = match("bash script.sh")
    assert_equal :dangerous, res_dangerous.classification
    assert_match(/^blocked by default rule: bash/, res_dangerous.classification_reason)
  end

  # Delegated inner results must carry their own evidence: the option that
  # overrode the classification (blocked-command guidance renders it) and,
  # when a delegation floor (sudo) forces the severity, the floor itself.
  def test_inner_command_carries_option_override_reason
    res = match('bash -c "git merge --abort"')
    inner = res.inner_commands[0]
    assert_equal :dangerous, inner.classification
    assert_equal "git.merge", inner.matched_rule
    assert_equal "--abort", inner.overriding_option
    assert_equal "overridden by option --abort to dangerous", inner.classification_reason
  end

  def test_inner_command_carries_delegation_floor_reason
    res = match("sudo ls")
    inner = res.inner_commands[0]
    assert_equal :dangerous, inner.classification
    # The floor APPENDS to the inner's own evidence, it must not erase it.
    assert_includes inner.classification_reason, "elevated by delegation floor to dangerous"
    assert_includes inner.classification_reason, "ls"
  end

  def test_unknown_subcommand_with_nil_base_classification_defaults_to_unknown
    ["docker bogus-subcmd", "npm bogus-subcmd"].each do |cmd|
      res = match(cmd)
      assert_equal :unknown, res.classification, "expected :unknown for #{cmd}"
      assert_equal :high, res.risk, "expected :high risk for #{cmd}"
    end
  end

  def test_docker_nested_subcommands_and_npm_exec
    assert_equal :dangerous, match("docker container run alpine").classification
    assert_equal :dangerous, match("docker container exec c sh").classification
    assert_equal :dangerous, match("docker container rm c").classification
    assert_equal :readonly, match("docker container ls").classification
    assert_equal :dangerous, match("docker image rm alpine").classification
    assert_equal :readonly, match("docker image ls").classification
    assert_equal :dangerous, match("docker context rm myctx").classification
    assert_equal :readonly, match("docker context ls").classification
    assert_equal :dangerous, match("npm exec evil-pkg").classification
  end

  def test_write_and_exec_options_on_readonly_and_external_commands
    ["-fprint", "-fprintf", "-fls", "-fprint0"].each do |opt|
      res = match("find . #{opt} /tmp/out")
      assert_equal :dangerous, res.classification, "expected :dangerous for find #{opt}"
    end

    assert_equal :dangerous, match("rg --pre sh needle").classification
    assert_equal :local_effects, match("git log --output=/tmp/out").classification
    assert_equal :local_effects, match("git show --output=/tmp/out HEAD").classification
    assert_equal :local_effects, match("git diff --output=/tmp/out").classification
    assert_equal :local_effects, match("git blame --output=/tmp/out file.rb").classification
    assert_equal :dangerous, match("git grep --open-files-in-pager=sh needle").classification
    assert_equal :dangerous, match("git grep -O sh needle").classification
    assert_equal :dangerous, match("scp -o ProxyCommand=sh a b").classification
    assert_equal :dangerous, match("scp -F /tmp/ssh_config a b").classification
    assert_equal :dangerous, match("rsync -e sh a b").classification
    assert_equal :dangerous, match("rsync --rsh=sh a b").classification
    assert_equal :dangerous, match("rsync --rsync-path=sh a b").classification
    assert_equal :local_effects, match("curl -J https://example.com").classification
  end

  def test_deep_delegation_nesting_stops_at_max_depth
    invs, warns = Parser.parse("ls")
    res = Matcher.match_command(invs[0], @db, warns, depth: Matcher::MAX_MATCH_DEPTH + 1)
    assert_equal :unknown, res.classification
    assert_equal :high, res.risk
    assert_includes res.classification_reason, "maximum depth"
  end

  def test_aggregate_match_all_nil_classification_fails_closed_to_unknown
    sub_def = Rubik::Security::Classifier::CommandDef.new(
      command: "custom",
      classification: nil,
      risk: nil
    )

    agg_c, agg_r = Matcher.aggregate_match_all([sub_def], [], :low)
    assert_equal :unknown, agg_c
    assert_equal :high, agg_r
  end

  # ── issue #1273: partial short-option clusters must not fall through ───

  def test_strict_command_rejects_unknown_short_option_cluster
    res = match("strace -vz")

    assert_equal :unknown, res.classification
    assert_equal :high, res.risk
    assert_equal ["-vz"], res.remaining_options

    split = match("strace -v -z")

    assert_equal split.classification, res.classification
    assert_equal split.risk, res.risk

    unknown_first = match("strace -zv")

    assert_equal :unknown, unknown_first.classification
    assert_equal :high, unknown_first.risk
    assert_equal ["-zv"], unknown_first.remaining_options
  end

  def test_fully_known_short_option_cluster_keeps_classification
    res = match("tar -czvf out.tar src")

    assert_equal :local_effects, res.classification
    assert_equal :low, res.risk
    assert_nil res.remaining_options
  end

  def test_non_strict_command_surfaces_whole_unknown_short_cluster
    od = match("od -vz")

    assert_equal :readonly, od.classification
    assert_equal ["-vz"], od.remaining_options

    curl = match("curl -sSL")

    assert_equal :external_effects, curl.classification
    assert_equal ["-sSL"], curl.remaining_options
  end

  def test_unknown_short_cluster_does_not_leak_directory_captures
    res = match("tar -QC .git/hooks")

    assert_equal ["-QC"], res.remaining_options
    assert_nil res.directories

    analysis = Matcher::Options.classify_options(["-QC", ".git/hooks"], @db["tar"])

    assert_equal ["-QC"], analysis.unknown
    assert_empty analysis.directories
  end

  def test_unknown_short_cluster_preserves_escalating_overrides_without_downgrading
    {
      "chmod -Rz 755 foo" => [:dangerous, :high, ["-Rz"]],
      "sed -iz s/a/b/ foo" => [:dangerous, :high, ["-iz"]],
      "git push -fz origin main" => [:dangerous, :high, ["-fz"]],
      "git branch -Dz foo" => [:dangerous, :high, ["-Dz"]],
      "rubocop -az" => [:local_effects, :low, ["-az"]],
      "rsync -nz a b" => [:external_effects, :medium, ["-nz"]],
      "make -nz" => [:local_effects, :medium, ["-nz"]]
    }.each do |cmd, (expected_class, expected_risk, expected_rem)|
      res = match(cmd)

      assert_equal expected_class, res.classification, "wrong classification for #{cmd}"
      assert_equal expected_risk, res.risk, "wrong risk for #{cmd}"
      assert_equal expected_rem, res.remaining_options, "wrong remaining_options for #{cmd}"
    end
  end

  # ── issue #1280: unknown short clusters with trailing/middle known flags ───

  def test_unknown_short_cluster_preserves_escalating_trailing_and_middle_overrides
    {
      "sed -zi s/a/b/ foo" => [:dangerous, :high, ["-zi"]],
      "chmod -zR 755 foo" => [:dangerous, :high, ["-zR"]],
      "git push -zf origin main" => [:dangerous, :high, ["-zf"]],
      "git branch -zD foo" => [:dangerous, :high, ["-zD"]],
      "git push -uzf origin main" => [:dangerous, :high, ["-uzf"]],
      "git branch -vzD foo" => [:dangerous, :high, ["-vzD"]]
    }.each do |cmd, (expected_class, expected_risk, expected_rem)|
      res = match(cmd)

      assert_equal expected_class, res.classification, "wrong classification for #{cmd}"
      assert_equal expected_risk, res.risk, "wrong risk for #{cmd}"
      assert_equal expected_rem, res.remaining_options, "wrong remaining_options for #{cmd}"
    end
  end

  def test_unknown_short_cluster_floor_overrides_never_downgrade_or_capture_directories
    {
      "rsync -nz a b" => [:external_effects, :medium, ["-nz"]],
      "rsync -nza b" => [:external_effects, :medium, ["-nza"]],
      "make -nz" => [:local_effects, :medium, ["-nz"]],
      "make -nzB" => [:local_effects, :medium, ["-nzB"]],
      "rubocop -az" => [:local_effects, :low, ["-az"]],
      "rubocop -azd" => [:local_effects, :low, ["-azd"]],
      "strace -vz" => [:unknown, :high, ["-vz"]],
      "strace -vzf" => [:unknown, :high, ["-vzf"]]
    }.each do |cmd, (expected_class, expected_risk, expected_rem)|
      res = match(cmd)

      assert_equal expected_class, res.classification, "wrong classification for #{cmd}"
      assert_equal expected_risk, res.risk, "wrong risk for #{cmd}"
      assert_equal expected_rem, res.remaining_options, "wrong remaining_options for #{cmd}"
    end

    tar = match("tar -QC .git/hooks")

    assert_equal ["-QC"], tar.remaining_options
    assert_nil tar.directories
    assert_equal [".git/hooks"], tar.positionals
  end

  # Attached characters after a takes_value short flag are its value, not flags.
  def test_unknown_short_cluster_does_not_read_attached_value_as_flags
    {
      "sed -zefile" => [:local_effects, :medium, ["-zefile"]],
      "sed -z -efile" => [:local_effects, :medium, ["-z"]],
      "sed -efile" => [:local_effects, :medium, nil],
      "rake -zffile" => [:local_effects, :low, ["-zffile"]],
      "rake -f file" => [:local_effects, :low, nil],
      "sed -zedir" => [:local_effects, :medium, ["-zedir"]],
      "tree -zLfoo" => [:readonly, :low, ["-zLfoo"]],
      "tree -Lfoo" => [:readonly, :low, nil]
    }.each do |cmd, (expected_class, expected_risk, expected_rem)|
      res = match(cmd)

      assert_equal expected_class, res.classification, "wrong classification for #{cmd}"
      assert_equal expected_risk, res.risk, "wrong risk for #{cmd}"
      if expected_rem
        assert_equal expected_rem, res.remaining_options, "wrong remaining_options for #{cmd}"
      else
        assert_nil res.remaining_options, "wrong remaining_options for #{cmd}"
      end
      assert_nil res.overriding_option, "unexpected overriding_option for #{cmd}"
    end
  end

  def test_unknown_short_cluster_floor_escalation_reports_overriding_option
    res = match("sed -zi s/a/b/ foo")

    assert_equal :dangerous, res.classification
    assert_equal :high, res.risk
    assert_equal "-i", res.overriding_option
    assert_equal "overridden by option -i to dangerous", res.classification_reason

    rsync = match("rsync -nze sh")

    assert_equal :dangerous, rsync.classification
    assert_equal "-e", rsync.overriding_option
  end

  def test_unknown_short_cluster_keeps_takes_value_risk_only_before_attached_value
    opt_defs = {
      "-r" => Rubik::Security::Classifier::OptionDef.new(takes_value: true, risk: :high),
      "-f" => Rubik::Security::Classifier::OptionDef.new(overrides: :dangerous, risk: :high)
    }
    cmd_def = Rubik::Security::Classifier::CommandDef.new(
      command: "custom", classification: :readonly, risk: :low, options: opt_defs
    )
    analysis = Matcher::Options.classify_options(["-zrfile"], cmd_def)

    assert_equal ["-zrfile"], analysis.unknown
    assert_empty analysis.floor_overrides
    assert_equal [["-r", :high]], analysis.floor_risk_overrides
  end

  # ── issue #1282: delegates_to flags inside bundled short-option clusters ───

  def test_known_short_cluster_with_trailing_delegates_to_delegates_inner_command
    {
      "fd -Hx rm -rf / ;" => [:local_effects, :medium, ["rm"], "-x"],
      "fd -HX rm -rf / ;" => [:local_effects, :medium, ["rm"], "-X"],
      "fd -Hx chmod -R 755 foo ;" => [:dangerous, :high, ["chmod"], "-x"],
      "fd -HIx rm -rf foo ;" => [:local_effects, :medium, ["rm"], "-x"],
      "fd -Hx echo ok ;" => [:readonly, :low, ["echo"], "-x"],
      "fd -HX echo ok ;" => [:readonly, :low, ["echo"], "-X"]
    }.each do |cmd, (expected_class, expected_risk, expected_inner, expected_src)|
      res = match(cmd)

      assert_equal expected_class, res.classification, "wrong classification for #{cmd}"
      assert_equal expected_risk, res.risk, "wrong risk for #{cmd}"
      assert_nil res.remaining_options, "unexpected remaining_options for #{cmd}"
      assert_equal 1, res.inner_commands.size, "expected delegated inner for #{cmd}"
      assert_equal expected_inner, res.inner_commands[0].command, "wrong inner command for #{cmd}"
      assert_equal expected_src, res.inner_commands[0].delegation_source, "wrong delegation_source for #{cmd}"
    end

    engine = Rubik::Security::Classifier::Engine.new
    ["fd -Hx rm -rf / ;", "fd -HX rm -rf / ;"].each do |cmd|
      res = engine.classify(cmd)

      assert_equal :dangerous, res.classification, "wrong engine classification for #{cmd}"
      assert_equal :high, res.risk, "wrong engine risk for #{cmd}"
      assert_equal [["rm"]], res.commands[0].inner_commands.map(&:command)
    end
  end

  def test_short_cluster_with_attached_command_after_delegates_to_delegates_attached_token
    {
      "fd -xsh Gemfile" => [:dangerous, :high, ["sh"], "-x"],
      "fd -xrm foo" => [:local_effects, :medium, ["rm"], "-x"],
      "fd -Hxsh Gemfile" => [:dangerous, :high, ["sh"], "-x"],
      "fd -HXrm foo" => [:local_effects, :medium, ["rm"], "-X"],
      "fd -xH Gemfile" => [:unknown, :high, ["H"], "-x"],
      "fd -xls Gemfile" => [:readonly, :low, ["ls"], "-x"]
    }.each do |cmd, (expected_class, expected_risk, expected_inner, expected_src)|
      res = match(cmd)

      assert_equal expected_class, res.classification, "wrong classification for #{cmd}"
      assert_equal expected_risk, res.risk, "wrong risk for #{cmd}"
      assert_nil res.remaining_options, "unexpected remaining_options for #{cmd}"
      assert_equal 1, res.inner_commands.size, "expected delegated inner for #{cmd}"
      assert_equal expected_inner, res.inner_commands[0].command, "wrong inner command for #{cmd}"
      assert_equal expected_src, res.inner_commands[0].delegation_source, "wrong delegation_source for #{cmd}"
    end

    chained = Rubik::Security::Classifier::Engine.new.classify("fd -Hxecho -x rm -rf / ;")

    assert_equal :dangerous, chained.classification
    assert_equal :high, chained.risk
    assert_equal [["echo"], ["rm"]], chained.commands[0].inner_commands.map(&:command)
  end

  def test_unknown_short_cluster_with_delegates_to_fails_closed
    {
      "fd -zx rm -rf / ;" => [:unknown, :high, "-x", ["-zx", "-rf"]],
      "fd -zX rm -rf / ;" => [:unknown, :high, "-X", ["-zX", "-rf"]],
      "fd -zx echo ok ;" => [:unknown, :high, "-x", ["-zx"]],
      "fd -zX echo ok ;" => [:unknown, :high, "-X", ["-zX"]],
      "fd -zHx echo ok ;" => [:unknown, :high, "-x", ["-zHx"]],
      "fd -zxh Gemfile" => [:unknown, :high, "-x", ["-zxh"]]
    }.each do |cmd, (expected_class, expected_risk, expected_opt, expected_rem)|
      res = match(cmd)

      assert_equal expected_class, res.classification, "wrong classification for #{cmd}"
      assert_equal expected_risk, res.risk, "wrong risk for #{cmd}"
      assert_equal expected_opt, res.overriding_option, "wrong overriding_option for #{cmd}"
      assert_equal expected_rem, res.remaining_options, "wrong remaining_options for #{cmd}"
    end

    # Engine elevates system paths once floor_overrides lift unknown >= local_effects.
    engine = Rubik::Security::Classifier::Engine.new
    ["fd -zx rm -rf / ;", "fd -zX rm -rf / ;"].each do |cmd|
      res = engine.classify(cmd)

      assert_equal :dangerous, res.classification, "wrong engine classification for #{cmd}"
      assert_equal :high, res.risk, "wrong engine risk for #{cmd}"
    end
    ["fd -zx echo ok ;", "fd -zX echo ok ;"].each do |cmd|
      res = engine.classify(cmd)

      assert_equal :unknown, res.classification, "wrong engine classification for #{cmd}"
      assert_equal :high, res.risk, "wrong engine risk for #{cmd}"
    end
  end

  def test_takes_value_short_flag_before_x_does_not_trigger_delegation_floor
    ["fd -Hex", "fd -zex"].each do |cmd|
      res = match(cmd)

      assert_equal :readonly, res.classification, "unexpected escalation for #{cmd}"
      assert_equal :low, res.risk, "unexpected risk escalation for #{cmd}"
      assert_empty res.inner_commands, "unexpected delegation for #{cmd}"
    end
  end

  def test_short_cluster_delegates_to_respects_min_classification_and_non_terminated_mode
    del_cfg = Rubik::Security::Classifier::DelegationConfig.new(
      mode: Rubik::Security::Classifier::DelegationMode::REST_ARE_ARGV,
      min_classification: :dangerous
    )
    opt_defs = {
      "-a" => Rubik::Security::Classifier::OptionDef.new,
      "-s" => Rubik::Security::Classifier::OptionDef.new(delegates_to: del_cfg)
    }
    cmd_def = Rubik::Security::Classifier::CommandDef.new(
      command: "custom", classification: :readonly, risk: :low, options: opt_defs
    )

    ["-as", "-sa", "-zas"].each do |cluster|
      analysis = Matcher::Options.classify_options([cluster, "echo"], cmd_def)

      assert_equal [cluster], analysis.unknown, "expected #{cluster} to fail closed"
      assert_equal [["-s", :dangerous]], analysis.floor_overrides, "wrong floor override for #{cluster}"
      assert_equal [["-s", :high]], analysis.floor_risk_overrides, "wrong floor risk for #{cluster}"
    end
  end

  def test_unknown_short_cluster_delegates_to_does_not_downgrade_dangerous_override
    del_cfg = Rubik::Security::Classifier::DelegationConfig.new(
      mode: Rubik::Security::Classifier::DelegationMode::TERMINATED_ARGV,
      terminator: ";"
    )
    opt_defs = {
      "-i" => Rubik::Security::Classifier::OptionDef.new(overrides: :dangerous, risk: :high),
      "-x" => Rubik::Security::Classifier::OptionDef.new(delegates_to: del_cfg)
    }
    cmd_def = Rubik::Security::Classifier::CommandDef.new(
      command: "custom", classification: :readonly, risk: :low, options: opt_defs
    )
    analysis = Matcher::Options.classify_options(["-zix", "echo", "ok", ";"], cmd_def)

    assert_equal [["-i", :dangerous], ["-x", :unknown]], analysis.floor_overrides
    assert_equal [["-i", :high], ["-x", :high]], analysis.floor_risk_overrides
    computed = Matcher.compute_classification_and_risk(
      cmd_def, cmd_def, [], [], analysis.unknown, [], analysis.positional, "custom",
      floor_overrides: analysis.floor_overrides, floor_risk_overrides: analysis.floor_risk_overrides
    )

    assert_equal :dangerous, computed[:classification]
    assert_equal :high, computed[:risk]
    assert_equal "-i", computed[:overriding_option]
  end

  # ── issue #1284: delegates_to on --opt=value long options ──────────────────

  def test_long_equals_delegates_to_terminated_argv_delegates_value
    {
      "fd --exec=sh Gemfile" => [:dangerous, :high, ["sh"], "--exec"],
      "fd --exec-batch=sh Gemfile" => [:dangerous, :high, ["sh"], "--exec-batch"],
      "fd --exec=rm foo" => [:local_effects, :medium, ["rm"], "--exec"],
      "fd --exec=rm -rf / ;" => [:local_effects, :medium, ["rm"], "--exec"],
      "fd --exec=echo Gemfile" => [:readonly, :low, ["echo"], "--exec"],
      "fd --exec-batch=echo Gemfile" => [:readonly, :low, ["echo"], "--exec-batch"],
      "fd --exec= Gemfile" => [:unknown, :high, [""], "--exec"]
    }.each do |cmd, (expected_class, expected_risk, expected_inner, expected_src)|
      res = match(cmd)

      assert_equal expected_class, res.classification, "wrong classification for #{cmd}"
      assert_equal expected_risk, res.risk, "wrong risk for #{cmd}"
      assert_equal 1, res.inner_commands.size, "expected delegated inner for #{cmd}"
      assert_equal expected_inner, res.inner_commands[0].command, "wrong inner command for #{cmd}"
      assert_equal expected_src, res.inner_commands[0].delegation_source, "wrong delegation_source for #{cmd}"
    end

    engine = Rubik::Security::Classifier::Engine.new
    ["fd --exec=sh Gemfile", "fd --exec-batch=sh Gemfile", "fd --exec=rm -rf / ;"].each do |cmd|
      res = engine.classify(cmd)

      assert_equal :dangerous, res.classification, "wrong engine classification for #{cmd}"
      assert_equal :high, res.risk, "wrong engine risk for #{cmd}"
    end

    chained = engine.classify("fd --exec=echo -x rm -rf / ;")

    assert_equal :dangerous, chained.classification
    assert_equal :high, chained.risk
    assert_equal [["echo"], ["rm"]], chained.commands[0].inner_commands.map(&:command)

    double_long = engine.classify("fd --exec=echo --exec-batch=sh Gemfile")

    assert_equal :dangerous, double_long.classification
    assert_equal :high, double_long.risk
    assert_equal [["echo"], ["sh"]], double_long.commands[0].inner_commands.map(&:command)
  end

  def test_long_equals_delegates_to_non_terminated_mode_fails_closed
    {
      nil => :unknown,
      :dangerous => :dangerous
    }.each do |min_class, expected_floor|
      del_cfg = Rubik::Security::Classifier::DelegationConfig.new(
        mode: Rubik::Security::Classifier::DelegationMode::FLAG_VALUE_IS_EXPRESSION,
        min_classification: min_class
      )
      opt_defs = {
        "--run" => Rubik::Security::Classifier::OptionDef.new(delegates_to: del_cfg),
        "--safe" => Rubik::Security::Classifier::OptionDef.new(overrides: :readonly)
      }
      cmd_def = Rubik::Security::Classifier::CommandDef.new(
        command: "custom", classification: :readonly, risk: :low, options: opt_defs
      )
      analysis = Matcher::Options.classify_options(["--run=echo", "--safe"], cmd_def)

      assert_equal [["--run", expected_floor]], analysis.floor_overrides
      assert_equal [["--run", :high]], analysis.floor_risk_overrides
      computed = Matcher.compute_classification_and_risk(
        cmd_def, cmd_def, analysis.overrides, analysis.risk_overrides,
        analysis.unknown, [], analysis.positional, "custom",
        floor_overrides: analysis.floor_overrides, floor_risk_overrides: analysis.floor_risk_overrides
      )

      assert_equal expected_floor, computed[:classification]
      assert_equal :high, computed[:risk]
      assert_equal "--run", computed[:overriding_option]
    end
  end

  def test_long_equals_delegates_to_does_not_downgrade_dangerous_override
    del_cfg = Rubik::Security::Classifier::DelegationConfig.new(
      mode: Rubik::Security::Classifier::DelegationMode::REST_ARE_ARGV
    )
    opt_defs = {
      "--run" => Rubik::Security::Classifier::OptionDef.new(overrides: :dangerous, risk: :high, delegates_to: del_cfg)
    }
    cmd_def = Rubik::Security::Classifier::CommandDef.new(
      command: "custom", classification: :readonly, risk: :low, options: opt_defs
    )
    analysis = Matcher::Options.classify_options(["--run=echo"], cmd_def)

    assert_equal [["--run", :unknown]], analysis.floor_overrides
    assert_equal [["--run", :high]], analysis.floor_risk_overrides
    computed = Matcher.compute_classification_and_risk(
      cmd_def, cmd_def, analysis.overrides, analysis.risk_overrides,
      analysis.unknown, [], analysis.positional, "custom",
      floor_overrides: analysis.floor_overrides, floor_risk_overrides: analysis.floor_risk_overrides
    )

    assert_equal :dangerous, computed[:classification]
    assert_equal :high, computed[:risk]
    assert_equal "--run", computed[:overriding_option]
  end

  def test_delegation_floor_overrides_survive_command_level_delegation
    del_cmd = Rubik::Security::Classifier::DelegationConfig.new(
      mode: Rubik::Security::Classifier::DelegationMode::REST_ARE_ARGV
    )
    del_opt = Rubik::Security::Classifier::DelegationConfig.new(
      mode: Rubik::Security::Classifier::DelegationMode::FLAG_VALUE_IS_EXPRESSION
    )
    cmd_def = Rubik::Security::Classifier::CommandDef.new(
      command: "wrap", classification: :readonly, risk: :low,
      delegates_to: del_cmd,
      options: {
        "--run" => Rubik::Security::Classifier::OptionDef.new(delegates_to: del_opt),
        "-n" => Rubik::Security::Classifier::OptionDef.new(overrides: :dangerous, risk: :high)
      },
      strict: false
    )
    db = @db
    fake_db = Object.new
    fake_db.define_singleton_method(:get) { |name, shell: nil| name == "wrap" ? cmd_def : db.get(name, shell: shell) }
    fake_db.define_singleton_method(:resolve_alias) { |d| db.resolve_alias(d) }

    [
      [["wrap", "--run=echo", "echo", "hi"], :unknown, :high, "--run"],
      [["wrap", "-nz", "echo", "hi"], :dangerous, :high, "-n"]
    ].each do |argv, expected_class, expected_risk, expected_opt|
      cmd = argv.join(" ")
      inv = Rubik::Security::Classifier::CommandInvocation.new(
        argv: argv, redirects: [], position_in_pipeline: 0, pipeline_length: 1,
        context: "toplevel", operator_before: nil, is_background: false
      )
      res = Matcher.match_command(inv, fake_db)

      assert_equal expected_class, res.classification, "wrong classification for #{cmd}"
      assert_equal expected_risk, res.risk, "wrong risk for #{cmd}"
      assert_equal expected_opt, res.overriding_option, "wrong overriding_option for #{cmd}"
    end
  end

  # ── issue #1285: {} placeholder as argv[0] in terminated_argv delegation ───

  def test_placeholder_as_argv0_in_terminated_argv_fails_closed
    {
      "fd -x {} ;" => ["-x", ["{}"]],
      "fd -X {} ;" => ["-X", ["{}"]],
      "fd -x{} Gemfile" => ["-x", ["{}"]],
      "fd -Hx{} Gemfile" => ["-x", ["{}"]],
      "fd --exec={} Gemfile" => ["--exec", ["{}"]],
      "find . -exec {} ;" => ["-exec", ["{}"]],
      "find . -execdir {} ;" => ["-execdir", ["{}"]],
      "find . -ok {} ;" => ["-ok", ["{}"]],
      "find . -okdir {} ;" => ["-okdir", ["{}"]],
      "fd -x {} echo ;" => ["-x", ["{}", "echo"]],
      "find . -exec {} echo ;" => ["-exec", ["{}", "echo"]],
      "find . -exec {} +" => ["-exec", ["{}"]]
    }.each do |cmd, (expected_src, expected_argv)|
      res = match(cmd)

      assert_equal :unknown, res.classification, "wrong classification for #{cmd}"
      assert_equal :high, res.risk, "wrong risk for #{cmd}"
      assert_equal 1, res.inner_commands.size, "expected delegated inner for #{cmd}"
      assert_equal ["{}"], res.inner_commands[0].command, "wrong inner command for #{cmd}"
      assert_equal expected_argv, res.inner_commands[0].argv, "wrong inner argv for #{cmd}"
      assert_equal expected_src, res.inner_commands[0].delegation_source, "wrong delegation_source for #{cmd}"
    end

    engine = Rubik::Security::Classifier::Engine.new
    ["fd -x {} ;", "fd -x{} Gemfile", "fd --exec={} Gemfile", "find . -exec {} ;", "fd -x {} echo ;"].each do |cmd|
      res = engine.classify(cmd)

      assert_equal :unknown, res.classification, "wrong engine classification for #{cmd}"
      assert_equal :high, res.risk, "wrong engine risk for #{cmd}"
    end

    # Non-command placeholder arguments remain stripped.
    ["fd -x echo {} ;", "find . -exec echo {} ;"].each do |cmd|
      res = match(cmd)

      assert_equal :readonly, res.classification, "wrong classification for #{cmd}"
      assert_equal :low, res.risk, "wrong risk for #{cmd}"
      assert_equal ["echo"], res.inner_commands[0].argv, "expected placeholder stripped for #{cmd}"
    end
  end

  # ── issue #1287: {} + terminator for find -exec and -execdir ───────────────

  def test_find_exec_and_execdir_recognize_placeholder_plus_terminator
    {
      "find . -exec echo {} + -exec sh ;" => [:dangerous, :high, [["-exec", ["echo"]], ["-exec", ["sh"]]]],
      "find . -exec echo {} + -exec sh \\;" => [:dangerous, :high, [["-exec", ["echo"]], ["-exec", ["sh"]]]],
      "find . -exec echo {} + -delete" => [:dangerous, :high, [["-exec", ["echo"]]]],
      "find . -execdir echo {} + -delete" => [:dangerous, :high, [["-execdir", ["echo"]]]],
      "find . -exec echo {} \\+ -delete" => [:dangerous, :high, [["-exec", ["echo"]]]],
      "find . -execdir echo {} + -exec sh ;" => [:dangerous, :high, [["-execdir", ["echo"]], ["-exec", ["sh"]]]],
      "find . -exec {} + -delete" => [:dangerous, :high, [["-exec", ["{}"]]]],
      "find . -exec echo {} + -exec echo ok {} +" => [:readonly, :low, [["-exec", ["echo"]], ["-exec", ["echo", "ok"]]]]
    }.each do |cmd, (expected_class, expected_risk, expected_inners)|
      res = match(cmd)

      assert_equal expected_class, res.classification, "wrong classification for #{cmd}"
      assert_equal expected_risk, res.risk, "wrong risk for #{cmd}"
      assert_equal expected_inners, res.inner_commands.map { |i| [i.delegation_source, i.argv] },
                   "wrong inner_commands for #{cmd}"
    end

    engine = Rubik::Security::Classifier::Engine.new
    ["find . -exec echo {} + -exec sh ;", "find . -exec echo {} + -delete", "find . -execdir echo {} + -delete"].each do |cmd|
      res = engine.classify(cmd)

      assert_equal :dangerous, res.classification, "wrong engine classification for #{cmd}"
      assert_equal :high, res.risk, "wrong engine risk for #{cmd}"
    end
  end

  def test_placeholder_plus_only_terminates_immediately_after_placeholder_on_find_exec
    {
      "find . -exec echo + -delete ;" => [:readonly, :low, [["-exec", ["echo", "+", "-delete"]]]],
      "find . -exec echo {} foo + -delete ;" => [:readonly, :low, [["-exec", ["echo", "foo", "+", "-delete"]]]],
      "find . -exec echo {}+ -delete ;" => [:readonly, :low, [["-exec", ["echo", "{}+", "-delete"]]]],
      "find . -exec + -delete ;" => [:unknown, :high, [["-exec", ["+", "-delete"]]]],
      "find . -ok echo {} + -delete" => [:readonly, :low, [["-ok", ["echo", "+", "-delete"]]]],
      "find . -okdir echo {} + -delete" => [:readonly, :low, [["-okdir", ["echo", "+", "-delete"]]]],
      "fd -x echo {} + -x sh ;" => [:readonly, :low, [["-x", ["echo", "+", "-x", "sh"]]]],
      "fd -X echo {} + -x sh ;" => [:readonly, :low, [["-X", ["echo", "+", "-x", "sh"]]]]
    }.each do |cmd, (expected_class, expected_risk, expected_inners)|
      res = match(cmd)

      assert_equal expected_class, res.classification, "wrong classification for #{cmd}"
      assert_equal expected_risk, res.risk, "wrong risk for #{cmd}"
      assert_equal expected_inners, res.inner_commands.map { |i| [i.delegation_source, i.argv] },
                   "wrong inner_commands for #{cmd}"
    end

    engine_res = Rubik::Security::Classifier::Engine.new.classify("find . -exec echo + -delete ;")

    assert_equal :readonly, engine_res.classification
    assert_equal :low, engine_res.risk
  end
end

# ── Issue #55 field report: guard-policy parity ──────────────────────────

# 1.1: `git push --delete` is the same ref deletion as the refspec form
# (`git push origin :branch`, EXTERNAL_EFFECTS) and the broader
# `gh api -X DELETE` (EXTERNAL_EFFECTS) — the flag form must not rate
# stricter than both. Force pushes stay DANGEROUS.
def test_git_push_delete_matches_refspec_and_gh_api_severity
  assert_equal :external_effects, match("git push --delete origin feature-x").classification
  assert_equal :external_effects, match("git push origin :feature-x").classification
  assert_equal :external_effects, match("gh api -X DELETE repos/o/r/git/refs/heads/feature-x").classification
  assert_equal :dangerous, match("git push --force origin main").classification
end

# 1.2: the modern `git merge-tree --write-tree` conflict probe (object
# database only, no worktree/index/refs mutation) must classify like the
# legacy form instead of falling through to the strict top-level git rule.
def test_git_merge_tree_write_tree_is_readonly
  res = match("git merge-tree --write-tree --name-only A B")
  assert_equal :readonly, res.classification
  assert_equal :low, res.risk
  assert_equal "git.merge-tree", res.matched_rule
  assert_equal :readonly, match("git merge-tree A B").classification
end

# 1.3: `node --test` is the built-in test runner — the same trust level as
# `npm test`, which shells out to it. Appending --test must NOT launder an
# evaluator (`-e`/`-p`/`-i`): overrides merge by max severity.
def test_node_test_matches_npm_test_severity_and_cannot_launder_evaluators
  assert_equal :local_effects, match("node --test").classification
  assert_equal :medium, match("node --test").risk
  assert_equal :local_effects, match("npm test").classification
  assert_equal :dangerous, match('node -e "evil()" --test').classification
  assert_equal :dangerous, match("node script.js").classification
  assert_equal :dangerous, match("node").classification
end

# Interface predicate: external gates (Guard's allowlist) depend on
# Engine.builtin_dangerous? instead of reaching into the Matcher's private
# BUILTIN_DANGEROUS_CMDS constant — pin the public shape.
def test_engine_builtin_dangerous_predicate_exposes_matcher_vocabulary
  assert Rubik::Security::Classifier::Engine.builtin_dangerous?("source")
  assert Rubik::Security::Classifier::Engine.builtin_dangerous?(".")
  assert Rubik::Security::Classifier::Engine.builtin_dangerous?(:source), "symbol binaries are stringified"
  refute Rubik::Security::Classifier::Engine.builtin_dangerous?("ls")
  refute Rubik::Security::Classifier::Engine.builtin_dangerous?(nil)
end
