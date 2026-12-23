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
    assert_nil git_info.active_branch
  end

  def test_non_branch_head_refs_return_nil_and_are_treated_as_detached
    calls = []
    gh = lambda do |args|
      calls << args
      [JSON.generate({ "mergeable" => "MERGEABLE" }), 0]
    end
    git_dir = File.join(@temp_dir, ".git")
    FileUtils.mkdir_p(git_dir)
    git_info = Rubik::Context::GitInfo.new(root_dir: @temp_dir, gh_runner: gh)

    ["ref: refs/tags/v1.0.0\n", "ref: refs/remotes/origin/main\n"].each do |ref|
      File.write(File.join(git_dir, "HEAD"), ref)
      assert_nil git_info.active_branch, "non-branch HEAD ref #{ref.strip} must return nil"
      assert git_info.send(:detached_head?), "non-branch HEAD ref #{ref.strip} must be treated as detached"
      result = git_info.remote_pr_status
      refute result[:available]
    end

    assert_empty calls, "non-branch HEAD refs must never be passed to gh pr view"
  end

  def test_remote_pr_status_rejects_option_shaped_branch_name
    calls = []
    gh = lambda do |args|
      calls << args
      [JSON.generate({ "mergeable" => "MERGEABLE" }), 0]
    end
    git_dir = File.join(@temp_dir, ".git")
    FileUtils.mkdir_p(git_dir)
    File.write(File.join(git_dir, "HEAD"), "ref: refs/heads/-evil\n")
    git_info = Rubik::Context::GitInfo.new(root_dir: @temp_dir, gh_runner: gh)

    assert_equal "-evil", git_info.active_branch
    result = git_info.remote_pr_status
    refute result[:available]
    assert_includes result[:reason], "invalid branch name"
    assert_empty calls, "option-shaped branch names must never be passed to gh pr view"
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
      when "rev-parse" then ["", 0]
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

  def test_invalid_explicit_base_is_not_reported_as_a_merge_conflict
    runner = lambda do |cmd|
      case Array(cmd).first
      when "rev-parse" then ["", 1]
      when "merge-tree" then ["merge-tree: no-such-ref - not something we can merge\n", 1]
      else ["", 99]
      end
    end
    git_info = Rubik::Context::GitInfo.new(root_dir: @temp_dir, process_runner: runner)

    result = git_info.local_merge_conflict(base_ref: "no-such-ref")

    refute result[:checked]
    refute result[:conflict]
    assert_includes result[:reason], "no-such-ref"
  end

  def test_option_shaped_base_ref_is_rejected_before_git_sees_it
    git_info = Rubik::Context::GitInfo.new(root_dir: @temp_dir)

    result = git_info.local_merge_conflict(base_ref: "--help")

    refute result[:checked]
    refute result[:conflict]
  end

  def test_clean_local_merge_reports_no_conflict
    runner = lambda do |cmd|
      case Array(cmd).first
      when "rev-parse" then ["", 0]
      when "merge-tree" then ["tree\n", 0]
      else ["", 1]
      end
    end
    git_info = Rubik::Context::GitInfo.new(root_dir: @temp_dir, process_runner: runner)

    result = git_info.local_merge_conflict(base_ref: "origin/main")

    assert result[:checked]
    refute result[:conflict]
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

  # Issue #848: the old fixture injected a stderr message into the STDOUT
  # slot, which production never produces (gh writes nothing to stdout on
  # failure) — that fake is what kept `detail` a dead field. This uses the
  # real 3-element production shape.
  def test_remote_pr_status_degrades_when_gh_is_unavailable
    gh = ->(_args) { ["", 127, "gh: command not found"] }
    git_info = Rubik::Context::GitInfo.new(root_dir: @temp_dir, gh_runner: gh)
    FileUtils.mkdir_p(File.join(@temp_dir, ".git"))

    result = git_info.remote_pr_status(branch: "feature")
    refute result[:available]
    assert_includes result[:reason], "gh pr view failed"
    assert_includes result[:detail], "command not found", "stderr must surface in detail"
    refute result[:no_pr]
    refute result[:auth_error]
  end

  def test_remote_pr_status_treats_no_pull_request_as_a_normal_state
    gh = ->(_args) { ["", 1, %(no pull requests found for branch "main")] }
    git_info = Rubik::Context::GitInfo.new(root_dir: @temp_dir, gh_runner: gh)
    FileUtils.mkdir_p(File.join(@temp_dir, ".git"))

    result = git_info.remote_pr_status(branch: "main")

    refute result[:available]
    assert result[:no_pr], "a branch without a PR is a normal state, not an outage"
    assert_equal "no pull request for branch main", result[:reason]
    refute result[:auth_error]
  end

  def test_remote_pr_status_distinguishes_auth_failures_from_missing_prs
    gh = ->(_args) { ["", 1, "gh: To get started with GitHub CLI, please run: gh auth login"] }
    git_info = Rubik::Context::GitInfo.new(root_dir: @temp_dir, gh_runner: gh)
    FileUtils.mkdir_p(File.join(@temp_dir, ".git"))

    result = git_info.remote_pr_status(branch: "feature")

    refute result[:available]
    assert result[:auth_error], "credential stderr must be classified apart from a missing PR"
    refute result[:no_pr]
    refute result[:rate_limited]
    assert_includes result[:detail], "auth login"
  end

  # Rate limiting is transient/retryable while an auth failure is terminal
  # and needs the user: sharing one flag made a model reading the payload
  # advise re-authentication on a 60-second throttle.
  def test_remote_pr_status_classifies_rate_limiting_as_rate_limited
    gh = ->(_args) { ["", 1, "secondary rate limit exceeded, retry after 60s"] }
    git_info = Rubik::Context::GitInfo.new(root_dir: @temp_dir, gh_runner: gh)
    FileUtils.mkdir_p(File.join(@temp_dir, ".git"))

    result = git_info.remote_pr_status(branch: "feature")

    assert result[:rate_limited], "a throttle is retryable, so it gets its own flag"
    refute result[:auth_error], "rate limiting is NOT a credential problem"
    refute result[:no_pr]
    assert_includes result[:reason], "rate limited"
  end

  # `/auth/` as an unanchored substring fires on `author`, `authorize`,
  # `oauth` and `authentication` — the false attribution issue #848 killed.
  def test_remote_pr_status_does_not_mistake_author_for_an_auth_failure
    gh = ->(_args) { ["", 1, "fatal: repository 'author/project' not found"] }
    git_info = Rubik::Context::GitInfo.new(root_dir: @temp_dir, gh_runner: gh)
    FileUtils.mkdir_p(File.join(@temp_dir, ".git"))

    result = git_info.remote_pr_status(branch: "feature")

    refute result[:auth_error], "`author` must not be read as a credential problem"
    refute result[:rate_limited]
    refute result[:no_pr]
    assert_includes result[:reason], "gh pr view failed (exit 1)"
  end

  # gh/git emit raw byte file paths: invalid-encoding stderr made the old
  # `err.strip` / `err.match?` raise, which escaped remote_pr_status and
  # collapsed the WHOLE git_status payload into ToolOutput.error.
  def test_remote_pr_status_survives_invalid_encoding_stderr
    invalid_utf8 = "boom: \xFF\xFE path".dup.force_encoding(Encoding::UTF_8)
    refute invalid_utf8.valid_encoding?, "fixture must be genuinely invalid UTF-8"
    gh = ->(_args) { ["", 1, invalid_utf8] }
    git_info = Rubik::Context::GitInfo.new(root_dir: @temp_dir, gh_runner: gh)
    FileUtils.mkdir_p(File.join(@temp_dir, ".git"))

    result = nil
    begin
      result = git_info.remote_pr_status(branch: "feature")
    rescue StandardError => e
      flunk "invalid-encoding stderr must degrade, not raise: #{e.class}: #{e.message}"
    end

    refute result[:available]
    refute_nil result[:reason], "the caller still gets a reason"
    refute_nil result[:detail], "the caller still gets a detail"
    assert result[:detail].valid_encoding?
  end

  # gh stderr is serialized verbatim into model-visible JSON, so it is a
  # display boundary and must honor the repo redaction convention.
  def test_remote_pr_status_redacts_credentials_in_stderr
    leaked = "https://x-access-token:ghp_ABC123DEF456@github.com/o/r.git"
    gh = ->(_args) { ["", 1, "fatal: unable to access '#{leaked}'"] }
    git_info = Rubik::Context::GitInfo.new(root_dir: @temp_dir, gh_runner: gh)
    FileUtils.mkdir_p(File.join(@temp_dir, ".git"))

    detail = git_info.remote_pr_status(branch: "feature")[:detail]

    assert_includes detail, Rubik::Security::Redactor::MASK_STRING, "a credential-shaped stderr token must be masked"
    refute_includes detail, "ghp_ABC123DEF456", "the raw token must never reach the model"
  end

  # A cut message must not look complete: truncation appends an ellipsis and
  # stays bounded by the single MAX_ERROR_DETAIL source.
  def test_remote_pr_status_bounds_and_marks_truncated_detail
    cap = Rubik::Context::GitInfo::MAX_ERROR_DETAIL
    gh = ->(_args) { ["", 1, "fatal: #{'x' * (cap * 2)}"] }
    git_info = Rubik::Context::GitInfo.new(root_dir: @temp_dir, gh_runner: gh)
    FileUtils.mkdir_p(File.join(@temp_dir, ".git"))

    detail = git_info.remote_pr_status(branch: "feature")[:detail]

    assert_equal cap + 1, detail.length, "detail must be capped at MAX_ERROR_DETAIL plus the ellipsis"
    assert detail.end_with?("…"), "a truncated stderr must be marked with an ellipsis"
  end

  # 3-element SUCCESS shape, end to end: only the runner was covered before.
  def test_remote_pr_status_reads_a_three_element_success_return
    gh = lambda do |_args|
      [JSON.generate({ "number" => 849, "state" => "OPEN", "mergeable" => "MERGEABLE",
                       "mergeStateStatus" => "CLEAN", "url" => "https://x/849" }), 0, ""]
    end
    git_info = Rubik::Context::GitInfo.new(root_dir: @temp_dir, gh_runner: gh)
    FileUtils.mkdir_p(File.join(@temp_dir, ".git"))

    result = git_info.remote_pr_status(branch: "feature")

    assert result[:available]
    assert_equal 849, result[:number]
    assert_equal "CLEAN", result[:merge_state_status]
  end

  # Whitespace-only stderr carries no diagnostic: it must read as empty
  # rather than becoming a bogus whitespace `detail`.
  def test_remote_pr_status_treats_whitespace_only_stderr_as_empty
    gh = ->(_args) { ["", 1, "  \n\t "] }
    git_info = Rubik::Context::GitInfo.new(root_dir: @temp_dir, gh_runner: gh)
    FileUtils.mkdir_p(File.join(@temp_dir, ".git"))

    result = git_info.remote_pr_status(branch: "feature")

    refute result[:available]
    assert_equal "", result[:detail]
    assert_includes result[:reason], "gh pr view failed (exit 1)"
  end

  def test_remote_pr_status_keeps_detail_for_unclassified_failures
    gh = ->(_args) { ["", 1, %(GraphQL: Could not resolve to a PullRequest with the number of 99999999.)] }
    git_info = Rubik::Context::GitInfo.new(root_dir: @temp_dir, gh_runner: gh)
    FileUtils.mkdir_p(File.join(@temp_dir, ".git"))

    result = git_info.remote_pr_status(branch: "feature")

    refute result[:available]
    assert_includes result[:reason], "gh pr view failed (exit 1)"
    assert_includes result[:detail], "Could not resolve"
    refute result[:no_pr]
    refute result[:auth_error]
  end

  # Backward compatibility: an injected gh_runner that still returns the
  # historical 2-element [out, code] shape must work, with no stderr.
  def test_remote_pr_status_accepts_a_two_element_runner_return
    gh = lambda do |_args|
      [
        JSON.generate({ "number" => 9, "state" => "OPEN", "mergeable" => "MERGEABLE",
                        "mergeStateStatus" => "CLEAN", "url" => "https://x/9" }), 0
      ]
    end
    git_info = Rubik::Context::GitInfo.new(root_dir: @temp_dir, gh_runner: gh)
    FileUtils.mkdir_p(File.join(@temp_dir, ".git"))

    result = git_info.remote_pr_status(branch: "feature")
    assert result[:available]
    assert_equal 9, result[:number]
  end

  def test_remote_pr_status_two_element_failure_shape_still_reports_detail
    gh = ->(_args) { ["gh pr view failed somehow", 1] }
    git_info = Rubik::Context::GitInfo.new(root_dir: @temp_dir, gh_runner: gh)
    FileUtils.mkdir_p(File.join(@temp_dir, ".git"))

    result = git_info.remote_pr_status(branch: "feature")

    refute result[:available]
    assert_includes result[:reason], "gh pr view failed (exit 1)"
    assert_includes result[:detail], "gh pr view failed somehow",
                    "the legacy shape keeps the out slot as the only message source"
  end

  def test_remote_pr_status_rejects_detached_head_from_the_v1_fallback
    calls = []
    gh = lambda do |args|
      calls << args
      [JSON.generate({ "mergeable" => "MERGEABLE" }), 0]
    end
    git_info = Rubik::Context::GitInfo.new(root_dir: @temp_dir, gh_runner: gh)
    FileUtils.mkdir_p(File.join(@temp_dir, ".git"))
    File.write(File.join(@temp_dir, ".git", "HEAD"), "1234567890abcdef\n")

    result = git_info.remote_pr_status(branch: "1234567")

    refute result[:available]
    assert_empty calls, "a detached HEAD must never be sent to gh pr view"
  end

  def test_remote_pr_status_caps_an_unbounded_retry_budget
    gh = ->(_args) { [JSON.generate({ "mergeable" => "UNKNOWN" }), 0] }
    git_info = Rubik::Context::GitInfo.new(root_dir: @temp_dir, gh_runner: gh)
    FileUtils.mkdir_p(File.join(@temp_dir, ".git"))

    result = git_info.remote_pr_status(branch: "feature", retries: 100_000, sleeper: ->(_seconds) {})

    assert_equal Rubik::Context::GitInfo::MAX_REMOTE_RETRIES + 1, result[:attempts]
  end

  def test_default_runners_exclude_stderr_from_parsed_output
    git_info = Rubik::Context::GitInfo.new(root_dir: @temp_dir)
    status = Struct.new(:exitstatus).new(0)
    json = JSON.generate({ "mergeable" => "MERGEABLE" })

    Open3.stub(:capture3, [json, "warning: ignored\n", status]) do
      out, code, err = git_info.send(:default_gh_runner, ["pr", "view", "feature"])
      assert_equal json, out, "stderr must never pollute the JSON stdout slot"
      assert_equal 0, code
      assert_equal "warning: ignored\n", err, "stderr travels in its own slot"
    end
    Open3.stub(:capture3, ["# branch.head feature\n", "warning: ignored\n", status]) do
      out, code = git_info.send(:default_runner, ["status", "--porcelain=v2", "--branch"])
      assert_equal "# branch.head feature\n", out
      assert_equal 0, code
    end
  end

  # The old `rescue StandardError` reported every bug as "gh missing, exit
  # 127". A genuinely unspawnable binary stays a truthful 127; anything else
  # still returns 127 (one caller branch) but names the class so `detail`
  # diagnoses instead of lying. Nothing may escape the runner.
  def test_default_gh_runner_separates_a_missing_binary_from_a_programming_error
    git_info = Rubik::Context::GitInfo.new(root_dir: @temp_dir)

    Open3.stub(:capture3, ->(*_args, **_kw) { raise Errno::ENOENT, "gh" }) do
      out, code, err = git_info.send(:default_gh_runner, ["pr", "view", "x"])
      assert_equal "", out
      assert_equal 127, code
      assert_includes err, "No such file or directory", "a missing gh keeps the plain OS message"
      refute_includes err, "gh runner raised"
    end

    Open3.stub(:capture3, ->(*_args, **_kw) { raise NoMethodError, "undefined method 'exitstatus'" }) do
      out, code, err = git_info.send(:default_gh_runner, ["pr", "view", "x"])
      assert_equal "", out
      assert_equal 127, code, "the caller keeps a single 'runner could not run' branch"
      assert_includes err, "gh runner raised NoMethodError",
                      "a programming error must be named, not disguised as a missing binary"
    end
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
