# frozen_string_literal: true

require_relative "../test_helper"

# Issue #740: write targets attached to their option (`--opt=value`,
# `-Xvalue`) skipped the system-path elevation because system_path? rightly
# rejects flag-shaped tokens — the separate-token spellings were blocked
# while the joined spellings ran. Every joined form below must reach the
# same verdict as its split form.
class TestOptionValueSystemPaths < Minitest::Test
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

  # ── long option with = value ─────────────────────────────────────────

  def test_cp_target_directory_joined_form_matches_split_form
    assert_equal classify("cp -t /etc x").classification, classify("cp --target-directory=/etc x").classification
    assert_gate_blocked("cp --target-directory=/etc x")
  end

  def test_sort_output_joined_form_matches_split_form
    assert_equal classify("sort -o /etc/x f").classification, classify("sort --output=/etc/x f").classification
    assert_gate_blocked("sort --output=/etc/x f")
  end

  def test_curl_output_joined_form_matches_split_form
    assert_equal classify("curl -o /etc/x http://x").classification, classify("curl --output=/etc/x http://x").classification
    assert_gate_blocked("curl --output=/etc/x http://x")
  end

  # ── joined short option values ───────────────────────────────────────

  def test_cp_joined_short_option_value_matches_split_form
    assert_equal classify("cp -t /etc x").classification, classify("cp -t/etc x").classification
    assert_gate_blocked("cp -t/etc x")
  end

  def test_mv_joined_short_option_value_matches_split_form
    assert_equal classify("mv -t /etc x").classification, classify("mv -t/etc x").classification
    assert_gate_blocked("mv -t/etc x")
  end

  def test_curl_joined_short_option_value_matches_split_form
    assert_equal classify("curl -o /etc/x http://x").classification, classify("curl -o/etc/x http://x").classification
    assert_gate_blocked("curl -o/etc/x http://x")
  end

  def test_wget_joined_short_option_value_matches_split_form
    assert_equal classify("wget -O /etc/x http://x").classification, classify("wget -O/etc/x http://x").classification
    assert_gate_blocked("wget -O/etc/x http://x")
  end

  # ── user-writable critical destinations ──────────────────────────────

  def test_home_destination_via_joined_option_is_dangerous
    assert_equal :dangerous, classify("cp --target-directory=~/.ssh x").classification
    assert_equal :dangerous, classify("sort --output=~/.bashrc f").classification
  end

  def test_sort_output_into_git_config_is_blocked
    res = classify("sort --output=.git/config f")

    assert_equal :local_effects, res.classification
    assert_gate_blocked("sort --output=.git/config f")
    assert_gate_blocked("sort -o .git/config f")
  end

  # ── inner commands and parity guards ─────────────────────────────────

  def test_joined_option_value_inside_delegated_command_is_blocked
    assert_gate_blocked("bash -c 'cp -t/etc x'")
  end

  def test_separate_option_value_flag_without_target_stays_readonly
    res = classify("grep -e /etc x")

    assert_equal :readonly, res.classification
  end

  def test_short_flag_cluster_without_value_stays_readonly
    res = classify("head -n5 f")

    assert_equal :readonly, res.classification
  end
end
