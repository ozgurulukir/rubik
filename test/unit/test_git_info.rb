# frozen_string_literal: true

require_relative "../test_helper"

class TestGitInfo < Minitest::Test
  def setup
    @temp_dir = Dir.mktmpdir
  end

  def teardown
    FileUtils.remove_entry(@temp_dir)
  end

  def test_git_repo_detection
    git_info = Rubik::Context::GitInfo.new(root_dir: @temp_dir)
    refute git_info.git_repo?

    FileUtils.mkdir_p(File.join(@temp_dir, ".git"))
    assert git_info.git_repo?
  end

  def test_active_branch_resolution
    git_info = Rubik::Context::GitInfo.new(root_dir: @temp_dir)
    assert_nil git_info.active_branch

    git_dir = File.join(@temp_dir, ".git")
    FileUtils.mkdir_p(git_dir)

    File.write(File.join(git_dir, "HEAD"), "ref: refs/heads/main\n")
    assert_equal "main", git_info.active_branch

    File.write(File.join(git_dir, "HEAD"), "1234567890abcdef\n")
    assert_equal "1234567", git_info.active_branch
  end

  def test_active_branch_in_linked_worktree
    real_git = File.join(@temp_dir, "realgit")
    FileUtils.mkdir_p(real_git)
    File.write(File.join(real_git, "HEAD"), "ref: refs/heads/wt-branch\n")

    worktree = File.join(@temp_dir, "worktree")
    FileUtils.mkdir_p(worktree)
    File.write(File.join(worktree, ".git"), "gitdir: #{real_git}\n")

    git_info = Rubik::Context::GitInfo.new(root_dir: worktree)
    assert git_info.git_repo?, "worktree (.git as FILE) is a git repo"
    assert_equal "wt-branch", git_info.active_branch
  end

  def test_active_branch_with_relative_gitdir
    real_git = File.join(@temp_dir, "realgit")
    FileUtils.mkdir_p(real_git)
    File.write(File.join(real_git, "HEAD"), "ref: refs/heads/rel-wt\n")

    worktree = File.join(@temp_dir, "nested", "worktree")
    FileUtils.mkdir_p(worktree)
    File.write(File.join(worktree, ".git"), "gitdir: ../../realgit\n")

    git_info = Rubik::Context::GitInfo.new(root_dir: worktree)
    assert_equal "rel-wt", git_info.active_branch, "relative gitdir resolves against the root"
  end

  def test_status_with_mock_runner
    mock_runner = lambda do |cmd|
      if cmd.include?("status")
        [" M file.txt\n", 0]
      else
        ["", 1]
      end
    end

    git_info = Rubik::Context::GitInfo.new(root_dir: @temp_dir, process_runner: mock_runner)
    FileUtils.mkdir_p(File.join(@temp_dir, ".git"))
    File.write(File.join(@temp_dir, ".git", "HEAD"), "ref: refs/heads/feature")

    status = git_info.status
    assert status[:git]
    assert_equal "feature", status[:branch]
    assert status[:dirty]
  end

  def test_status_parses_porcelain_v2_branch_upstream_and_ahead_behind
    runner = lambda do |cmd|
      if cmd.include?("status")
        ["# branch.oid abc\n# branch.head feature\n# branch.upstream origin/feature\n# branch.ab +2 -1\n", 0]
      else
        ["", 1]
      end
    end

    git_info = Rubik::Context::GitInfo.new(root_dir: @temp_dir, process_runner: runner)
    FileUtils.mkdir_p(File.join(@temp_dir, ".git"))

    status = git_info.status
    assert_equal "feature", status[:branch]
    assert_equal "origin/feature", status[:upstream]
    assert_equal 2, status[:ahead]
    assert_equal 1, status[:behind]
    refute status[:dirty]
  end

  def test_merge_readiness_probes_local_merge_tree_and_skips_remote
    runner = lambda do |cmd|
      case Array(cmd).first
      when "status" then ["# branch.head feature\n# branch.ab +1 -0\n", 0]
      when "merge-tree" then ["tree\nCONFLICT (content): Merge conflict in app.rb\n", 1]
      else ["", 1]
      end
    end

    git_info = Rubik::Context::GitInfo.new(root_dir: @temp_dir, process_runner: runner)
    FileUtils.mkdir_p(File.join(@temp_dir, ".git"))

    result = git_info.merge_readiness(base_ref: "origin/main", include_remote: false)
    assert result[:local_merge][:checked]
    assert result[:local_merge][:conflict]
    assert_includes result[:local_merge][:detail], "CONFLICT"
    assert_equal({ skipped: true }, result[:remote])
  end

  def test_remote_pr_status_retries_while_mergeable_is_unknown
    responses = [
      [JSON.generate({ "number" => 7, "state" => "OPEN", "mergeable" => "UNKNOWN", "mergeStateStatus" => "UNKNOWN", "url" => "u" }), 0],
      [JSON.generate({ "number" => 7, "state" => "OPEN", "mergeable" => "UNKNOWN", "mergeStateStatus" => "UNKNOWN", "url" => "u" }), 0],
      [JSON.generate({ "number" => 7, "state" => "OPEN", "mergeable" => "MERGEABLE", "mergeStateStatus" => "CLEAN", "url" => "u" }), 0]
    ]
    gh = ->(_args) { responses.shift }
    runner = ->(cmd) { cmd.include?("status") ? ["# branch.head feature\n", 0] : ["", 1] }

    git_info = Rubik::Context::GitInfo.new(root_dir: @temp_dir, process_runner: runner, gh_runner: gh)
    FileUtils.mkdir_p(File.join(@temp_dir, ".git"))

    slept = []
    result = git_info.remote_pr_status(branch: "feature", retries: 3, backoff: 0.5, sleeper: ->(seconds) { slept << seconds })

    assert result[:available]
    assert_equal "MERGEABLE", result[:mergeable]
    assert_equal 3, result[:attempts]
    assert_equal [0.5, 1.0], slept
    refute result[:unknown]
  end

  def test_remote_pr_status_reports_unknown_after_the_bounded_retry
    gh = lambda do |_args|
      [JSON.generate({ "number" => 7, "state" => "OPEN", "mergeable" => "UNKNOWN",
                       "mergeStateStatus" => "UNKNOWN", "url" => "u" }), 0]
    end
    runner = ->(cmd) { cmd.include?("status") ? ["# branch.head feature\n", 0] : ["", 1] }

    git_info = Rubik::Context::GitInfo.new(root_dir: @temp_dir, process_runner: runner, gh_runner: gh)
    FileUtils.mkdir_p(File.join(@temp_dir, ".git"))

    result = git_info.remote_pr_status(branch: "feature", retries: 2, sleeper: ->(_seconds) {})
    assert result[:available]
    assert result[:unknown], "after the retry budget the caller still gets the honest UNKNOWN state"
    assert_equal 3, result[:attempts]
  end

  def test_remote_pr_status_degrades_when_gh_is_unavailable
    gh = ->(_args) { ["gh: command not found", 127] }
    git_info = Rubik::Context::GitInfo.new(root_dir: @temp_dir, gh_runner: gh)
    FileUtils.mkdir_p(File.join(@temp_dir, ".git"))

    result = git_info.remote_pr_status(branch: "feature")
    refute result[:available]
    assert_includes result[:reason], "gh pr view failed"
  end

  def test_default_runner_prevents_command_injection
    canary_file = File.join(@temp_dir, "canary_injected.txt")
    refute File.exist?(canary_file)

    git_info = Rubik::Context::GitInfo.new(root_dir: @temp_dir)
    # Attempt command injection via cmd string
    malicious_cmd = "status; touch #{canary_file}"
    git_info.send(:default_runner, malicious_cmd)

    # Shell should NOT have executed `touch`
    refute File.exist?(canary_file), "Command injection vulnerability! Canary file was created."
  end

  def test_default_runner_handles_array_and_string_commands
    git_info = Rubik::Context::GitInfo.new(root_dir: @temp_dir)

    out, code = git_info.send(:default_runner, ["status"])
    assert_kind_of String, out
    assert_kind_of Integer, code

    out_str, code_str = git_info.send(:default_runner, "status")
    assert_kind_of String, out_str
    assert_kind_of Integer, code_str
  end
end
