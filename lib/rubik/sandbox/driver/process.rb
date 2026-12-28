# frozen_string_literal: true

require_relative "base"
require_relative "../shell_resolver"
require_relative "../../security/guard" unless defined?(Rubik::Security::Guard)
require "open3"
require "timeout"

module Rubik
  module Sandbox
    module Driver
      class ProcessDriver < Base
        # Credential-shaped variable names stripped from the child environment.
        # Spawn semantics require an explicit nil to UNSET an inherited variable;
        # the previous `env = {}` inherited the entire host environment, and the
        # READONLY `env`/`printenv` commands could dump it into model-visible
        # output. Matching is by underscore-delimited segment (case-insensitive)
        # so SCREAMING_SNAKE names such as OPENAI_API_KEY, MY_SECRET and
        # AWS_ACCESS_KEY_ID are covered without matching words like "tokenizer".
        # NOTE: this is integrity hygiene, NOT a secret-confinement boundary —
        # the child still inherits non-credential host variables by design.
        # The credential pattern and the env construction live once in
        # Rubik::Platform.credential_free_env (issue #586); this driver is a
        # pure consumer of that shared implementation.

        def available?
          true
        end

        def run(cmd, timeout: 15, chdir: Dir.pwd, allow_network: false, verified: false) # rubocop:disable Lint/UnusedMethodArgument -- shared driver interface
          resolved = ShellResolver.resolve(cmd, preference: @options[:shell] || "auto")
          # Resolve BEFORE gating: cmd.exe and pwsh re-parse the string with
          # their own grammar, so the POSIX-grammar verdict the upstream
          # `verified:` gate produced is not authoritative for them (#742).
          verify_resolved_shell_safety!(cmd, resolved, verified: verified, chdir: chdir)
          env = child_env

          res = Rubik::Platform.popen_capture(
            env,
            *spawn_args_for(resolved, cmd, verified: verified, chdir: chdir),
            timeout: timeout,
            chdir: chdir
          )

          stderr_out = resolved[:note] ? "#{resolved[:note]}\n#{res[:stderr]}" : res[:stderr]

          finalize_result(
            res,
            stderr: stderr_out,
            extra: { shell: resolved[:shell] }
          )
        end

        private

        # Environment handed to Open3.popen3. Start from the shared sanitized
        # spawn env (bundler/Ruby runtime vars already nil'd), then explicitly
        # nil every credential-shaped variable present in the host ENV so the
        # child cannot observe or dump them. Benign variables are left out of
        # the hash entirely and therefore remain normally inheritable, which
        # keeps legitimate command execution (PATH, HOME, locale, proxies…)
        # working. See Rubik::Platform::CREDENTIAL_ENV_PATTERN for the shape
        # that is stripped.
        def child_env
          Rubik::Platform.credential_free_env
        end

        # Shell-aware re-gate (issue #742). The upstream `verified:` gate
        # (RunCommandTool) classifies the raw string with the default POSIX
        # grammar. When the resolved shell is cmd or pwsh, that verdict is not
        # authoritative: cmd.exe does not honour single quotes, and pwsh has
        # its own cmdlet vocabulary. Re-run the guard with the resolved shell
        # hint even for verified commands; cmd additionally keeps its
        # cmd.exe-specific static check (spawn_args_for). POSIX shells keep
        # the historical single upstream gate when verified.
        def verify_resolved_shell_safety!(cmd, resolved, verified:, chdir: nil)
          case resolved[:shell]
          when "cmd"
            # Non-verified cmd is fully gated by spawn_args_for -> verify_cmd_safe.
            verify_command_safety!(cmd, shell: "cmd", chdir: chdir) if verified
          when "pwsh"
            verify_command_safety!(cmd, shell: "pwsh", chdir: chdir)
          else
            verify_command_safety!(cmd, chdir: chdir) unless verified
          end
        end

        # cmd.exe parses its tail with its own quoting rules that standard
        # Windows argv quoting cannot express, so the command must reach it
        # as a bare string (Ruby's string spawn form routes exactly there).
        # bash/sh/pwsh take clean argv arrays.
        #
        # DEFENSE-IN-DEPTH (this closure, not a residual gap): the classifier
        # runs in the ProcessDriver guard (lib/rubik/security/guard) and gates
        # every spawn BEFORE this method is called, so a dangerous command
        # never reaches spawn. But the classifier in the guard classifies the
        # RAW `cmd` string with POSIX Shellwords and a nil shell. When the
        # resolved shell is "cmd" cmd.exe re-parses the tail with its own
        # grammar, so a command the classifier deemed "safe" under POSIX could
        # be re-interpreted (e.g. the cmd builtin `start http://x && evil.exe`
        # — `start` opens a URL, then `&&` chains the second program). To close
        # that split we (1) re-run the guard's classification with the cmd shell
        # hint right here, BEFORE spawning, and (2) explicitly block the cmd.exe
        # builtins and drive-letter destructive constructs that the POSIX
        # classifier can misread as safe. A POSIX-safe command that is
        # dangerous under cmd.exe is therefore rejected and never spawned.
        def spawn_args_for(resolved, cmd, verified: false, chdir: nil)
          return resolved[:argv] unless resolved[:shell] == "cmd"

          # `verified` skips the DUPLICATE full gate (approval + audit), but
          # the cmd.exe-specific static check is a different layer: the
          # upstream gate classifies with POSIX semantics, so `start calc`
          # can be approved there and still be destructive under cmd.exe.
          # Keep that check even for verified commands (#672). Non-verified
          # callers go through verify_cmd_safe, which keeps the global gate
          # ahead of the cmd-specific refinement.
          if verified
            verify_cmd_specific_safe!(cmd)
          else
            verify_cmd_safe(cmd, chdir: chdir)
          end
          [cmd]
        end

        # Guard the cmd.exe branch. Re-classifies with shell: "cmd" so the guard
        # applies cmd.exe semantics (builtins, quoting) rather than POSIX ones,
        # and explicitly blocks the builtins/drive constructs the POSIX
        # classifier can misread as safe. A command POSIX-safe but
        # cmd.exe-dangerous must NOT be spawned.
        def verify_cmd_safe(cmd, chdir: nil)
          # SAFETY ORDER (critical): the global classifier/allowlist/fatal-regex
          # check MUST run BEFORE any cmd-specific approval. verify_command_safety!
          # gates every spawn on the operator allowlist and the catastrophic
          # fallback regex, so nothing the classifier rejects can ever reach the
          # spawn path — even though the cmd-specific check below could approve
          # it. Reversing this order would let a cmd-specific construct bypass
          # the allowlist (HIGH finding). verify_cmd_specific_safe! is only a
          # late-stage refinement: it may tighten an already-approved command,
          # never authorize one the classifier rejected.
          verify_command_safety!(cmd, shell: "cmd", chdir: chdir)
          verify_cmd_specific_safe!(cmd)
          [cmd]
        end

        # cmd.exe builtins / constructs that POSIX Shellwords would treat as a
        # harmless word or redirect but cmd.exe executes with special (often
        # dangerous) meaning. Guarded behind windows? so non-Windows hosts (where
        # a cmd branch never resolves) are unaffected.
        CMD_DANGEROUS_CONSTRUCTS = [
          /(?:\A|[&|;])\s*(?:start|call|goto)\b/i, # launch / subroutine / jump builtins
          /\b(?:del|erase|rmdir)\b\s+.*[a-z]:\\/i, # drive-letter file removal
          />\s*[a-z]:\\/i # output redirect to a drive-letter path (overwrite)
        ].freeze
        private_constant :CMD_DANGEROUS_CONSTRUCTS

        # cmd.exe does not treat single quotes as quoting. A POSIX-parseable
        # `dir 'x & whoami /priv'` is ONE quoted argument to the bash
        # classifier but `dir` + `&` chain to cmd.exe, so a cmd builtin
        # allowlist entry would let the second command through. Any cmd
        # metacharacter inside a POSIX single-quoted span is a grammar
        # divergence and is rejected (#742).
        #
        # Detection is a single linear pass (toggling on quotes) rather than
        # a quote-bounded regex: the earlier `/'[^']*[&|<>^%][^']*'/` was
        # vulnerable to polynomial backtracking on hostile input
        # (CodeQL rb/polynomial-redos).
        CMD_METACHAR = /[&|<>^%]/
        private_constant :CMD_METACHAR

        def verify_cmd_specific_safe!(cmd)
          return unless Rubik::Platform.windows?

          command = cmd.to_s
          raise_dangerous(command, rule_name: "cmd_single_quote_metachar") if single_quoted_metachar?(command)
          return unless CMD_DANGEROUS_CONSTRUCTS.any? { |p| command.match?(p) }

          raise_dangerous(command, rule_name: "cmd.exe_construct")
        end

        def single_quoted_metachar?(command)
          quoted = false
          command.each_char.any? do |char|
            if char == "'"
              quoted = !quoted
              false
            else
              quoted && CMD_METACHAR.match?(char)
            end
          end
        end

        # Raise the standard BlockedWriteError used throughout the guard
        # surface for an explicitly detected dangerous construct.
        def raise_dangerous(cmd, rule_name:)
          display = Rubik::Security.display_command(cmd)
          raise Rubik::Security::BlockedWriteError.new(
            "Dangerous command execution blocked: #{display}",
            kind: :cmd_construct,
            blocked_command: display,
            rule_name: rule_name
          )
        end
      end
    end
  end
end
