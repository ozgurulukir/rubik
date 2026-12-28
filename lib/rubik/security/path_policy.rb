# frozen_string_literal: true

require_relative "../platform"
require_relative "ansi_c_decoder"
require_relative "errors"

module Rubik
  module Security
    # Critical-path write policy, split out of Guard (#403): the default
    # critical patterns, the path-write verifier, the workspace-root
    # verifier, and the command write-target walk. Receives the shared
    # AuditLog instance — every block decision is audit-logged there.
    class PathPolicy
      DEFAULT_CRITICAL_PATTERNS = [
        ".git/**",
        ".rubik/**",
        "**/.rubik/**",
        ".env*",
        "secrets.*",
        "*.pem",
        "*.key",
        "id_rsa*",
        "id_ed25519*",
        "id_ecdsa*",
        ".aws/**",
        ".netrc"
      ].freeze

      # Commands whose positional arguments name write targets (issue #671).
      WRITE_COMMANDS = [
        "cp", "mv", "tee", "touch", "ln", "install", "rm", "mkdir", "rsync", "dd", "chmod", "chown", "git",
        "scp", "zip", "kubectl", "docker", "gunzip"
      ].freeze

      # git positionals are write targets only for subcommands that create or
      # replace files. Read-only subcommands take pathspecs (`git status .git`,
      # `git log --oneline .git/config`) that must stay allowed.
      GIT_WRITE_SUBCOMMANDS = ["clone", "init", "worktree"].freeze

      # Options whose VALUES are write targets. Positionals cover the common
      # case; these cover `-o`, `-t`, `-C`, `--target-directory`, etc.
      WRITE_TARGET_OPTIONS = {
        "cp" => ["-t", "--target-directory"],
        "mv" => ["-t", "--target-directory"],
        "tar" => ["-C", "--directory", "-f", "--file"],
        "curl" => ["-o", "--output", "--output-dir"],
        "wget" => ["-O", "--output-document"],
        "sort" => ["-o", "--output"],
        "unzip" => ["-d"],
        "zip" => ["-b", "--temp-path"],
        "scp" => ["-F", "-o"],
        "kubectl" => ["-f", "--filename", "-o", "--output"],
        "docker" => ["-o", "--output", "--config"],
        "git" => ["--separate-git-dir", "--file", "--output"]
      }.freeze

      # Precomputed per-letter patterns for attached short-option values
      # (e.g. `tar -czf.git/config`), avoiding dynamic Regexp compilation
      # inside option_write_targets loops.
      SHORT_ATTACHED_PATTERNS = (("a".."z").to_a + ("A".."Z").to_a).to_h do |letter|
        [letter, /\A-[a-zA-Z]*?#{letter}(.+)\z/]
      end.freeze
      SHORT_CLUSTER_PATTERN = /\A-[a-zA-Z]+\z/

      def initialize(audit:, custom_patterns: [])
        @critical_patterns = (DEFAULT_CRITICAL_PATTERNS + custom_patterns).uniq
        @audit = audit
      end

      def verify_path_write!(path)
        return true if path.nil? || path.to_s.strip.empty?

        raw = Rubik::Platform.normalize_path_raw(path.to_s)
        expanded = Rubik::Platform.normalize_path_raw(File.expand_path(path.to_s))

        # Check raw relative path, expanded path, and relative-from-pwd
        candidates = [raw, expanded]
        begin
          pwd_raw = Rubik::Platform.normalize_path_raw(Dir.pwd)
          candidates << expanded.delete_prefix("#{pwd_raw}/") if expanded.start_with?("#{pwd_raw}/")
        rescue SystemCallError, ArgumentError
          nil
        end

        candidates.uniq.each do |c|
          if critical_path?(c)
            @audit.log_audit("blocked_write", path: path.to_s, reason: "critical_path")
            raise BlockedWriteError.new("Write blocked on critical path: #{path}", kind: :critical_path_write)
          end
        end

        # Symlink re-check (fail-closed): the lexical candidates above cannot
        # see `foo -> .git/config`. Resolve the deepest EXISTING ancestor and
        # re-check; a missing tail is reattached lexically so ordinary
        # new-file writes resolve to their lexical equivalent. A nil here
        # means containment is unprovable (symlink loop / permission wall).
        resolved = Rubik::Platform.resolved_path(path.to_s, strict: true)
        if resolved.nil?
          @audit.log_audit("blocked_write", path: path.to_s, reason: "path_resolution_failed")
          raise BlockedWriteError.new("Write blocked: path could not be safely resolved: #{path}", kind: :critical_path_write)
        end
        if critical_path?(resolved)
          @audit.log_audit("blocked_write", path: path.to_s, reason: "critical_path_symlink", resolved: resolved)
          raise BlockedWriteError.new("Write blocked on critical path (symlink-resolved): #{path} -> #{resolved}", kind: :critical_path_write)
        end
        true
      end

      def verify_root_safety!(path)
        return true if path.nil? || path.to_s.strip.empty?

        expanded = File.expand_path(path.to_s)
        normalized = Rubik::Platform.normalize_path(expanded)
        dangerous_roots = Rubik::Platform.dangerous_system_roots

        if dangerous_roots.include?(normalized) ||
           Rubik::Platform.drive_root?(expanded) ||
           Rubik::Platform.path_equal?(expanded, Rubik::Platform.home_dir)
          @audit.log_audit("blocked_root_addition", path: expanded, reason: "dangerous_system_root")
          raise BlockedWriteError.new("Adding dangerous system root as workspace is blocked: #{path} (#{expanded})", kind: :dangerous_system_root)
        end
        true
      end

      # Segment-wise matching: File.fnmatch?'s `**` does not cross `/`
      # without FNM_PATHNAME's cooperation at the tail, so `.git/**` only
      # ever protected one level. `**` here means zero or more whole path
      # segments, and every pattern matches at any depth (the old `**/`
      # prefix behaviour). A de-globbed candidate closes `.en?v`-style
      # metacharacter evasions without trying to predict shell expansion.
      # Matching is case-insensitive (FNM_CASEFOLD): on case-insensitive
      # filesystems `.GIT/config` IS `.git/config` (issue #741).
      def critical_path?(path)
        # Linear strip (no regex on attacker-controlled input): CodeQL flagged
        # `/+\z` as a polynomial-time match on strings with many slashes.
        norm = decode_path_escapes(path.to_s).delete_prefix("./")
        norm = norm[0...-1] while norm.end_with?("/")
        norm = norm.strip
        return false if norm.empty?

        [norm, norm.gsub(/[*?\[\]\\]/, "")].uniq.any? do |candidate|
          segments = candidate.split("/").reject(&:empty?)
          @critical_patterns.any? { |pattern| pattern_matches?(pattern.to_s.tr("\\", "/"), segments) }
        end
      rescue SystemStackError
        true
      end

      # Bash strips unquoted backslashes before the kernel sees the path, so
      # `echo x > .g\it/config` creates .git/config while the raw token the
      # classifier recorded still carries the escape — decoding BEFORE
      # matching is the only way the lexical candidates see the real target
      # (issue #741). Windows keeps `\` as a real separator, both when a
      # drive letter anchors the path and platform-wide.
      def decode_path_escapes(path)
        s = AnsiCDecoder.decode_token(path)
        return s.tr("\\", "/") if Rubik::Platform.windows? || s.match?(%r{\A[a-zA-Z]:[\\/]})

        s.delete("\\")
      end

      def pattern_matches?(pattern, segments)
        pattern_segments = pattern.split("/").reject(&:empty?)
        return false if pattern_segments.empty? || segments.empty?

        match_starts(pattern_segments, segments)[0...segments.length].any?
      end

      # Iterative dynamic programming with integer indices: a single pass over
      # the pattern computes every start index in O(p*n) with no recursion
      # (no SystemStackError and no O(p*n^2) per-start-index rescanning).
      def match_segments?(pattern_segments, path_segments, _memo = nil, start_idx: 0)
        match_starts(pattern_segments, path_segments)[start_idx] || false
      end

      def match_starts(pattern_segments, path_segments)
        s_len = path_segments.length
        dp = Array.new(s_len + 1, false)
        dp[s_len] = true

        pattern_segments.reverse_each do |pat|
          next_dp = Array.new(s_len + 1, false)
          if pat == "**"
            next_dp[s_len] = dp[s_len]
            (s_len - 1).downto(0) do |j|
              next_dp[j] = dp[j] || next_dp[j + 1]
            end
          else
            (s_len - 1).downto(0) do |j|
              next_dp[j] = dp[j + 1] && File.fnmatch?(pat, path_segments[j], File::FNM_DOTMATCH | File::FNM_CASEFOLD)
            end
          end
          dp = next_dp
        end
        dp
      end

      # Values of write-target options in either `--opt=value`, `--opt value`
      # or joined short `-ovalue` form, including bundled short clusters with
      # an attached value (`tar -czf.git/config`, `tar -cf$'\x2e'git/config`).
      def option_write_targets(cmd_name, argv)
        names = WRITE_TARGET_OPTIONS[cmd_name] || []
        # `-f` means "force" for most git subcommands but "--file" for config;
        # add the short form only there to avoid blocking `git log -f .git`.
        names += ["-f"] if cmd_name == "git" && argv[1].to_s == "config"
        # `git apply --directory=X` extracts a patch into X and
        # `git checkout-index --prefix=X` synthesizes files under X — both
        # plant executable content into a chosen tree, so gate the value
        # like every other write-target option (issue #741).
        names += ["--directory"] if cmd_name == "git" && argv[1].to_s == "apply"
        names += ["--prefix"] if cmd_name == "git" && argv[1].to_s == "checkout-index"
        return [] if names.empty?

        # Bash decodes `$'...'` before exec; tree-sitter strips the wrapper but
        # leaves escapes in argv. Decode tokens for option recognition while
        # keeping raw tokens as targets so `critical_path?` decodes once.
        decoded_argv = argv.map { |token| AnsiCDecoder.decode_token(token) }
        targets = []
        decoded_argv.each_with_index do |token, i|
          raw = argv[i].to_s
          names.each do |name|
            if token == name
              value = argv[i + 1]
              targets << value if value && !value.start_with?("-")
            elsif token.start_with?("#{name}=")
              targets << (raw.start_with?("#{name}=") ? raw.split("=", 2).last : token.split("=", 2).last)
            elsif !name.start_with?("--") && name.length == 2
              letter = name[1]
              attached_pattern = SHORT_ATTACHED_PATTERNS[letter] || /\A-[a-zA-Z]*?#{Regexp.escape(letter)}(.+)\z/
              if (attached = token.match(attached_pattern))
                targets << (raw.match(attached_pattern)&.[](1) || attached[1])
              elsif token.match?(SHORT_CLUSTER_PATTERN) && token.end_with?(letter)
                value = argv[i + 1]
                targets << value if value && !value.start_with?("-")
              end
            end
          end
        end
        targets
      end

      def check_critical_path_writes!(ast, cmd_str, root_dir: nil, chdir: nil)
        ast_commands = ast.respond_to?(:commands) ? ast.commands.to_a : []
        write_targets = ast_commands.flat_map do |c|
          targets = Array(c.respond_to?(:write_paths) ? c.write_paths : nil)
          command_parts = c.respond_to?(:command) ? c.command.to_a : []
          cmd_name = command_parts.first.to_s
          if WRITE_COMMANDS.include?(cmd_name) || WRITE_TARGET_OPTIONS.key?(cmd_name)
            subcommand = command_parts[1].to_s
            positional_targets = WRITE_COMMANDS.include?(cmd_name) &&
                                 (cmd_name != "git" || GIT_WRITE_SUBCOMMANDS.include?(subcommand))
            targets.concat(c.positionals.to_a) if positional_targets && c.respond_to?(:positionals)
            targets.concat(Array(c.directories)) if c.respond_to?(:directories)
            argv = c.respond_to?(:argv) ? c.argv.to_a : []
            targets.concat(option_write_targets(cmd_name, argv))
          end
          targets
        end
        write_targets = write_targets.compact.reject { |t| t.to_s.empty? }

        write_targets.concat(ast.write_paths.to_a) if ast.respond_to?(:write_paths)

        write_targets.uniq.each do |wp|
          if critical_path?(wp)
            @audit.log_audit("blocked_command", command: cmd_str, reason: "critical_path_write", path: wp)
            display = Rubik::Security.display_command(cmd_str)
            raise BlockedWriteError.new(
              "Command write to critical path blocked: #{wp} in `#{display}`",
              kind: :critical_path_write,
              blocked_command: display,
              path: wp
            )
          end

          # Symlink re-check (fail-closed, issue #590): the lexical test above
          # cannot see `evil -> .git/config`, so `echo x > evil` would sail
          # through while naming nothing critical. A relative chdir may be
          # anchored at root_dir by the Runner or at Dir.pwd by direct spawn
          # (Open3.popen3), so check both bases to close the gap between the
          # gate and the actual working directory; a nil resolution (symlink
          # loop / permission wall / invalid path) fails closed.
          bases = if !chdir
                    [root_dir || Dir.pwd]
                  elsif File.absolute_path?(chdir.to_s)
                    [File.expand_path(chdir.to_s)]
                  else
                    [File.expand_path(chdir.to_s, root_dir || Dir.pwd), File.expand_path(chdir.to_s, Dir.pwd)].uniq
                  end
          bases.each do |base|
            resolved = begin
              Rubik::Platform.resolved_path(File.expand_path(wp.to_s, base), strict: true)
            rescue ArgumentError
              nil
            end
            if resolved.nil?
              @audit.log_audit("blocked_command", command: cmd_str, reason: "path_resolution_failed", path: wp)
              display = Rubik::Security.display_command(cmd_str)
              raise BlockedWriteError.new(
                "Command write blocked: path could not be safely resolved: #{wp} in `#{display}`",
                kind: :critical_path_write,
                blocked_command: display,
                path: wp
              )
            end
            next unless critical_path?(resolved)

            @audit.log_audit("blocked_command", command: cmd_str, reason: "critical_path_write_symlink", path: wp, resolved: resolved)
            display = Rubik::Security.display_command(cmd_str)
            raise BlockedWriteError.new(
              "Command write to critical path blocked (symlink-resolved): #{wp} -> #{resolved} in `#{display}`",
              kind: :critical_path_write,
              blocked_command: display,
              path: wp
            )
          end
        end
      end
    end
  end
end
