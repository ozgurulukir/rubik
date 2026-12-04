# frozen_string_literal: true

require_relative "../test_helper"

# Issue #738: `>|`/`<>` and fd-prefixed redirects must classify as writes,
# and command/process substitutions inside redirect targets and here-strings
# must surface in the classifier result. Every shape below previously ran
# with no confirmation: CommandGate#verify_allow_classification! auto-allows
# readonly/local_effects verdicts, so an invisible write or payload never
# reached an approval gate.
class TestRedirectWriteClassification < Minitest::Test
  def classify(cmd)
    Rubik::Security::Classifier.classify(cmd)
  end

  def gate
    @gate ||= Rubik::Security::Guard.new
  end

  def assert_gate_blocked(cmd)
    assert_raises(Rubik::Security::BlockedWriteError, "expected gate to block: #{cmd}") do
      gate.verify_command_safety!(cmd)
    end
  end

  # ── noclobber `>|` truncates exactly like `>` ────────────────────────

  def test_noclobber_redirect_is_a_write_not_readonly
    res = classify("cat x >| /etc/y")

    refute_equal :readonly, res.classification
    assert_equal ["/etc/y"], res.write_paths
    assert_gate_blocked("cat x >| /etc/y")
  end

  def test_noclobber_redirect_into_critical_path_is_blocked
    res = classify("cat x >| .git/config")

    assert_equal [".git/config"], res.write_paths
    assert_gate_blocked("cat x >| .git/config")
    assert_gate_blocked("cat x >| .env")
  end

  def test_noclobber_redirect_inside_delegation_is_blocked
    assert_gate_blocked("bash -c 'echo x >| /etc/y'")
    assert_gate_blocked("xargs echo x >| .git/config")
  end

  def test_fd_prefixed_noclobber_redirect_is_a_write
    res = classify("echo x 1>| .git/config")

    assert_equal [".git/config"], res.write_paths
    assert_gate_blocked("echo x 1>| .git/config")
  end

  # ── `<>` opens the file read-write ───────────────────────────────────

  def test_read_write_redirect_is_a_write_not_readonly
    res = classify("cat x <> /etc/y")

    refute_equal :readonly, res.classification
    assert_equal ["/etc/y"], res.write_paths
    assert_gate_blocked("cat x <> /etc/y")
  end

  def test_read_write_redirect_inside_compound_command_is_blocked
    res = classify("find . -name x -exec cat x <> /etc/y ;")

    assert_equal :dangerous, res.classification
    assert_gate_blocked("find . -name x -exec cat x <> /etc/y ;")
  end

  # ── fd-prefixed and `&>>` targets become write paths ─────────────────

  def test_fd_prefixed_write_target_reaches_critical_path_policy
    res = classify("echo x 1>.git/config")

    assert_equal [".git/config"], res.write_paths
    assert_gate_blocked("echo x 1>.git/config")
    assert_gate_blocked("echo x 1>.env")
  end

  def test_append_both_fds_target_reaches_critical_path_policy
    res = classify("echo x &>>.git/config")

    assert_equal [".git/config"], res.write_paths
    assert_gate_blocked("echo x &>>.git/config")
  end

  def test_fd_prefixed_write_through_symlink_is_blocked
    Dir.mktmpdir do |dir|
      Dir.mkdir(File.join(dir, ".git"))
      File.write(File.join(dir, ".git", "config"), "[core]\n")
      File.symlink(".git/config", File.join(dir, "evil"))

      Dir.chdir(dir) do
        assert_gate_blocked("echo x 1> evil")
      end
    end
  end

  # ── substitutions inside redirect targets and here-strings ───────────

  def test_command_substitution_in_redirect_target_is_classified
    res = classify('ls > "$(id -u)"')

    assert res.commands.any? { |c| c.argv == ["id", "-u"] },
           "the substitution payload must appear in the classifier result"
  end

  def test_process_substitution_in_input_redirect_is_classified
    res = classify("ls < <(id -u)")

    assert res.commands.any? { |c| c.argv == ["id", "-u"] },
           "the process substitution payload must appear in the classifier result"
  end

  def test_process_substitution_in_stderr_redirect_is_classified
    res = classify("ls 2> >(id -u)")

    assert res.commands.any? { |c| c.argv == ["id", "-u"] },
           "the process substitution payload must appear in the classifier result"
  end

  def test_command_substitution_in_here_string_is_classified
    res = classify('ls <<< "$(id -u)"')

    assert res.commands.any? { |c| c.argv == ["id", "-u"] },
           "the here-string payload must appear in the classifier result"
  end

  def test_dangerous_substitution_in_redirect_target_blocks
    assert_gate_blocked('ls > "$(rm -rf /)"')
    assert_gate_blocked("ls < <(rm -rf /)")
  end

  def test_substitution_inside_delegated_redirect_target_is_classified
    res = classify('bash -c \'ls <<< "$(id -u)"\'')

    top = res.commands.first
    assert top.inner_commands.any? { |i| i.argv == ["id", "-u"] },
           "the here-string payload must surface inside the delegated command"

    res2 = classify("bash -c 'ls < <(rm -rf x)'")
    top2 = res2.commands.first
    assert top2.inner_commands.any? { |i| i.argv == ["rm", "-rf", "x"] },
           "the process substitution payload must surface inside the delegated command"
  end

  def test_substitution_in_find_exec_redirect_target_is_classified
    res = classify("find . -exec ls > $(id -u) ;")

    assert res.commands.any? { |c| c.argv == ["id", "-u"] },
           "the redirect payload under find -exec must appear in the classifier result"
  end

  def test_substitution_in_xargs_input_redirect_is_classified
    res = classify("xargs ls < <(id -u)")

    assert res.commands.any? { |c| c.argv == ["id", "-u"] },
           "the redirect payload under xargs must appear in the classifier result"
  end

  # ── parity guards: previously-correct behaviour must not regress ─────

  def test_plain_read_redirect_stays_a_read
    res = classify("grep x < /etc/hosts")

    assert_equal ["/etc/hosts"], res.read_paths
    assert_empty res.write_paths
  end

  def test_fd_duplication_to_digit_target_stays_non_write
    res = classify("echo hello > out.txt 2>&1 < in.txt")

    assert_equal ["out.txt"], res.write_paths
    assert_equal ["in.txt"], res.read_paths
  end

  def test_dev_null_target_stays_unclassified
    res = classify("echo x > /dev/null")

    assert_empty res.write_paths
  end

  def test_heredoc_body_stays_data
    res = classify("cat <<EOF\n$(rm -rf x)\nEOF")

    assert res.commands.none? { |c| c.argv == ["rm", "-rf", "x"] },
           "heredoc bodies are data, not commands"
  end
end
