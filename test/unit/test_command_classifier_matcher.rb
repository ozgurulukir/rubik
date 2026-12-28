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
