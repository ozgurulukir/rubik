# frozen_string_literal: true

require "shellwords"

module Rubik
  module Security
    # Stateless safe-probe policy, extracted from CommandGate (#1229):
    # pure predicates for recognizing read-only version/help probe commands
    # (`--version`, `-v`, `--help`, `-h`) with no shell metacharacters,
    # unbalanced quotes, or compound/nested AST structures.
    module ProbePolicy
      # Salt version/help probe'ları (Plan: safe-probe muafiyeti): a command
      # whose ONLY arguments are these flags is read-only by construction.
      SAFE_PROBE_FLAGS = ["--version", "-v", "--help", "-h"].freeze

      SHELL_METACHAR_PATTERN = /[;&|`$<>(){}\n\r]/

      module_function

      # True when the command's arguments are exclusively version/help flags
      # (e.g. `bash --version`, `node -v`, `git --help`); no other arguments.
      # Gate is the operator toggle; shape detection lives in probe_shape? so
      # blocked-error annotation can label probe-shaped commands even when the
      # exemption is disabled — otherwise the variant-(a) probe guidance would
      # be unreachable (a probe only reaches the block path when disabled).
      def safe_probe?(cmd_str, allow_safe_probes:)
        return false unless allow_safe_probes

        probe_shape?(cmd_str)
      end

      def probe_shape?(cmd_str)
        str = cmd_str.to_s
        return false if str.match?(/[\r\n]/)
        # ShellResolver passes the raw string to `sh -c`/`bash -c`, while this
        # detector tokenizes with Shellwords. Exact-flag allowlisting already
        # excludes metacharacters; keep the explicit check so a future flag
        # addition cannot reopen the gap.
        return false if str.match?(SHELL_METACHAR_PATTERN)

        tokens = shell_tokens(str)
        return false unless tokens
        return false if tokens.size < 2

        tokens[1..].all? { |t| SAFE_PROBE_FLAGS.include?(t) }
      end

      # Shellword tokenization for probe-shape detection; nil when the string
      # has none (unbalanced quotes). The caller fails closed on nil rather
      # than guessing with whitespace splitting — a quote-corrupted command
      # (rm "--version) must not shape as a read-only probe.
      def shell_tokens(str)
        Shellwords.split(str)
      rescue ArgumentError
        nil
      end

      # AST fast-path check for the safe-probe exemption: strictly single,
      # isolated command without inner commands or chains.
      def isolated_single_command?(ast)
        ast.respond_to?(:commands) && ast.commands.to_a.size == 1 &&
          ast.respond_to?(:parse_warnings) && ast.parse_warnings.to_a.empty? &&
          (!ast.commands.first.respond_to?(:inner_commands) || ast.commands.first.inner_commands.nil? || ast.commands.first.inner_commands.empty?)
      end
    end
  end
end
