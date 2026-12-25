# frozen_string_literal: true

require "open3"
require_relative "../platform"
require_relative "../text/truncator"

begin
  require "tty/which"
rescue LoadError
  nil
end

module Rubik
  module Tools
    # ripgrep shellout for GrepSearchTool's native fast path. The module is
    # side-effect free: every spawn is call-scoped (stdin closed immediately,
    # streams closed, process reaped — killed first when the result cap cuts
    # the stream short, else rg would deadlock on a full stdout pipe) — no
    # persistent process, thread, or listener outlives a search, so no
    # dispose inverse is owed.
    #
    # Windows stdin trap (measured, Plan 52 §2.4): rg spawned with a pipe
    # stdin decides from a heuristic to search STDIN instead of "./" and
    # exits with zero results. The path argument is therefore ALWAYS explicit
    # and stdin is closed right after spawn; both are regression-tested.
    #
    # rg runs parallel: measured on a 5.000-file tree, `-j 1` triples the
    # scan time (247 → 864 ms) while pruning globs are free. Consequence:
    # when the result cap cuts the stream, WHICH subset of matches survives
    # follows rg's arrival order — the merged result is still sorted
    # (file, line) and correctly capped, and byte-identical reproducibility
    # remains available via tools.native: off.
    module NativeSearch
      BASE_FLAGS = ["--no-messages", "--no-heading", "-n", "--hidden"].freeze
      # Deliberately no --follow: ripgrep would then follow symlinked
      # DIRECTORIES too, escaping the search root or looping. Symlinked
      # FILES were indexed on purpose, so GrepSearchTool checks the index
      # and uses its Ruby path whenever one is in scope (issue #752).
      # Upper bound for the early-kill cap: an unbounded value streams every
      # match into memory before the tool's own output cap can trim it.
      MAX_RESULTS_CAP = 1000

      @mutex = Mutex.new
      @rg_path = nil

      class << self
        # Keeps the rg-side and Ruby-side file universes identical: the
        # repo's .gitignore may not prune what Rubik prunes. Lazily built
        # (Scanner may be unloaded at require time). DEFAULT_IGNORES needs
        # both glob forms — a middle-slash rg glob is root-anchored while
        # the Ruby side prunes at any depth; HARD_PRUNE_ROOTS is
        # root-anchored on both sides.
        def prune_globs
          @prune_globs ||= (
            Rubik::Context::Scanner::DEFAULT_IGNORES.flat_map do |p|
              globs = ["-g", "!#{p}"]
              globs += ["-g", "!**/#{p}"] unless p.start_with?("**/")
              globs
            end +
            Rubik::Context::Scanner::HARD_PRUNE_ROOTS.flat_map { |r| ["-g", "!/#{r}/**"] }
          ).freeze
        end

        # Resolved rg executable, or nil. RUBIK_RG_PATH beats PATH lookup
        # (blank treated as unset); memoized (reset_memoization! for tests).
        def rg_path(env: ENV)
          @mutex.synchronize do
            @rg_path ||= begin
              override = env["RUBIK_RG_PATH"]
              override.nil? || override.strip.empty? ? resolve_via_which : override
            end
          end
        end

        def available?(env: ENV)
          !rg_path(env: env).nil?
        end

        # ENV beats config; anything other than "off" (auto/on/unknown)
        # attempts the native path first.
        def enabled?(config_value, env: ENV)
          mode = env["RUBIK_NATIVE"] || config_value || "auto"
          mode.to_s.strip.downcase != "off"
        end

        # Runs rg and parses "path:line:content" rows into GrepSearchTool's
        # match hashes. Returns nil when rg could not be trusted (missing
        # binary, spawn failure, non-0/1 exit such as a regex-usage error) —
        # the caller must fall back to its Ruby path rather than render a
        # possibly-wrong result.
        #
        # The argument count is inherent to a search request: one pattern,
        # three scope knobs, a cap, and two injection hooks (env/runner for
        # test isolation). Grouping them into a bag-hash would hide the
        # contract without reducing real complexity.
        def search(pattern, root_dir:, path: ".", glob: nil, case_sensitive: false, max_results: 50, env: ENV, runner: nil)
          max_results = max_results.to_i.clamp(1, MAX_RESULTS_CAP)
          rg = rg_path(env: env)
          return nil if rg.nil? && runner.nil?

          argv = [rg, *BASE_FLAGS]
          argv << "-i" unless case_sensitive
          argv += ["-g", glob] if glob && !glob.empty?
          argv += prune_globs
          # "--" terminates options so a model-supplied path beginning with
          # "-" can never become an rg flag (e.g. --pre=...).
          argv += ["-e", pattern.to_s, "--", path]

          matches = []
          trusted = run_spawn(argv, root_dir: root_dir, runner: runner) do |raw|
            m = parse_line(raw, root_dir: root_dir)
            next false unless m

            matches << m
            next true if matches.size >= max_results

            false
          end
          trusted == true ? matches : nil
        end

        def reset_memoization!
          @mutex.synchronize { @rg_path = nil }
        end

        # "path:12:content". Every :digits: boundary is a candidate split;
        # the one with the longest prefix that is an actual file wins. A
        # filename containing ":digits:" (e.g. `x.rb:1:fake`) must not be
        # truncated at an earlier boundary, while a content line such as
        # `ts = 12:34:56` cannot win because its prefix is not a file. When no
        # prefix is a file, the first boundary is used (rg paths may be
        # virtual). Path and content are scrubbed to valid UTF-8: rg emits raw
        # bytes, and a broken-encoding file must not poison JSON payloads.
        def parse_line(raw, root_dir: nil)
          boundaries = []
          offset = 0
          while (match = raw.match(/:(\d+):/, offset))
            boundaries << [match.begin(0), match[1].to_i, match.end(0)]
            offset = match.begin(0) + 1
          end
          return nil if boundaries.empty?

          chosen = nil
          if root_dir
            # Longest prefix first: the first boundary that resolves to a real
            # file is the winner, so the common case costs one stat instead of
            # one stat per colon-digit boundary in the content.
            boundaries.reverse_each do |start_pos, line, after|
              path = scrub_utf8(raw[0...start_pos])
              next if path.include?("\0")
              next unless File.file?(File.join(root_dir, path.tr("\\", "/")))

              chosen = [path, line, after]
              break
            end
          end
          chosen ||= begin
            first = boundaries.first
            [scrub_utf8(raw[0...first[0]]), first[1], first[2]]
          end

          content = scrub_utf8(raw[chosen[2]..])
          content = Rubik::Text::Truncator.clip_line(content, 500) if content.length > 500

          {
            file: chosen[0].tr("\\", "/").sub(%r{\A\./}, ""),
            line: chosen[1],
            content: content
          }
        end

        private

        def resolve_via_which
          defined?(TTY::Which) ? TTY::Which.which("rg") : nil
        end

        # Yields each stdout line; the block's truthy return marks an early
        # cap. On cap the rg process is killed BEFORE waiter.value, else a
        # capped rg keeps filling its stdout pipe with no reader and the wait
        # would deadlock. Without a cap, rg exits 0 (matches) / 1 (no
        # matches) — trusted. Exit 2 (usage/regex error) and spawn failures
        # are untrusted → nil → caller falls back.
        def run_spawn(argv, root_dir:, runner:, &)
          if runner
            runner.call(argv, root_dir).each(&)
            return true
          end

          cap_reached = false
          Open3.popen3(*argv, chdir: root_dir, err: File::NULL) do |stdin, stdout, _stderr, waiter|
            pid_identity = Rubik::Platform.process_identity(waiter.pid)
            stdin.close
            stdout.each_line do |raw|
              cap_reached = yield raw.chomp
              break if cap_reached
            end
            begin
              Rubik::Platform.kill_tree(waiter.pid, identity: pid_identity) if cap_reached
            rescue StandardError => e
              Rubik::Log.warn(:tools, "failed to kill capped search process #{waiter.pid}: #{e.class}: #{e.message}")
            end

            status = waiter.value
            cap_reached || (status.exited? && [0, 1].include?(status.exitstatus))
          end
        rescue StandardError
          false
        end

        def scrub_utf8(str)
          str = str.dup.force_encoding(Encoding::UTF_8) if str.encoding == Encoding::ASCII_8BIT
          str.valid_encoding? ? str : str.scrub
        end
      end
    end
  end
end
