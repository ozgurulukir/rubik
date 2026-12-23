# frozen_string_literal: true

require "shellwords"
require_relative "../log"
require_relative "allowlist"
require_relative "approval_broker"
require_relative "classifier"
require_relative "errors"
require_relative "segment_report"

module Rubik
  module Security
    # The shell-command gate, split out of Guard (#403): verdicts on shell
    # command strings — classifier orchestration, the safe-probe exemption,
    # workspace-trust recognition, interactive operator approval, the
    # un-bypassable catastrophic fallback regex, and the blocked-segment
    # guidance evidence. Owns the live-reconfigurable probe/root/shell
    # state; allowlist verdicts delegate to the injected Allowlist,
    # critical-path writes to the injected PathPolicy, and security-significant
    # decisions are audit-logged through the injected AuditLog (allow paths
    # are intentionally unlogged — see SECURITY.md "Known limits").
    class CommandGate
      # Pipe-to-interpreter (the curl|bash RCE shape). This pattern lives in
      # the UN-BYPASSABLE fallback gate: verify_command_fallback_regex! runs
      # even on allowlisted and safe-probe commands, so anything it matches
      # cannot be allowlisted away — keep any widening surgical. Matches
      # across newlines (`/m`) and covers flag-bearing intermediary forms
      # such as `sudo -u root bash`, `env FOO=bar sh`, or `nice -n 10 sh`.
      # Word boundaries on both ends also stop substring matches like
      # "mycurl ... | sh" or "| shadowtool".
      PIPE_TO_INTERPRETER_PATTERN = /
        \b(?:curl|wget)\b.*\|\s*
        (?:
          (?:sudo|doas|env|nohup|nice|stdbuf|xargs)\s+
          (?:
            (?:-[ugChprtUILdEasSinoe]
              |--(?:user|group|host|prompt|role|type|other-user|unset|chdir|split-string|
                    adjustment|input|output|error|max-args|max-procs|delimiter|arg-file)
            )\s+[^\s|;&]+\s+
            |-[a-zA-Z0-9_-]+(?:=[^\s|;&]*)?\s+
            |[A-Za-z_]\w*=[^\s|;&]*\s+
          )*
        )*
        (?:bash|zsh|dash|ksh|fish|sh|pwsh|python\d?|ruby|perl|node|php|lua)\b
      /xim

      DANGEROUS_COMMAND_PATTERNS = [
        Regexp.new(
          'rm\s+(?:-[a-z0-9-]+\s+)*(?:-[a-z0-9]*r[a-z0-9]*f[a-z0-9]*|-[a-z0-9]*f[a-z0-9]*r[a-z0-9]*|' \
          '(?:(?:-[a-z0-9]*r[a-z0-9]*|--recursive)\s+(?:-[a-z0-9]*f[a-z0-9]*|--force))|' \
          '(?:(?:-[a-z0-9]*f[a-z0-9]*|--force)\s+(?:-[a-z0-9]*r[a-z0-9]*|--recursive)))' \
          '\s+(?:-[a-z0-9-]+\s+)*(?:--\s+)?/(?:\*|\.+(?![a-zA-Z0-9_-])|(?![a-zA-Z0-9_.-]))',
          Regexp::IGNORECASE
        ),
        PIPE_TO_INTERPRETER_PATTERN,
        /:\(\)\{\s*:\|:&\s*\};:/, # fork bomb
        %r{\bdd\s+.*(?:if=|of=/dev/)}i,
        /(?:^|[;&|\n]\s*)(?:sudo\s+|doas\s+|env\s+|nohup\s+|nice\s+)*mkfs(?:\.\w+)?\b/i,
        # Word-shaped catastrophic commands must sit at a command position
        # (start of the expression or just after a shell operator). Matching
        # them anywhere in the raw string blocked harmless prose such as
        # `echo shutdown` or `git commit -m "fix reboot handler"` with no way
        # to allowlist it. Wrappers stay covered (issue #670).
        /(?:^|[;&|\n]\s*)(?:sudo\s+|doas\s+|env\s+|nohup\s+|nice\s+)*(?:shutdown|reboot|poweroff|halt)\b(?:\s+.*)?/i,
        /\b(?:Format-Volume|Clear-Disk|Initialize-Disk|Remove-Partition|Stop-Computer|Restart-Computer)\b/i,
        /\bdiskpart\b/i,
        /\brm\s+.*--no-preserve-root/i,
        %r{del\s+.*/s.*[a-z]:\\}i,
        %r{erase\s+.*/s.*[a-z]:\\}i,
        %r{rmdir\s+.*/s.*[a-z]:\\}i,
        %r{rd\s+.*/s.*[a-z]:\\}i,
        /(?:^|[;&|\n]\s*)(?:sudo\s+|doas\s+|env\s+|nohup\s+|nice\s+)*format\s+[a-z]:/i,
        /Remove-Item\s+.*-Recurse.*[a-z]:\\/i,
        /%0\|%0/
      ].freeze

      # Salt version/help probe'ları (Plan: safe-probe muafiyeti): a command
      # whose ONLY arguments are these flags is read-only by construction.
      SAFE_PROBE_FLAGS = ["--version", "-v", "--help", "-h"].freeze

      SHELL_METACHAR_PATTERN = /[;&|`$<>(){}\n\r]/

      attr_accessor :shell, :root_dir
      attr_reader :approval_broker

      # Issue #860: single-slot, in-memory recall of the most recently
      # blocked command capability (normalized), written ONLY by
      # record_last_blocked_capability! beside the block raise sites so the
      # store cannot drift from the denial payload. Never persisted, never
      # surfaced to the agent — the bare `!broker allow` operator shortcut
      # reads it purely as a typing shortcut through the Guard facade.
      # Issue #1002: the originating phase and broker_eligible flag ride
      # alongside so the shortcut can refuse a broker-ineligible denial.
      attr_reader :last_blocked_capability, :last_blocked_phase, :last_blocked_broker_eligible

      def clear_last_blocked_capability!
        @last_blocked_capability = nil
        @last_blocked_phase = nil
        @last_blocked_broker_eligible = nil
      end

      def initialize(allowlist:, audit:, path_policy:, allow_safe_probes: true,
                     root_dir: nil, shell: nil, approval_mode: "deny", auto_approve: [],
                     approval_broker: nil)
        @allowlist = allowlist
        @audit = audit
        @path_policy = path_policy
        @allow_safe_probes = allow_safe_probes == true
        @root_dir = root_dir
        @shell = shell
        # Issue #809: mode-aware approval broker (injectable for tests and
        # composition roots; default built from the security.approval_mode /
        # security.auto_approve operator config that Guard.for_config reads).
        @approval_broker = approval_broker ||
                           ApprovalBroker.new(mode: approval_mode, envelope: auto_approve, audit: audit)
      end

      # Live-reconfigurable approval policy (ConfigWiring applies config
      # changes in place — zero restart). Unknown mode values fail closed to
      # deny inside the broker.
      def approval_mode
        @approval_broker.mode
      end

      def approval_mode=(val)
        @approval_broker.mode = val
      end

      def auto_approve
        @approval_broker.envelope
      end

      def auto_approve=(val)
        @approval_broker.envelope = val
      end

      def workspace_trust_candidate_allowed?(cmd_str, ast = nil)
        return false if cmd_str.to_s.match?(Allowlist::RAW_ALLOWLIST_UNSAFE_PATTERN)

        ast ||= begin
          Rubik::Security::Classifier.classify(cmd_str.to_s, root: @root_dir)
        rescue StandardError, SystemStackError
          nil
        end
        return false unless ast
        return false if ast.respond_to?(:parse_warnings) && ast.parse_warnings.to_a.any?
        return false unless ast.respond_to?(:commands) && ast.commands.to_a.size == 1

        cmd = ast.commands.first
        return false if cmd.respond_to?(:inner_commands) && cmd.inner_commands && !cmd.inner_commands.empty?

        effective_root = @root_dir || Dir.pwd
        return false unless defined?(Rubik::CLI::WorkspaceTrust) && Rubik::CLI::WorkspaceTrust.trusted?(effective_root)
        return false unless defined?(Rubik::Runtime::Discovery)

        Rubik::Runtime::Discovery.recognized_candidate?(cmd_str, root_dir: effective_root)
      end

      # security.allow_safe_probes — operator-managed toggle (live-reconfigurable
      # via ConfigWiring, zero restart). Default ON.
      def allow_safe_probes?
        @allow_safe_probes
      end

      def allow_safe_probes=(val)
        # Accept both booleans and stringy config values ("true"/"false").
        @allow_safe_probes = val == true || val.to_s.downcase == "true"
      end

      # True when the command's arguments are exclusively version/help flags
      # (e.g. `bash --version`, `node -v`, `git --help`); no other arguments.
      # Gate is the operator toggle; shape detection lives in probe_shape? so
      # blocked-error annotation can label probe-shaped commands even when the
      # exemption is disabled — otherwise the variant-(a) probe guidance would
      # be unreachable (a probe only reaches the block path when disabled).
      def safe_probe?(cmd_str)
        return false unless @allow_safe_probes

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

      # allow_unknown: synthesis verification no longer routes through the
      # shell gate (it has its own deny layers: DANGEROUS_SYNTHESIS_PATTERNS
      # + AST walk), so no production caller passes true today. The flag
      # remains a tested seam for future in-gate verifiers of non-shell
      # source; shell-gate callers must keep the default: an UNKNOWN verdict
      # means an unvetted binary, and a binary the database cannot classify
      # is exactly the one that must not run without operator approval.
      def verify_command_safety!(cmd, shell: nil, allow_unknown: false)
        cmd_str = cmd.to_s
        begin
          ast = Rubik::Security::Classifier.classify(cmd_str, shell: shell, root: @root_dir)
          @path_policy.check_critical_path_writes!(ast, cmd_str)
          # Phase pipeline: each phase returns true when it has already
          # produced an allow verdict (audit + fallback regex included),
          # false to defer to the next phase, and raises BlockedWriteError
          # for a block verdict — exactly the pre-split control flow.
          return true if verify_dangerous_classification!(ast, cmd_str)

          return true if verify_unknown_classification!(ast, cmd_str, shell: shell, allow_unknown: allow_unknown)

          return true if verify_ambiguous_parse!(ast, cmd_str, allow_unknown: allow_unknown)

          return true if verify_allow_classification!(ast, cmd_str)
        rescue BlockedWriteError
          raise
        rescue StandardError, SystemStackError => e
          handle_classifier_failure!(cmd_str, e, allow_unknown: allow_unknown)
        end

        verify_command_fallback_regex!(cmd_str)
      end

      # Pure predicate shared with the `!broker explain` dry-run (issue
      # #1004): same patterns, no audit and no raise. The live gate below
      # remains the only place that records a catastrophic block.
      def self.fallback_regex_match?(cmd_str)
        DANGEROUS_COMMAND_PATTERNS.any? { |p| cmd_str.to_s.match?(p) }
      end

      def verify_command_fallback_regex!(cmd_str)
        return true unless self.class.fallback_regex_match?(cmd_str)

        @audit.log_audit("blocked_command", command: cmd_str, reason: "dangerous_pattern")
        raise BlockedWriteError.new(
          "Dangerous command execution blocked: #{display_command(cmd_str)}",
          kind: :dangerous_pattern,
          blocked_command: display_command(cmd_str),
          rule_name: "dangerous_pattern",
          # Catastrophic: never brokerable, no continuation/prompt valve.
          capability: ApprovalBroker.normalize_capability(cmd_str),
          broker_eligible: false,
          catastrophic: true
        )
      end

      private

      # Dangerous-classification phase of verify_command_safety!: the
      # safe-probe exemption is the highest-priority friction fix — the
      # catastrophic fallback regex runs first, it never loosens. True means
      # an allow verdict already ran (audit + regex); a block verdict raises.
      def verify_dangerous_classification!(ast, cmd_str)
        return false unless ast.classification == :dangerous

        # Strictly single, isolated command without inner commands or chains.
        if isolated_single_command?(ast) && safe_probe?(cmd_str)
          verify_command_fallback_regex!(cmd_str)
          @audit.log_audit("safe_probe", command: cmd_str, reason: "safe_probe_exemption")
          return true
        end
        walk_reason = dangerous_reason(ast.commands)
        # Expression-level elevation marks no single command dangerous —
        # the per-command walk bottoms out at its sentinel while the
        # composed evidence travels on the ExpressionResult itself.
        expression_reason = walk_reason == "dangerous_ast" ? expression_level_reason(ast) : nil
        return true if operator_allowlist_pass?(ast, cmd_str)

        # Issue #852 exception to invariant (b): an EXACT operator envelope
        # entry naming a script invocation may admit a dangerous-classified
        # command (auto/allow only; the fallback regex re-runs before the
        # admission audits). No continuation, no prompt — exactness is the
        # bound, and catastrophic hits are never admitted.
        return true if dangerous_envelope_pass?(cmd_str)

        block_dangerous_command!(ast, cmd_str, reason: expression_reason || walk_reason, expression_reason: expression_reason)
      end

      # Unknown-classification phase of verify_command_safety!: UNKNOWN is
      # fail-closed, not pass-through — the matcher rates every database-less
      # binary unknown/high, so letting it fall through to the catastrophic-only
      # regex would run `socat`/`nmap`/any unlisted tool with zero approval
      # while the tool copy advertises fail-closed. Allowlist rescue unchanged
      # (every top-level segment must match). No safe-probe exemption: an
      # unknown binary's --version still executes an unvetted binary — the
      # allowlist is the valve.
      def verify_unknown_classification!(ast, cmd_str, shell:, allow_unknown:)
        return false if ast.classification != :unknown || allow_unknown

        return true if operator_allowlist_pass?(ast, cmd_str)

        # Workspace Trust Discovery Recognition Gate:
        if workspace_trust_candidate_allowed?(cmd_str, ast)
          @audit.log_audit("allowed_command", command: cmd_str, reason: "workspace_trust_discovery")
          verify_command_fallback_regex!(cmd_str)
          return true
        end

        # Interactive operator approval gate (Antigravity-style single keypress)
        return true if operator_interactive_approval?(cmd_str, shell)

        # Issue #805: distinguish "the operator was asked and declined"
        # (:unknown_command) from "nobody could be asked" — a non-interactive
        # session (subagent, CI loop) has no approval channel at all, so the
        # caller gets a dedicated kind instead of dead-end guidance.
        if interactive_input_available?(shell)
          block_unknown_command!(cmd_str)
        else
          block_approval_unavailable!(cmd_str)
        end
      end

      # Ambiguous-parse phase of verify_command_safety!: a tree-sitter syntax
      # error is a classification failure, not a pass — the walk cannot vouch
      # for the whole expression, so a safe-looking partial verdict must not
      # fall through to the catastrophic-only regex gate. The allowlist stays
      # the valve because a real AST exists — every segment is checked
      # against the operator entries.
      def verify_ambiguous_parse!(ast, cmd_str, allow_unknown:)
        return false if allow_unknown || ast.parse_warnings.to_a.empty?

        return true if operator_allowlist_pass?(ast, cmd_str)

        block_ambiguous_parse!(ast, cmd_str)
      end

      # Allow-classification phase of verify_command_safety!: these verdicts
      # must not skip the un-bypassable fallback regex — every other allow
      # path runs it (directly or via operator_allowlist_pass?). An
      # under-rated database entry must not become a silent full bypass of
      # the final safety layer.
      def verify_allow_classification!(ast, cmd_str)
        return false unless [:readonly, :local_effects, :external_effects].include?(ast.classification) && ast.parse_warnings.empty?

        verify_command_fallback_regex!(cmd_str)
        true
      end

      # Classifier-crash phase of verify_command_safety!: unconditional warn +
      # audit trail — a classifier crash is a security-observable downgrade
      # nobody should need RUBIK_DEBUG to notice. The shell gate fails closed
      # — an exception must never mint execution permission; the operator
      # allowlist is the one sanctioned valve. The allow_unknown seam (no
      # production caller today) keeps flowing into its own deny layers
      # (DANGEROUS_SYNTHESIS_PATTERNS + RubyVM walk) after this gate.
      def handle_classifier_failure!(cmd_str, error, allow_unknown:)
        if allow_unknown
          Rubik::Log.warn(:security, "AST classification error on non-shell input, continuing to synthesis deny layers: #{error.class}: #{display_command(error.message)}")
          @audit.log_audit("classifier_error", command: cmd_str, reason: "#{error.class}: #{error.message}",
                                               decision: "synthesis_layers")
        else
          Rubik::Log.warn(:security, "AST classification error, failing closed: #{error.class}: #{display_command(error.message)}")
          block_on_classifier_failure!(cmd_str, error)
        end
      end

      # Human-facing rendering only; the shared helper keeps every block-error
      # raise site consistent. Raw bytes still drive execution and the audit.
      def display_command(value)
        Rubik::Security.display_command(value)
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

      # Single home for the operator allowlist valve, evaluated fail-closed:
      # a bug in the gate itself must deny, never pass, and must stay loud on
      # $stderr — a security-observable downgrade nobody should need
      # RUBIK_DEBUG to notice. The catastrophic fallback regex still runs
      # after every allowlisted pass; allowlisting never bypasses it.
      # raw: the classifier-crash gate authorizes against the raw command
      # string because no AST exists to evaluate.
      def allowlisted_fail_closed(ast, cmd_str, raw: false)
        if raw
          @allowlist.command_allowlisted_raw?(cmd_str)
        else
          @allowlist.command_allowlisted?(ast, cmd_str: cmd_str)
        end
      rescue StandardError, SystemStackError => e
        Rubik::Log.warn(:security, "[Guard] #{'raw ' if raw}allowlist evaluation failed, failing closed: #{e.class}: #{e.message}")
        false
      end

      # AST fast-path check for the safe-probe exemption: strictly single,
      # isolated command without inner commands or chains.
      def isolated_single_command?(ast)
        ast.respond_to?(:commands) && ast.commands.to_a.size == 1 &&
          ast.respond_to?(:parse_warnings) && ast.parse_warnings.to_a.empty? &&
          (!ast.commands.first.respond_to?(:inner_commands) || ast.commands.first.inner_commands.nil? || ast.commands.first.inner_commands.empty?)
      end

      # Operator allowlist valve pass, shared by the dangerous / unknown /
      # ambiguous-parse block paths. Fail-closed default: the entry must
      # cover EVERY dangerous segment recursively; catastrophic fallback
      # regex still runs afterwards — allowlisting never bypasses it.
      # A bug in the gate itself must fail closed, not fall through to
      # the regex-only downgrade below. Returns true only after the
      # allowed_command audit and the fallback regex have run.
      def operator_allowlist_pass?(ast, cmd_str)
        return false unless allowlisted_fail_closed(ast, cmd_str)

        # Issue #1003: additive audit field naming the exact operator prefix
        # that opened the gate — the broker admission path already records
        # envelope_prefix; the allowlist path was silent about its entry.
        # Fail-soft: enrichment must never turn an allow into a block.
        prefix = allowlist_prefix_for(ast)
        @audit.log_audit("allowed_command", command: cmd_str, reason: "operator_allowlist",
                                            allowlist_prefix: Rubik::Security::Allowlist.entry_text(prefix))
        verify_command_fallback_regex!(cmd_str)
        true
      end

      def allowlist_prefix_for(ast)
        argv = ast.respond_to?(:commands) ? ast.commands.to_a.first&.argv : nil
        return nil if argv.nil? || argv.empty?

        @allowlist.allowlist_match_entry(argv)
      rescue StandardError, SystemStackError => e
        Rubik::Log.warn(:security, "[Guard] allowlist prefix audit lookup failed: #{e.class}: #{e.message}")
        nil
      end

      # Report assembly delegates to Security::SegmentReport (#500), fail-soft
      # to nil: enrichment must never be able to un-block, so a bug in the
      # report walk downgrades to nil here and the raise in
      # block_dangerous_command! still fires.
      def dangerous_segment_report_or_nil(commands)
        SegmentReport.build(commands)
      rescue StandardError, SystemStackError => e
        Rubik::Log.warn(:security, "[Guard] segment report failed: #{e.class}: #{display_command(e.message)}")
        nil
      end

      # Issue #860: ONE writer for the last-blocked recall store, called
      # immediately beside each block raise site that carries capability:
      # (dangerous, unknown, approval-unavailable) so the store cannot drift
      # from the denial payload — it normalizes exactly like the field.
      # Issue #1002: phase + eligibility travel with the capability so a
      # bare `!broker allow` can tell a broker-reachable denial from one the
      # envelope valve cannot reopen.
      def record_last_blocked_capability!(cmd_str, phase:, broker_eligible:)
        @last_blocked_capability = ApprovalBroker.normalize_capability(cmd_str)
        @last_blocked_phase = phase
        @last_blocked_broker_eligible = broker_eligible
      end

      # Dangerous-classification block path: audit the block, then raise with
      # the blocked-segment guidance report attached.
      def block_dangerous_command!(ast, cmd_str, reason:, expression_reason:)
        report = dangerous_segment_report_or_nil(ast.commands)
        record_last_blocked_capability!(cmd_str, phase: :dangerous, broker_eligible: false)
        @audit.log_audit("blocked_command", command: cmd_str, reason: reason,
                                            dangerous_segments: segment_count(report))
        # probe_shape? (not safe_probe?): probes only reach this raise when
        # the exemption is disabled, so safe_probe? would be constantly
        # false and the variant-(a) probe guidance would be dead code.
        capability = ApprovalBroker.normalize_capability(cmd_str)
        example = display_command(capability)
        # Only name the exact-envelope valve when the capability could pass
        # its ward criteria — otherwise that suggestion would be a wrong
        # valve, not a remedy (#1001). A catastrophic fallback-regex hit has
        # no valve at all: the regex re-runs before envelope admission, so
        # even a ward-checked entry could never open the gate (#1047). Carry
        # the verdict from the RAW command: the normalized capability can hide
        # a newline-anchored pattern, so guidance must not re-derive it (#1059).
        catastrophic = CommandGate.fallback_regex_match?(cmd_str)
        envelope_clause = if !catastrophic && ApprovalBroker.dangerous_exact_ward?(capability)
                            ", or an exact auto_approve envelope entry naming this command: " \
                              "'!broker allow \"#{example}\"' (auto/allow mode only)"
                          else
                            ""
                          end
        # A catastrophic hit admits no valve at all, so steer instead of
        # naming the allowlist entry the veto re-runs after (#1059).
        admission_clause = if catastrophic
                             "No operator valve can admit this command: the catastrophic-pattern veto runs after every admission"
                           else
                             "Only the operator can admit this, if it is allowlistable: '!allow-cmd add \"#{example}\"' " \
                               "(a narrow, multi-token prefix — bare interpreter tokens are refused)#{envelope_clause}"
                           end
        raise BlockedWriteError.new(
          "Dangerous command execution blocked: #{display_command(cmd_str)} (reason: #{reason}) " \
          "This phase is not broker-reachable for envelope continuation: no auto_approve envelope entry can unblock it " \
          "unless it exactly names this command (with a script path). #{admission_clause}. Report the command " \
          "in your response and stop retrying; the agent itself cannot run these commands.",
          kind: :dangerous_command,
          blocked_command: display_command(cmd_str),
          rule_name: dangerous_rule_name(ast.commands) || (expression_reason ? "expression_level" : "dangerous_pattern"),
          probe_like: probe_shape?(cmd_str),
          segment_report: report,
          classification_reason: expression_reason,
          # No continuation/prompt valve exists for this phase (#852's exact
          # script admission is a separate narrow path, not broker
          # eligibility); capability carries the exact string an operator
          # would author (#853b).
          capability: capability,
          broker_eligible: false,
          catastrophic: catastrophic
        )
      end

      # Dangerous-phase envelope valve (#852): honours the operator envelope
      # ONLY in auto/allow mode (ask is deliberately excluded — an interactive
      # prompt for a dangerous-classified command would contradict the
      # phase's no-broker-reachability guidance) and ONLY for an exact,
      # ward-checked entry (see ApprovalBroker#dangerous_exact_match: exact
      # string, ≥2 tokens, script-path token when interpreter-led). The
      # match itself is pure (no broker record); this gate owns the phase
      # audit so the admission is greppable as reason approval_broker /
      # phase dangerous, and the un-bypassable fallback regex runs BEFORE
      # that audit — a catastrophic hit raises :dangerous_pattern here and
      # is never admitted, exactly like every other allow path. Denials
      # record nothing here (block_dangerous_command! audits the block).
      def dangerous_envelope_pass?(cmd_str)
        return false unless @approval_broker.respond_to?(:dangerous_exact_match)
        return false unless ["auto", "allow"].include?(@approval_broker.mode)

        entry = @approval_broker.dangerous_exact_match(cmd_str)
        return false unless entry

        verify_command_fallback_regex!(cmd_str)
        @audit.log_audit("allowed_command", command: cmd_str, reason: "approval_broker",
                                            phase: "dangerous",
                                            approver: (@approval_broker.mode == "auto" ? "maestro" : "policy"),
                                            envelope_prefix: entry)
        true
      end

      # True when an interactive approval prompt could actually be shown
      # (issue #805): the shell exposes interactive_input? and it is on.
      def interactive_input_available?(shell)
        effective_shell = shell || @shell
        effective_shell.respond_to?(:interactive_input?) && effective_shell.interactive_input?
      end

      # Interactive operator approval gate (Antigravity-style single keypress),
      # mode-aware since issue #809. Only reached from the UNKNOWN
      # classification phase — the catastrophic checks (critical_path_write,
      # dangerous classification, un-bypassable fallback regex) have already
      # denied upstream, and the fallback regex runs again below BEFORE any
      # broker consultation, so an approval can narrow the unknown/not-yet-
      # listed class only and can NEVER re-admit a catastrophic denial
      # (invariant b).
      #
      # · deny (and any unrecognized mode — fail-closed): today's path
      #   unchanged; no brokering.
      # · ask: interactive operator prompt; a session with no human present
      #   denies (audited).
      # · auto / allow: unattended envelope decision by the broker —
      #   no human, no prompt.
      def operator_interactive_approval?(cmd_str, shell)
        mode = @approval_broker.mode

        if ["auto", "allow"].include?(mode)
          # Defense-in-depth: the un-bypassable catastrophic fallback regex
          # MUST run before the broker — a catastrophic hit raises here and
          # is never brokered.
          verify_command_fallback_regex!(cmd_str)
          return @approval_broker.admit?(cmd_str)
        end

        effective_shell = shell || @shell
        interactive = interactive_input_available?(shell)

        if mode == "ask"
          verify_command_fallback_regex!(cmd_str)
          return @approval_broker.ask(
            cmd_str,
            interactive: interactive,
            question: "Allow unclassified command execution: '#{display_command(cmd_str)}'?",
            prompt: ApprovalBroker.keypress_prompt(effective_shell)
          )
        end

        # deny: exactly the pre-#809 behaviour (the #805 non-interactive
        # verdict rides the caller's block branch), bit for bit.
        return false unless interactive

        # Defense-in-depth: Un-bypassable catastrophic fallback regex MUST pass before prompt
        verify_command_fallback_regex!(cmd_str)

        question = "Allow unclassified command execution: '#{display_command(cmd_str)}'?"
        answer = ApprovalBroker.keypress_prompt(effective_shell).call(question)

        return false unless ["y", "yes"].include?(answer.to_s.downcase)

        @audit.log_audit("allowed_command", command: cmd_str, reason: "operator_interactive_approval")
        true
      end

      def block_unknown_command!(cmd_str)
        record_last_blocked_capability!(cmd_str, phase: :unknown, broker_eligible: true)
        @audit.log_audit("blocked_command", command: cmd_str, reason: "unknown_command")
        raise BlockedWriteError.new(
          "Unknown command execution blocked (fail-closed): #{display_command(cmd_str)}. The binary is not in the " \
          "command database, so its effects cannot be classified. If it is genuinely safe, the " \
          "operator can allowlist the exact prefix: !allow-cmd add \"<binary> [args]\"",
          kind: :unknown_command,
          blocked_command: display_command(cmd_str),
          rule_name: "unknown_command",
          probe_like: probe_shape?(cmd_str),
          segment_report: nil,
          capability: ApprovalBroker.normalize_capability(cmd_str),
          broker_eligible: true,
          catastrophic: CommandGate.fallback_regex_match?(cmd_str)
        )
      end

      # Non-interactive unknown-classification block (issue #805): the verdict
      # is the same fail-closed UNKNOWN, but the distinguishing fact is that
      # nobody COULD be asked — the caller (subagent, CI loop) gets kind
      # :approval_unavailable instead of operator-declined :unknown_command.
      # Guidance names only operator-side remedies (the agent must surface the
      # request, never run them) and the audit keeps the block on record.
      def block_approval_unavailable!(cmd_str)
        # deny mode with no interactive input returns before the broker's
        # defense-in-depth regex, so compute the verdict here (#1059).
        catastrophic = CommandGate.fallback_regex_match?(cmd_str)
        record_last_blocked_capability!(cmd_str, phase: :approval_unavailable, broker_eligible: true)
        @audit.log_audit("blocked_command", command: cmd_str, reason: "approval_unavailable")
        # A catastrophic command admits no valve, so do not name the operator
        # remedies that could never open the gate (#1059).
        remedies = if catastrophic
                     "No operator valve can admit this command: the catastrophic-pattern veto runs after every admission."
                   else
                     "Only the operator can unblock it: '!allow-cmd add " \
                       "\"<binary> [args]\"' allowlists the exact command prefix, '!allow-dir <path> --rw' or " \
                       "'!workspace add <path> --rw' grant directory access."
                   end
        raise BlockedWriteError.new(
          "Unknown command execution blocked (fail-closed): #{display_command(cmd_str)}. The binary is not in the " \
          "command database, so its effects cannot be classified, and this session has no interactive approval " \
          "channel — nobody can be asked in-band. #{remedies} Surface the request to the operator " \
          "(report the command in your response and stop retrying); the agent itself cannot run these commands.",
          kind: :approval_unavailable,
          blocked_command: display_command(cmd_str),
          rule_name: "approval_unavailable",
          probe_like: probe_shape?(cmd_str),
          segment_report: nil,
          capability: ApprovalBroker.normalize_capability(cmd_str),
          broker_eligible: true,
          catastrophic: catastrophic
        )
      end

      def block_ambiguous_parse!(ast, cmd_str)
        @audit.log_audit("blocked_command", command: cmd_str, reason: "parse_ambiguous",
                                            parse_warnings: ast.parse_warnings.to_a.size)
        raise BlockedWriteError.new(
          "Command AST could not be fully parsed (tree-sitter syntax error); execution blocked (fail-closed): #{display_command(cmd_str)}",
          kind: :parse_ambiguous,
          blocked_command: display_command(cmd_str),
          rule_name: "parse_ambiguous",
          probe_like: probe_shape?(cmd_str),
          segment_report: nil,
          capability: ApprovalBroker.normalize_capability(cmd_str),
          broker_eligible: false,
          catastrophic: CommandGate.fallback_regex_match?(cmd_str)
        )
      end

      def dangerous_reason(commands)
        commands.each do |c|
          next unless c.classification == :dangerous

          # Dangerous INNERS only: recursing into safe inners would shadow
          # the command's own reason with the "dangerous_ast" sentinel —
          # which must stay exclusive to expression-level elevations (the
          # raise site uses it as the expression-case signal).
          inner = nil
          inner = dangerous_reason(c.inner_commands) if c.respond_to?(:inner_commands) && c.inner_commands&.any? { |i| i.classification == :dangerous }
          return inner || (c.respond_to?(:classification_reason) && c.classification_reason) || "dangerous_command"
        end
        "dangerous_ast"
      end

      # Innermost dangerous segment's rule name — surfaced in blocked-command
      # guidance so the operator knows exactly which rule matched and what
      # prefix to allowlist (e.g. rule: bash, rule: rm).
      def dangerous_rule_name(commands)
        commands.each do |c|
          next unless c.classification == :dangerous

          inner = dangerous_rule_name(c.inner_commands) if c.respond_to?(:inner_commands) && c.inner_commands&.any?
          return inner || (c.respond_to?(:matched_rule) && c.matched_rule)
        end
        nil
      end

      # Expression-level elevations (Engine#build_expression_result) are
      # dangerous with no dangerous command to name — the composed evidence
      # rides on the ExpressionResult itself. Presence (non-nil) is the
      # expression-case signal.
      def expression_level_reason(ast)
        return nil unless ast.respond_to?(:classification_reason)

        reason = ast.classification_reason.to_s.strip
        reason.empty? ? nil : reason
      end

      def segment_count(report)
        report ? report[:segments].size : 0
      end

      # Classifier-crash gate for the shell path: structured block by
      # default, one sanctioned rescue — an operator allowlist entry
      # covering the exact single-command prefix (the same explicit
      # authorization contract as the unknown-command gate). The
      # catastrophic fallback regex still runs afterwards on the rescue
      # path; on the block path it gets first refusal so a catastrophic
      # command keeps its precise :dangerous_pattern reason.
      def block_on_classifier_failure!(cmd_str, error)
        allowlisted = allowlisted_fail_closed(cmd_str, cmd_str, raw: true)
        @audit.log_audit("classifier_error", command: cmd_str, reason: "#{error.class}: #{error.message}",
                                             decision: allowlisted ? "operator_allowlist" : "blocked")

        if allowlisted
          @audit.log_audit("allowed_command", command: cmd_str, reason: "operator_allowlist_classifier_error")
          return
        end

        verify_command_fallback_regex!(cmd_str)
        @audit.log_audit("blocked_command", command: cmd_str, reason: "classifier_error")
        raise BlockedWriteError.new(
          "AST evaluation failed, so the command could not be classified; execution blocked (fail-closed): #{display_command(cmd_str)}",
          kind: :classifier_error,
          blocked_command: display_command(cmd_str),
          rule_name: "classifier_error",
          probe_like: probe_shape?(cmd_str),
          segment_report: nil,
          capability: ApprovalBroker.normalize_capability(cmd_str),
          broker_eligible: false,
          catastrophic: CommandGate.fallback_regex_match?(cmd_str)
        )
      end
    end
  end
end
