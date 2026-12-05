# frozen_string_literal: true

require_relative "../platform"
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
        "cp", "mv", "tee", "touch", "ln", "install", "rm", "mkdir", "rsync", "dd", "chmod", "chown", "git"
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
        "curl" => ["-o", "--output"],
        "wget" => ["-O", "--output-document"],
        "sort" => ["-o", "--output"],
        "unzip" => ["-d"],
        "git" => ["--separate-git-dir", "--file"]
      }.freeze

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
            raise BlockedWriteError, "Write blocked on critical path: #{path}"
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
          raise BlockedWriteError, "Write blocked: path could not be safely resolved: #{path}"
        end
        if critical_path?(resolved)
          @audit.log_audit("blocked_write", path: path.to_s, reason: "critical_path_symlink", resolved: resolved)
          raise BlockedWriteError, "Write blocked on critical path (symlink-resolved): #{path} -> #{resolved}"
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
          raise BlockedWriteError, "Adding dangerous system root as workspace is blocked: #{path} (#{expanded})"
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
      end

      # Bash strips unquoted backslashes before the kernel sees the path, so
      # `echo x > .g\it/config` creates .git/config while the raw token the
      # classifier recorded still carries the escape — decoding BEFORE
      # matching is the only way the lexical candidates see the real target
      # (issue #741). Windows keeps `\` as a real separator, both when a
      # drive letter anchors the path and platform-wide.
      def decode_path_escapes(path)
        s = path.to_s
        s = decode_ansi_c(s[2..-2]) if s.start_with?("$'") && s.end_with?("'")
        s = decode_ansi_c(s) if s.match?(/\\[xXuU0-7]/)
        return s.tr("\\", "/") if Rubik::Platform.windows? || s.match?(%r{\A[a-zA-Z]:[\\/]})

        s.delete("\\")
      end

      # Mirror of Classifier::Engine#decode_ansi_c (private there; the path
      # policy must not depend on the classifier engine): bash $'...' tokens
      # reach this policy with the wrapper stripped but \xNN / \nnn escapes
      # still in place.
      def decode_ansi_c(inner)
        inner.gsub(/\\x([0-9a-fA-F]{1,2})/) { [Regexp.last_match(1).to_i(16)].pack("C") }
             .gsub(/\\u([0-9a-fA-F]{4})/) { ansi_unicode_char(Regexp.last_match(1)) }
             .gsub(/\\U([0-9a-fA-F]{8})/) { ansi_unicode_char(Regexp.last_match(1)) }
             .gsub(/\\([0-7]{1,3})/) { [Regexp.last_match(1).to_i(8)].pack("C") }
             .gsub(/\\([\\'"abfnrtv])/) do
          case Regexp.last_match(1)
          when "a" then "\a"
          when "b" then "\b"
          when "f" then "\f"
          when "n" then "\n"
          when "r" then "\r"
          when "t" then "\t"
          when "v" then "\v"
          else Regexp.last_match(1)
          end
        end
      end

      # Bash expands \uHHHH / \UHHHHHHHH to a Unicode codepoint (UTF-8).
      # Invalid codepoints collapse to U+FFFD so they never decode to a
      # path character the kernel would accept.
      def ansi_unicode_char(hex)
        codepoint = hex.to_i(16)
        return "\uFFFD" if codepoint > 0x10FFFF || (0xD800..0xDFFF).cover?(codepoint)

        [codepoint].pack("U")
      end

      def pattern_matches?(pattern, segments)
        pattern_segments = pattern.split("/").reject(&:empty?)
        return false if pattern_segments.empty? || segments.empty?

        memo = {}
        (0...segments.size).any? { |start| match_segments?(pattern_segments, segments[start..], memo) }
      end

      # Memoized on (pattern, remaining path) so a `**` restart never
      # re-evaluates the same suffix for every starting position.
      def match_segments?(pattern_segments, path_segments, memo = {})
        key = [pattern_segments, path_segments]
        return memo[key] if memo.key?(key)

        memo[key] = match_segments_once(pattern_segments, path_segments, memo)
      end

      def match_segments_once(pattern_segments, path_segments, memo)
        return path_segments.empty? if pattern_segments.empty?

        head = pattern_segments.first
        tail = pattern_segments[1..]
        if head == "**"
          return match_segments?(tail, path_segments, memo) ||
                 (!path_segments.empty? && match_segments?(pattern_segments, path_segments[1..], memo))
        end
        return false if path_segments.empty?
        return false unless File.fnmatch?(head, path_segments.first, File::FNM_DOTMATCH | File::FNM_CASEFOLD)

        match_segments?(tail, path_segments[1..], memo)
      end

      # Values of write-target options in either `--opt=value`, `--opt value`
      # or joined short `-ovalue` form.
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

        targets = []
        argv.each_with_index do |token, i|
          names.each do |name|
            if token == name
              value = argv[i + 1]
              targets << value if value && !value.start_with?("-")
            elsif token.start_with?("#{name}=")
              targets << token.split("=", 2).last
            elsif !name.start_with?("--") && token.start_with?(name) && token.length > name.length
              targets << token[name.length..]
            end
          end
        end
        targets
      end

      def check_critical_path_writes!(ast, cmd_str)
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
          # through while naming nothing critical. Resolve each write target
          # exactly like verify_path_write! does and re-check the resolution;
          # a nil resolution (symlink loop / permission wall) fails closed.
          resolved = Rubik::Platform.resolved_path(wp, strict: true)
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
