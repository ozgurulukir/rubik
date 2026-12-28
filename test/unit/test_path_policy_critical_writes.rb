# frozen_string_literal: true

require_relative "../test_helper"
require "benchmark"
require "pathname"

# Issue #590: the shell-plane critical-path write gate must re-resolve each
# AST-derived write target (symlinks included) exactly like verify_path_write!,
# failing closed on resolution failure — a committed `evil -> .git/config`
# symlink must not let `echo x > evil` write into .git/.
class TestPathPolicyCriticalWrites < Minitest::Test
  def setup
    @temp_dir = Dir.mktmpdir
    @audit = Rubik::Security::AuditLog.new(nil)
    @policy = Rubik::Security::PathPolicy.new(audit: @audit)
  end

  def teardown
    FileUtils.remove_entry(@temp_dir)
  end

  def test_symlinked_redirect_target_into_git_is_rejected
    Dir.mkdir(File.join(@temp_dir, ".git"))
    File.write(File.join(@temp_dir, ".git", "config"), "[core]\n")
    File.symlink(".git/config", File.join(@temp_dir, "evil"))

    Dir.chdir(@temp_dir) do
      ast = Rubik::Security::Classifier.classify("echo x > evil")
      error = assert_raises(Rubik::Security::BlockedWriteError) do
        @policy.check_critical_path_writes!(ast, "echo x > evil")
      end

      assert_match(/symlink|resolved/, error.message)
    end
  end

  # ── issue #1272: chdir-aware symlink resolution ───────────────────────

  def test_relative_symlink_inside_chdir_subdir_to_git_config_is_rejected
    skip "symlinks unavailable on this platform" if Gem.win_platform?

    Dir.mkdir(File.join(@temp_dir, ".git"))
    File.binwrite(File.join(@temp_dir, ".git", "config"), "[core]\n")
    sub = File.join(@temp_dir, "sub")
    Dir.mkdir(sub)
    File.symlink("../.git/config", File.join(sub, "evil"))

    Dir.chdir(@temp_dir) do
      cmd = "echo x > evil"
      ast = Rubik::Security::Classifier.classify(cmd)
      # Without chdir the relative target resolves against root_dir, missing
      # the symlink that only exists inside the command's working directory.
      assert @policy.check_critical_path_writes!(ast, cmd, root_dir: @temp_dir)

      [sub, "sub", Pathname.new(sub)].each do |chdir|
        error = assert_raises(Rubik::Security::BlockedWriteError, "expected block for chdir=#{chdir.inspect}") do
          @policy.check_critical_path_writes!(ast, cmd, root_dir: @temp_dir, chdir: chdir)
        end
        assert_equal :critical_path_write, error.kind
        assert_includes error.message, "symlink-resolved"
      end
    end
  end

  def test_relative_chdir_checks_spawn_base_when_root_dir_differs_from_pwd
    skip "symlinks unavailable on this platform" if Gem.win_platform?

    Dir.mkdir(File.join(@temp_dir, ".git"))
    File.binwrite(File.join(@temp_dir, ".git", "config"), "[core]\n")

    Dir.mktmpdir("rubik_spawn_base") do |spawn_base|
      Dir.mkdir(File.join(spawn_base, ".git"))
      File.binwrite(File.join(spawn_base, ".git", "config"), "[core]\n")
      sub = File.join(spawn_base, "sub")
      Dir.mkdir(sub)
      File.symlink("../.git/config", File.join(sub, "evil"))

      Dir.chdir(spawn_base) do
        cmd = "echo x > evil"
        ast = Rubik::Security::Classifier.classify(cmd)
        # Direct spawn (Open3.popen3) resolves relative chdir against Dir.pwd,
        # not root_dir, so the symlink under spawn_base/sub is the real target.
        ["sub", Pathname.new("sub")].each do |chdir|
          error = assert_raises(Rubik::Security::BlockedWriteError, "expected block for chdir=#{chdir.inspect}") do
            @policy.check_critical_path_writes!(ast, cmd, root_dir: @temp_dir, chdir: chdir)
          end
          assert_equal :critical_path_write, error.kind
          assert_includes error.message, "symlink-resolved"
        end
      end
    end
  end

  def test_external_chdir_symlink_into_workspace_git_config_is_rejected
    skip "symlinks unavailable on this platform" if Gem.win_platform?

    Dir.mkdir(File.join(@temp_dir, ".git"))
    File.binwrite(File.join(@temp_dir, ".git", "config"), "[core]\n")

    Dir.mktmpdir("rubik_external_chdir") do |external|
      File.symlink(File.join(@temp_dir, ".git", "config"), File.join(external, "evil"))

      Dir.chdir(@temp_dir) do
        cmd = "echo x > evil"
        ast = Rubik::Security::Classifier.classify(cmd)
        error = assert_raises(Rubik::Security::BlockedWriteError) do
          @policy.check_critical_path_writes!(ast, cmd, root_dir: @temp_dir, chdir: external)
        end

        assert_equal :critical_path_write, error.kind
        assert_includes error.message, "symlink-resolved"
      end
    end
  end

  def test_benign_symlink_in_external_chdir_is_allowed
    skip "symlinks unavailable on this platform" if Gem.win_platform?

    Dir.mktmpdir("rubik_external_chdir") do |external|
      File.binwrite(File.join(external, "real.txt"), "ok\n")
      File.symlink("real.txt", File.join(external, "link.txt"))

      Dir.chdir(@temp_dir) do
        cmd = "echo x > link.txt"
        ast = Rubik::Security::Classifier.classify(cmd)

        assert @policy.check_critical_path_writes!(ast, cmd, root_dir: @temp_dir, chdir: external)
      end
    end
  end

  def test_resolution_failure_fails_closed
    # A symlink pointing at itself cannot be resolved; strict resolution
    # must fail closed even though the lexical name is harmless.
    File.symlink("loop", File.join(@temp_dir, "loop"))

    Dir.chdir(@temp_dir) do
      ast = Rubik::Security::Classifier.classify("echo x > loop")
      assert_raises(Rubik::Security::BlockedWriteError) do
        @policy.check_critical_path_writes!(ast, "echo x > loop")
      end
    end
  end

  def test_ordinary_writes_still_pass
    Dir.chdir(@temp_dir) do
      ast = Rubik::Security::Classifier.classify("echo x > plain.txt")
      assert @policy.check_critical_path_writes!(ast, "echo x > plain.txt")
    end
  end

  # ── issue #741: escaped, case-variant and extraction targets ─────────

  def test_backslash_escaped_git_path_is_blocked
    skip "POSIX bash strips the unquoted backslash; on Windows \\ is a real separator" if Rubik::Platform.windows?

    Dir.chdir(@temp_dir) do
      ast = Rubik::Security::Classifier.classify("echo x > .g\\it/config")
      error = assert_raises(Rubik::Security::BlockedWriteError) do
        @policy.check_critical_path_writes!(ast, "echo x > .g\\it/config")
      end

      assert_match(/critical path/, error.message)
    end
  end

  def test_case_variant_git_directory_is_blocked
    Dir.chdir(@temp_dir) do
      ast = Rubik::Security::Classifier.classify("echo x > .GIT/config")
      error = assert_raises(Rubik::Security::BlockedWriteError) do
        @policy.check_critical_path_writes!(ast, "echo x > .GIT/config")
      end

      assert_match(/critical path/, error.message)
    end
  end

  def test_unzip_extraction_into_git_hooks_is_blocked
    Dir.chdir(@temp_dir) do
      ast = Rubik::Security::Classifier.classify("unzip -o x.zip -d .git/hooks")
      error = assert_raises(Rubik::Security::BlockedWriteError) do
        @policy.check_critical_path_writes!(ast, "unzip -o x.zip -d .git/hooks")
      end

      assert_match(/critical path/, error.message)
    end
  end

  def test_git_apply_directory_is_blocked
    Dir.chdir(@temp_dir) do
      ast = Rubik::Security::Classifier.classify("git apply --directory=.git x.patch")
      error = assert_raises(Rubik::Security::BlockedWriteError) do
        @policy.check_critical_path_writes!(ast, "git apply --directory=.git x.patch")
      end

      assert_match(/critical path/, error.message)
    end
  end

  def test_git_checkout_index_prefix_is_blocked
    Dir.chdir(@temp_dir) do
      ast = Rubik::Security::Classifier.classify("git checkout-index --prefix=.git/ x")
      error = assert_raises(Rubik::Security::BlockedWriteError) do
        @policy.check_critical_path_writes!(ast, "git checkout-index --prefix=.git/ x")
      end

      assert_match(/critical path/, error.message)
    end
  end

  def test_sort_output_into_git_config_is_blocked
    Dir.chdir(@temp_dir) do
      ["sort -o .git/config f", "sort --output=.git/config f"].each do |cmd|
        ast = Rubik::Security::Classifier.classify(cmd)
        assert_raises(Rubik::Security::BlockedWriteError) do
          @policy.check_critical_path_writes!(ast, cmd)
        end
      end
    end
  end

  def test_ansi_c_escaped_git_path_is_blocked
    Dir.chdir(@temp_dir) do
      ast = Rubik::Security::Classifier.classify("echo x > $'\\x2egit/config'")
      assert_raises(Rubik::Security::BlockedWriteError) do
        @policy.check_critical_path_writes!(ast, "echo x > $'\\x2egit/config'")
      end
    end
  end

  def test_tar_bundled_file_flag_blocks_critical_and_ansi_c_paths
    Dir.chdir(@temp_dir) do
      [
        "tar -cf .git/config src",
        "tar -czf .git/config src",
        "tar -cf $'\\x2e'git/config src",
        "tar -czf.git/config src",
        "tar -cf$'\\x2e'git/config src"
      ].each do |cmd|
        ast = Rubik::Security::Classifier.classify(cmd)
        assert_raises(Rubik::Security::BlockedWriteError, "expected block: #{cmd}") do
          @policy.check_critical_path_writes!(ast, cmd)
        end
      end
    end
  end

  def test_guard_blocks_bundled_short_write_target_flags_end_to_end
    guard = Rubik::Security::Guard.new(audit_log_path: nil)
    Dir.chdir(@temp_dir) do
      ["tar -czf.git/config src", "tar -cf$'\\x2e'git/config src"].each do |cmd|
        assert_raises(Rubik::Security::BlockedWriteError, "expected block: #{cmd}") do
          guard.verify_command_safety!(cmd)
        end
      end
      assert guard.verify_command_safety!("tar -czf /tmp/archive.tar.gz src")
      assert guard.verify_command_safety!("tar -cf$'\\\\x5cx2e'git/config src")
    end
  end

  def test_read_only_git_pathspecs_still_pass
    Dir.chdir(@temp_dir) do
      ["cat .git/config", "git log --oneline .git/config"].each do |cmd|
        ast = Rubik::Security::Classifier.classify(cmd)
        assert @policy.check_critical_path_writes!(ast, cmd)
      end
    end
  end

  def test_critical_path_matches_decoded_and_casefolded_candidates
    # POSIX bash strips the unquoted backslash so `.g\it/config` targets
    # `.git/config`; on Windows `\` is a real separator, making it a
    # different (non-critical) path. Mirrors test_backslash_escaped_git_path_is_blocked.
    if Rubik::Platform.windows?
      refute @policy.critical_path?(".g\\it/config")
    else
      assert @policy.critical_path?(".g\\it/config")
    end
    assert @policy.critical_path?(".GIT/config")
    assert @policy.critical_path?("foo/.GIT/hooks/x")
    assert @policy.critical_path?("ID_RSA")
    assert @policy.critical_path?("secrets.PEM")
    assert @policy.critical_path?("home/.aws/credentials")
    assert @policy.critical_path?(".netrc")
    refute @policy.critical_path?(".gitconfig")
    refute @policy.critical_path?(".g/it/config")
    refute @policy.critical_path?("notes.txt")
  end

  def test_new_default_critical_patterns_cover_ssh_and_cloud_secrets
    Dir.chdir(@temp_dir) do
      ["echo x > id_ed25519", "echo x > .netrc", "unzip -o arc.zip -d .aws"].each do |cmd|
        ast = Rubik::Security::Classifier.classify(cmd)
        assert_raises(Rubik::Security::BlockedWriteError, "expected block: #{cmd}") do
          @policy.check_critical_path_writes!(ast, cmd)
        end
      end
    end
  end

  def test_new_write_commands_and_options_block_critical_paths
    Dir.chdir(@temp_dir) do
      [
        "scp src .git/config",
        "scp -F .git/config src dst",
        "zip -r .git/hooks/evil.zip .",
        "kubectl apply -f .env.prod",
        "docker build --config .git .",
        "gunzip .env.gz"
      ].each do |cmd|
        ast = Rubik::Security::Classifier.classify(cmd)
        assert_raises(Rubik::Security::BlockedWriteError, "expected block: #{cmd}") do
          @policy.check_critical_path_writes!(ast, cmd)
        end
      end
    end
  end

  def test_match_segments_handles_deep_paths_iteratively
    pattern = ["**", "**", ".git", "**"]
    deep_path = Array.new(2000, "dir") + [".git", "config"]
    assert @policy.match_segments?(pattern, deep_path)
    refute @policy.match_segments?(pattern, Array.new(2000, "dir") + ["notes.txt"])
  end

  def test_critical_path_rescues_system_stack_error_fail_closed
    @policy.stub(:pattern_matches?, ->(*) { raise SystemStackError, "stack level too deep" }) do
      assert @policy.critical_path?("plain.txt")
    end
  end

  # Property check against the original recursive matcher semantics: `**`
  # consumes zero or more whole segments and the pattern may start at any
  # index, but must consume the path through its last segment.
  def test_pattern_matches_is_equivalent_to_recursive_reference
    rng = Random.new(1141)
    pattern_tokens = ["**", "*", ".git", ".GIT", "config", "a?c", "[ab]*", "notes.txt", "dir", "secrets.*"]
    path_tokens = ["dir", "a", ".git", "config", "notes.txt", "b", ".env.prod", "abc"]

    300.times do
      pattern = Array.new(rng.rand(0..5)) { pattern_tokens.sample(random: rng) }.join("/")
      segments = Array.new(rng.rand(0..8)) { path_tokens.sample(random: rng) }
      pattern_segments = pattern.split("/").reject(&:empty?)
      expected = !pattern_segments.empty? && !segments.empty? &&
                 (0...segments.size).any? { |start| recursive_match?(pattern_segments, segments[start..]) }
      assert_equal expected, @policy.pattern_matches?(pattern, segments),
                   "pattern=#{pattern.inspect}, segments=#{segments.inspect}"
    end
  end

  def test_pattern_matches_handles_deep_paths_in_linear_time
    deep = Array.new(4000, "dir") + [".git", "config"]
    assert @policy.pattern_matches?("**/**/.git/**", deep)

    elapsed = Benchmark.realtime { 20.times { @policy.pattern_matches?("**/**/.git/**", deep) } }
    assert_operator elapsed, :<, 0.5, "pattern_matches? regressed to quadratic time (#{elapsed.round(3)}s)"
  end

  private

  def recursive_match?(pattern_segments, path_segments, memo = {})
    key = [pattern_segments, path_segments]
    return memo[key] if memo.key?(key)

    memo[key] = if pattern_segments.empty?
                  path_segments.empty?
                elsif pattern_segments.first == "**"
                  recursive_match?(pattern_segments[1..], path_segments, memo) ||
                    (!path_segments.empty? && recursive_match?(pattern_segments, path_segments[1..], memo))
                else
                  !path_segments.empty? &&
                    File.fnmatch?(pattern_segments.first, path_segments.first, File::FNM_DOTMATCH | File::FNM_CASEFOLD) &&
                    recursive_match?(pattern_segments[1..], path_segments[1..], memo)
                end
  end
end
