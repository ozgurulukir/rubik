# frozen_string_literal: true

require "open3"
require "shellwords"
require "json"
require_relative "../security/redactor"

module Rubik
  module Context
    class GitInfo
      # Base refs probed (in order) when the caller does not name one.
      BASE_REF_CANDIDATES = ["origin/HEAD", "origin/main", "origin/master", "main", "master"].freeze
      MAX_REMOTE_RETRIES = 8
      # `gh` writes NOTHING to stdout when it fails: every diagnostic goes to
      # stderr. These patterns classify the stderr text so the six distinct
      # causes behind `exit 1` stay distinguishable (issue #848).
      # AUTH_PATTERN is WORD-BOUNDED on purpose: a bare `/auth/` substring
      # fires on `author`, `authorize`, `oauth` and `authentication`, so a
      # genuine failure mentioning `Repository 'author/x'` was misreported as
      # a credential problem — the exact false attribution #848 set out to
      # kill. Rate limiting moved to its own pattern below: it is transient
      # and retryable, while an auth failure is terminal and needs the user
      # (issue #848 review).
      NO_PR_PATTERN = /no pull requests? found/i
      HEAD_BRANCH_PREFIX = "ref: refs/heads/"
      AUTH_PATTERN = /\b(?:auth|login)\b|not logged in|gh auth login/i
      RATE_LIMIT_PATTERN = /rate limit|secondary rate|abuse detection/i
      MAX_ERROR_DETAIL = 200

      attr_reader :root_dir

      def initialize(root_dir: Dir.pwd, process_runner: nil, gh_runner: nil)
        @root_dir = File.expand_path(root_dir)
        @process_runner = process_runner || method(:default_runner)
        @gh_runner = gh_runner || method(:default_gh_runner)
      end

      def git_repo?
        !git_dir.nil?
      end

      def active_branch
        dir = git_dir
        return nil unless dir

        head_file = File.join(dir, "HEAD")
        return nil unless File.exist?(head_file)

        content = Rubik::Platform.read_text(head_file).strip
        return nil if content.empty?

        content.start_with?(HEAD_BRANCH_PREFIX) ? content.delete_prefix(HEAD_BRANCH_PREFIX) : nil
      rescue SystemCallError, ArgumentError
        # ArgumentError: expand_path over hostile .git-file content (NUL, bad tilde)
        nil
      end

      # Branch/dirty/ahead-behind surface. Porcelain v2 supplies upstream and
      # ahead/behind in the same call; older git falls back to v1 with the
      # counts reported as unknown.
      def status
        return { git: false } unless git_repo?

        out, code = run_git(["status", "--porcelain=v2", "--branch"])
        return legacy_status unless code.zero?

        parse_status_v2(out)
      end

      # One-call merge-readiness surface (issue #724): status + local
      # merge-tree probe + remote PR mergeability.
      def merge_readiness(base_ref: nil, include_remote: true, remote_retries: 4, remote_backoff: 0.5, sleeper: nil)
        base = status
        return base unless base[:git]

        base.merge(
          local_merge: local_merge_conflict(base_ref: base_ref),
          remote: if include_remote
                    remote_pr_status(branch: base[:branch], retries: remote_retries,
                                     backoff: remote_backoff, sleeper: sleeper)
                  else
                    { skipped: true }
                  end
        )
      end

      # Non-mutating conflict probe (merge-tree --write-tree only writes
      # unreferenced, GC-able objects). Exit 1 means conflicts.
      def local_merge_conflict(base_ref: nil)
        base = base_ref.to_s.strip
        explicit = !base.empty?
        base = default_base_ref if base.empty?
        return { checked: false, reason: "no base ref (pass base: or create origin/main)" } if base.nil?
        # A bad explicit ref exits 1 from merge-tree — the same code as a real
        # conflict. Validate it first so we never fabricate a conflict.
        return { checked: false, reason: "invalid base ref: #{base}", base: base } if base.start_with?("-")
        return { checked: false, reason: "base ref not found: #{base}", base: base } if explicit && !ref_exists?(base)

        out, code = run_git(["merge-tree", "--write-tree", "--", base, "HEAD"])
        case code
        when 0 then { checked: true, conflict: false, base: base }
        when 1 then { checked: true, conflict: true, base: base, detail: out.to_s.lines.first(20).join.strip }
        else { checked: false, reason: "merge-tree failed (exit #{code})", base: base }
        end
      end

      # Remote PR mergeability via gh. GitHub may report UNKNOWN while it
      # recomputes after a push; re-check a bounded number of times rather
      # than asking the caller to reproduce the wait in prose.
      def remote_pr_status(branch: active_branch, retries: 4, backoff: 0.5, sleeper: nil)
        return { available: false, reason: "not a git repository" } unless git_repo?

        branch_name = branch.to_s.strip
        return { available: false, reason: "detached HEAD (no branch to look up)" } if branch_name.empty? || branch_name.start_with?("(") || detached_head?
        return { available: false, reason: "invalid branch name: #{branch_name}" } if branch_name.start_with?("-")

        # Cap the budget here as well as in the tool: a direct caller can pass
        # an arbitrary retries value and otherwise spawn unbounded gh calls.
        retries = retries.to_i.clamp(0, MAX_REMOTE_RETRIES)
        wait = sleeper || ->(seconds) { sleep(seconds) }
        attempt = 0
        loop do
          out, code, err = gh_result(run_gh(["pr", "view", branch_name, "--json", "number,state,mergeable,mergeStateStatus,url"]))
          return gh_failure(out, err, code, branch_name) unless code.zero?

          data = parse_json_object(out)
          return { available: false, reason: "gh returned unparseable JSON" } unless data

          mergeable = data["mergeable"].to_s
          if mergeable.casecmp?("UNKNOWN") && attempt < retries.to_i
            attempt += 1
            # Linear (attempt-scaled) wait is intentional: gh's mergeable
            # UNKNOWN is a re-poll of an in-flight GitHub computation, not a
            # transport failure, so the shared exponential transport backoff
            # (Rubik::LLM::Backoff) does not apply here.
            wait.call(backoff.to_f * attempt)
            next
          end

          return {
            available: true, number: data["number"], state: data["state"], mergeable: mergeable,
            merge_state_status: data["mergeStateStatus"], url: data["url"],
            attempts: attempt + 1, unknown: mergeable.casecmp?("UNKNOWN")
          }
        end
      end

      private

      def parse_status_v2(out)
        branch = upstream = nil
        ahead = behind = nil
        dirty = false

        out.each_line do |line|
          case line
          when /\A# branch\.head (.+?)\s*\z/ then branch = Regexp.last_match(1)
          when /\A# branch\.upstream (.+?)\s*\z/ then upstream = Regexp.last_match(1)
          when /\A# branch\.ab \+(\d+) -(\d+)\s*\z/
            ahead = Regexp.last_match(1).to_i
            behind = Regexp.last_match(2).to_i
          when /\A# / then next
          else dirty = true unless line.strip.empty?
          end
        end

        { git: true, branch: branch || active_branch, dirty: dirty, upstream: upstream, ahead: ahead, behind: behind }
      end

      def legacy_status
        out, code = run_git(["status", "--porcelain"])
        return { git: false } unless code.zero?

        { git: true, branch: active_branch, dirty: !out.strip.empty?, upstream: nil, ahead: nil, behind: nil }
      end

      def default_base_ref
        BASE_REF_CANDIDATES.find { |ref| ref_exists?(ref) }
      end

      def ref_exists?(ref)
        _out, code = run_git(["rev-parse", "--verify", "--quiet", "#{ref}^{commit}"])
        code.zero?
      end

      def parse_json_object(text)
        parsed = JSON.parse(text.to_s)
        parsed.is_a?(Hash) ? parsed : nil
      rescue JSON::ParserError
        nil
      end

      # Porcelain v2 reports detached HEAD as "(detached)", but the v1 fallback
      # exposes a raw OID in active_branch. Read HEAD directly so both shapes
      # are rejected before being passed to `gh pr view`.
      def detached_head?
        dir = git_dir
        return false unless dir

        head_file = File.join(dir, "HEAD")
        return false unless File.exist?(head_file)

        !Rubik::Platform.read_text(head_file).strip.start_with?(HEAD_BRANCH_PREFIX)
      rescue SystemCallError, ArgumentError
        false
      end

      # The .git entry can be a directory (normal clone) or a FILE holding
      # "gitdir: <path>" (linked worktree / submodule). Returns the directory
      # that owns HEAD either way, or nil when the root is not a checkout.
      def git_dir
        dot_git = File.join(@root_dir, ".git")
        if File.directory?(dot_git)
          dot_git
        elsif File.file?(dot_git)
          target = Rubik::Platform.read_text(dot_git).strip.delete_prefix("gitdir:").strip
          File.expand_path(target, @root_dir) unless target.empty?
        end
      rescue SystemCallError, ArgumentError
        nil
      end

      def default_runner(cmd)
        args = cmd.is_a?(Array) ? cmd : Shellwords.split(cmd.to_s)
        out, _err, status = Open3.capture3("git", "-C", @root_dir, *args)
        [out, status.exitstatus || 1]
      rescue StandardError
        ["", 1]
      end

      # Returns [stdout, exit_code, stderr]. stderr is part of the contract
      # because it is the ONLY channel gh uses for failure diagnostics.
      def default_gh_runner(args)
        out, err, status = Open3.capture3("gh", *args, chdir: @root_dir)
        [out.to_s, status.exitstatus || 1, err.to_s]
      rescue SystemCallError => e
        # Errno::ENOENT and friends: gh genuinely could not be spawned, so
        # exit 127 ("command not found") is the truth here.
        ["", 127, e.message]
      rescue StandardError => e
        # Any other failure (incl. NoMethodError/TypeError from a bad status
        # object) is a BUG, not a missing binary: name the class so the
        # detail field is diagnostic instead of claiming exit 127. Exit code
        # stays 127 so callers keep one "runner could not run" branch, and
        # the exception never escapes the runner.
        ["", 127, "gh runner raised #{e.class}: #{e.message}"]
      end

      # A caller-injected gh_runner may still return the historical 2-element
      # shape ([out, code]); absent slots simply read as ""/0 rather than
      # blowing up on nil downstream.
      def gh_result(result)
        out, code, err = Array(result)
        [out.to_s, code.to_i, err.to_s]
      end

      # Coerce stderr to VALID UTF-8 before any regex match. gh/git emit raw
      # byte file paths, and `String#match?`/`#strip` raise ArgumentError /
      # Encoding::CompatibilityError on invalid-encoding text — raising here
      # escapes remote_pr_status and merge_readiness and collapses the whole
      # git_status payload into ToolOutput.error (git.rb #execute).
      def gh_stderr_text(err)
        text = err.to_s
        return text if text.valid_encoding?

        text.dup.force_encoding(Encoding::UTF_8).scrub
      end

      # gh stderr is serialized verbatim into model-visible JSON, so it is a
      # display boundary: redact BEFORE truncating — a token cut at the 200
      # char boundary would no longer match a credential pattern and would
      # leak its visible prefix verbatim.
      def error_detail(text)
        cleaned = Rubik::Security::Redactor.redact(gh_stderr_text(text).strip)
        return cleaned if cleaned.length <= MAX_ERROR_DETAIL

        "#{cleaned[0, MAX_ERROR_DETAIL]}…"
      end

      # Map one non-zero gh exit onto the failure shape. "No PR yet" is a
      # NORMAL state on a branch nobody has opened a PR for (main included),
      # so it is reported as such instead of as an outage — and the real
      # stderr now backs `detail` for everything else.
      def gh_failure(out, err, code, branch_name)
        stderr = gh_stderr_text(err)
        detail = error_detail(stderr)
        # Applied unconditionally whenever the scrubbed stderr has no
        # non-whitespace content: a legacy 2-element runner shape may carry
        # the message in the stdout slot. In the 3-element production shape
        # stdout is empty on failure, so this never fires there.
        detail = error_detail(out) if detail.empty?
        if stderr.match?(NO_PR_PATTERN)
          { available: false, no_pr: true, reason: "no pull request for branch #{branch_name}", detail: detail }
        elsif stderr.match?(RATE_LIMIT_PATTERN)
          # Transient/throttle: retry later. Deliberately NOT auth_error — a
          # model reading this must not advise re-authentication on a 60s
          # throttle.
          { available: false, rate_limited: true, reason: "gh rate limited (exit #{code})", detail: detail }
        elsif stderr.match?(AUTH_PATTERN)
          { available: false, auth_error: true, reason: "gh authentication error (exit #{code})", detail: detail }
        else
          { available: false, reason: "gh pr view failed (exit #{code})", detail: detail }
        end
      end

      def run_git(cmd)
        @process_runner.call(cmd)
      end

      def run_gh(args)
        @gh_runner.call(args)
      end
    end
  end
end
