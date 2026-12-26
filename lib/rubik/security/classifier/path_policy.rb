# frozen_string_literal: true

require_relative "../ansi_c_decoder"
require_relative "../../platform"

module Rubik
  module Security
    module Classifier
      # System-path, temp-root, home-path, token-decoding, and cd/argv
      # directory extraction policy extracted from Classifier::Engine (issue #1232).
      class PathPolicy
        SYSTEM_DIRS = [
          "/etc", "/lib", "/lib64", "/usr", "/bin", "/sbin", "/boot", "/sys",
          "/proc", "/run", "/srv", "/root", "/opt", "/var", "/dev"
        ].freeze
        SAFE_PREFIXES = [
          "/tmp", "/var/tmp", "/dev/null", "/dev/stdin", "/dev/stdout", "/dev/stderr", "/dev/fd", "/dev/tcp", "/dev/udp"
        ].freeze
        DEV_PATHS = ["/dev/null", "/dev/stdin", "/dev/stdout", "/dev/stderr", "/dev/fd/"].freeze
        # Write/read classification comes from the shared redirect predicate
        # (Parsers::BashExtractors#redirect_affects_classification), so `1>`,
        # `2>>`, `>|` and `1>|` classify exactly like their plain spellings
        # (issue #738).
        READ_OPERATORS = ["<"].freeze
        # PERF: Hoist home token array to avoid per-path array allocations in system_path? check.
        HOME_TOKENS = ["~", "~/", "$HOME", "${HOME}"].freeze
        # Shell escape/glob forms that can spell a system path while evading
        # a raw token comparison (issue #670).
        GLOB_PATH_PATTERN = /[*?\[\]]/
        PATH_SHAPED_TOKEN = %r{\A(?:/|~|\$|[a-zA-Z]:[\\/]|\.\.?/)}
        CD_WRAPPERS = ["builtin", "command", "time", "nohup"].freeze
        CD_OPTIONS = ["-L", "-P", "-e", "--"].freeze
        UNRESOLVED_CD_TARGET = "<unresolved-cd-target>"

        def initialize(root: nil)
          @root = root
        end

        def temp_path?(path)
          p = path.to_s
          temp_root?(p) || p.include?("AppData/Local/Temp") || p.include?("AppData\\Local\\Temp")
        end

        # macOS temp roots live under /var/folders (or its /private/var
        # realpath). SYSTEM_DIRS includes /var, so without this exemption a
        # relative path resolved against a temp root is misread as a system
        # path and the workspace-trust gate can never allow it.
        def temp_root?(path)
          p = path.to_s
          p == "/tmp" || p.start_with?("/tmp/") || p == "/var/tmp" || p.start_with?("/var/tmp/") ||
            p.start_with?("/var/folders/") || p.start_with?("/private/var/folders/")
        end

        def real_file_path?(path)
          p = path.to_s
          DEV_PATHS.none? { |dev| p == dev || p.start_with?(dev) }
        end

        def system_path?(path)
          p = path.to_s.strip
          return false if p.empty? || p.start_with?("-")

          p = p[1..-2] if (p.start_with?('"') && p.end_with?('"')) || (p.start_with?("'") && p.end_with?("'"))
          return false if p.empty? || p.start_with?("-")

          p = decode_path_token(p)
          return false if p.empty? || p.start_with?("-")

          # The current user's home is a system path however it is spelled —
          # ~, $HOME/... and a literal /home/<user>/... must agree (#540).
          # Checked before the temp exemption so a HOME under /tmp (test
          # harnesses, containers) cannot slip through as a "temp path".
          return true if home_path?(p)

          return false if !p.include?("..") && (temp_path?(p) || DEV_PATHS.any? { |dev| p == dev || p.start_with?(dev) })

          # Bare drive prefix without separator is NOT a drive root or system path
          return false if p =~ %r{\A[a-zA-Z]:(?![\\/])}

          return true if p =~ %r{\A/(?:\*|\.+)?/?\z}
          # Root-anchored variable expansion (/$x, /$x/*, /${x}) can expand to / or /* when empty
          return true if p =~ %r{\A/\$}
          return true if p =~ %r{\A[a-zA-Z]:[\\/](?:\*|\.+)?\z}i
          return true if HOME_TOKENS.include?(p) || p.start_with?("~/", "$HOME/", "${HOME}/")

          if p =~ %r{\A([a-zA-Z]):[/\\](.*)\z}
            parts = []
            Regexp.last_match(2).tr("\\", "/").split("/").each { |part| part == ".." ? parts.pop : (parts << part unless [".", ""].include?(part)) }
            win_norm = "#{Regexp.last_match(1).downcase}:/#{parts.join('/')}".downcase
            return false if win_norm.include?("/appdata/local/temp/") || win_norm.end_with?("/appdata/local/temp")

            if win_norm =~ %r{\A[a-z]:/(?:windows|program files|program files \(x86\)|system32)(?:/|\z)} ||
               win_norm =~ %r{\A[a-z]:/users/?(?:\*|\.+)?/?\z} ||
               win_norm =~ %r{\A[a-z]:/?(?:\*|\.+)?/?\z}
              return true
            end
          end

          expanded = safe_expand_path(p)
          norm = Rubik::Platform.normalize_path(expanded)

          return true if Rubik::Platform.dangerous_system_roots.include?(norm) || Rubik::Platform.drive_root?(expanded)

          return false if temp_root?(norm) || norm.include?("/appdata/local/temp/") || norm.include?("\\appdata\\local\\temp\\")

          return true if SYSTEM_DIRS.any? { |sys| Rubik::Platform.path_under?(norm, sys) }

          false
        end

        # Option values travel joined to their flag (`--output=/etc/x`,
        # `-o/etc/x`) and system_path? rightly rejects flag-shaped tokens,
        # so a write target attached to its option skipped the system-path
        # elevation while the separate-token spelling was blocked. Split the
        # value out so every joined spelling gets the same elevation as
        # `curl -o /etc/x` (issue #740).
        def option_value_tokens(argv)
          argv.filter_map do |t|
            if t.start_with?("--") && t.include?("=")
              t.split("=", 2)[1]
            elsif t.length > 2 && t.start_with?("-") && !t.start_with?("--")
              t[2..]
            end
          end
        end

        # Bash removes backslashes and decodes $'...' before the kernel sees
        # a path. Compare the DECODED token so `/et\c/passwd` and
        # `$'\x2fetc/passwd'` cannot masquerade as a local path (issue #670).
        def decode_path_token(token)
          s = AnsiCDecoder.decode_token(token)
          # Windows drive paths keep their backslashes: stripping them would
          # turn `C:\Windows\System32` into a non-system token.
          return s if s.match?(%r{\A[a-zA-Z]:[\\/]})

          s = s.gsub(/\\(.)/m) { Regexp.last_match(1) } if s.match?(%r{\A(?:[/~]|\$|\.\.?/)})
          s
        end

        # A glob metacharacter in a path-shaped argument can expand to a
        # system path (`/et?/passwd` -> `/etc/passwd`). The severity gate in
        # the elevation methods limits this fail-closed rule to mutating
        # commands, so read-only globs stay untouched.
        def dangerous_path_token?(token)
          t = token.to_s
          t.match?(GLOB_PATH_PATTERN) && (t.match?(PATH_SHAPED_TOKEN) || t.include?("/"))
        end

        # Prefix containment against the current user's home. HOME_TOKENS
        # covers ~/$HOME spellings; this covers the literal absolute spelling
        # that dangerous_system_roots only matched exactly (#540). Any
        # expansion/containment failure (EACCES/EPERM, malformed HOME) is
        # unprovable, so skip this elevation and let the other checks decide.
        def home_path?(path)
          p = path.to_s
          # Only absolute spellings: ~/$HOME are covered by HOME_TOKENS, and
          # expanding relative paths would flag every path under a home-rooted cwd.
          return false unless p.start_with?("/") || p.match?(%r{\A[a-zA-Z]:[\\/]})

          home = Rubik::Platform.home_dir
          return false if home.nil? || home.to_s.empty?

          home_abs = safe_expand_path(home.to_s)
          return false unless home_abs.to_s.match?(%r{\A/}) || home_abs.to_s.match?(%r{\A[a-zA-Z]:[\\/]})

          path_abs = safe_expand_path(path)
          Rubik::Platform.path_under?(Rubik::Platform.normalize_path(path_abs),
                                      Rubik::Platform.normalize_path(home_abs))
        rescue SystemStackError
          true
        rescue StandardError
          false
        end

        def safe_expand_path(path)
          File.expand_path(path, @root || Dir.pwd)
        rescue ArgumentError, TypeError
          # NUL byte / bad tilde / invalid encoding raise ArgumentError,
          # non-String without to_str raises TypeError — fall back to the
          # raw token.
          path
        end

        def extract_argv_directories(command, argv)
          return [] if command.empty? || argv.empty?

          bin = command[0]
          # `builtin cd`, `command cd`, `time cd`, `nohup cd` all change the
          # shell directory; the matcher surfaces them as wrapper + inner cd,
          # but unwrap here too so either shape is covered (issue #670).
          if CD_WRAPPERS.include?(bin) && ["cd", "pushd"].include?(argv[1])
            bin = argv[1]
            argv = argv[1..]
          end
          if ["cd", "pushd"].include?(bin)
            target = cd_target(argv)
            return target ? [target] : []
          end
          return [] if argv.size <= 1

          pos = case bin
                when "find", "ls" then argv[1..].find { |a| !a.start_with?("-") }
                when "cat", "head", "tail", "less", "more"
                  t = argv[1..].find { |a| !a.start_with?("-") && a.include?("/") }
                  File.dirname(t) if t
                when "echo", "printf"
                  argv[1..].find { |a| !a.start_with?("-") && (system_path?(a) || a.include?("/")) }
                end
          pos ? [pos] : []
        end

        # Resolve the directory a cd/pushd actually targets: skip `-L`, `-P`,
        # `-e`, `--` (and combined `-LP`), and fail closed for dynamic targets
        # whose value cannot be known statically (issue #670).
        def cd_target(argv)
          rest = (argv[1..] || []).drop_while do |t|
            CD_OPTIONS.include?(t) ||
              (t.length > 1 && t.start_with?("-") && t[1..].chars.all? { |c| "LPe".include?(c) })
          end
          target = rest.first
          return "~" if target.nil? || target.empty?
          return UNRESOLVED_CD_TARGET if target == "-" || target.match?(/[$`]/)

          target
        end
      end
    end
  end
end
