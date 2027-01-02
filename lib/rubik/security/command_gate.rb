# frozen_string_literal: true

require_relative "../log"
require_relative "allowlist"
require_relative "approval_broker"
require_relative "approval_flow"
require_relative "block_responder"
require_relative "classifier"
require_relative "errors"
require_relative "probe_policy"

module Rubik
  module Security
    # The shell-command gate, split out of Guard (#403): verdicts on shell
    # command strings — classifier orchestration, safe-probe exemption,
    # workspace-trust recognition, interactive operator approval, the
    # un-bypassable catastrophic fallback regex, and blocked-segment guidance.
    # Delegates to Allowlist, PathPolicy, AuditLog, ApprovalFlow, and BlockResponder.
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
        (?>
          (?:sudo|doas|env|nohup|nice|stdbuf|xargs)\s+
          (?>
            (?:-[ugChprtUILdEasSinoe]
              |--(?:user|group|host|prompt|role|type|other-user|unset|chdir|split-string|
                    adjustment|input|output|error|max-args|max-procs|delimiter|arg-file)
            )\s+(?!(?:sudo|doas|env|nohup|nice|stdbuf|xargs|bash|zsh|dash|ksh|fish|sh|pwsh|python\d?|ruby|perl|node|php|lua)\b|[A-Za-z_]\w*=)[^\s|;&-][^\s|;&]*\s+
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

      # Re-exported from ProbePolicy (#1229) for backward compatibility.
      SAFE_PROBE_FLAGS = ProbePolicy::SAFE_PROBE_FLAGS
      SHELL_METACHAR_PATTERN = ProbePolicy::SHELL_METACHAR_PATTERN

      attr_accessor :shell, :root_dir
      attr_reader :approval_broker

      # Issue #860/#1002: single-slot, in-memory recall of the most recently
      # blocked command capability + phase + broker_eligible, written ONLY by
      # record_last_blocked_capability! beside the block raise sites. Never
      # persisted or surfaced to the agent; read by `!broker allow` via Guard.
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
        @approval_flow = ApprovalFlow.new(
          approval_broker: @approval_broker,
          audit: @audit,
          root_dir_reader: -> { @root_dir },
          shell_reader: -> { @shell },
          verify_fallback_regex: ->(cmd_str) { verify_command_fallback_regex!(cmd_str) }
        )
        @block_responder = BlockResponder.new(
          audit: @audit,
          on_record_blocked: ->(cmd_str, phase:, broker_eligible:) { record_last_blocked_capability!(cmd_str, phase: phase, broker_eligible: broker_eligible) },
          fallback_regex_match: ->(cmd_str) { self.class.fallback_regex_match?(cmd_str) },
          verify_fallback_regex: ->(cmd_str) { verify_command_fallback_regex!(cmd_str) }
        )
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
        @approval_flow.workspace_trust_candidate_allowed?(cmd_str, ast)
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
      def safe_probe?(cmd_str)
        ProbePolicy.safe_probe?(cmd_str, allow_safe_probes: @allow_safe_probes)
      end

      def probe_shape?(cmd_str)
        ProbePolicy.probe_shape?(cmd_str)
      end

      # allow_unknown: tested seam for non-shell verifiers; shell-gate callers
      # must keep false so unvetted binaries fail closed.
      def verify_command_safety!(cmd, shell: nil, allow_unknown: false, chdir: nil)
        cmd_str = cmd.to_s
        # Single-use interactive approval from the immediately preceding
        # gate (#1264): taken here so only this call — the Windows
        # cmd/pwsh re-gate of the same execution — can consume it.
        pending_approval = @approval_flow.take_pending_interactive_approval
        begin
          ast = Rubik::Security::Classifier.classify(cmd_str, shell: shell, root: @root_dir)
          @path_policy.check_critical_path_writes!(ast, cmd_str, root_dir: @root_dir, chdir: chdir)
          return true if verify_dangerous_classification!(ast, cmd_str)
          return true if verify_unknown_classification!(ast, cmd_str, shell: shell, allow_unknown: allow_unknown, pending_approval: pending_approval)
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

        @block_responder.block_fallback_regex!(cmd_str)
      end

      private

      # Dangerous-classification phase: safe-probe exemption runs first (after
      # catastrophic fallback regex), then allowlist, then exact envelope (#852).
      def verify_dangerous_classification!(ast, cmd_str)
        return false unless ast.classification == :dangerous

        if isolated_single_command?(ast) && safe_probe?(cmd_str)
          verify_command_fallback_regex!(cmd_str)
          @audit.log_audit("safe_probe", command: cmd_str, reason: "safe_probe_exemption")
          return true
        end
        walk_reason = dangerous_reason(ast.commands)
        expression_reason = walk_reason == "dangerous_ast" ? expression_level_reason(ast) : nil
        return true if operator_allowlist_pass?(ast, cmd_str)
        return true if @approval_flow.dangerous_envelope_pass?(cmd_str)

        @block_responder.block_dangerous_command!(ast, cmd_str, reason: expression_reason || walk_reason, expression_reason: expression_reason)
      end

      # Unknown-classification phase: fail-closed (no safe-probe exemption).
      # Allowlist, workspace-trust discovery, or interactive approval may admit;
      # otherwise distinguish operator-declined vs non-interactive (#805).
      def verify_unknown_classification!(ast, cmd_str, shell:, allow_unknown:, pending_approval:)
        return false if ast.classification != :unknown || allow_unknown

        return true if operator_allowlist_pass?(ast, cmd_str)

        if workspace_trust_candidate_allowed?(cmd_str, ast)
          @audit.log_audit("allowed_command", command: cmd_str, reason: "workspace_trust_discovery")
          verify_command_fallback_regex!(cmd_str)
          return true
        end

        if @approval_flow.pending_approval_matches?(pending_approval, cmd_str, shell)
          # Already approved upstream for this execution (#1264): admit
          # without a second prompt. Parse warnings under the re-gate
          # dialect stay fail-closed in the ambiguous-parse phase.
          return false unless ast.parse_warnings.to_a.empty?

          verify_command_fallback_regex!(cmd_str)
          @audit.log_audit("allowed_command", command: cmd_str, reason: "operator_interactive_approval")
          return true
        end

        return true if @approval_flow.operator_interactive_approval?(cmd_str, shell)

        if @approval_flow.interactive_input_available?(shell)
          @block_responder.block_unknown_command!(cmd_str)
        else
          @block_responder.block_approval_unavailable!(cmd_str)
        end
      end

      # Ambiguous-parse phase: tree-sitter syntax errors fail closed unless allowlisted.
      def verify_ambiguous_parse!(ast, cmd_str, allow_unknown:)
        return false if allow_unknown || ast.parse_warnings.to_a.empty?

        return true if operator_allowlist_pass?(ast, cmd_str)

        @block_responder.block_ambiguous_parse!(ast, cmd_str)
      end

      # Allow-classification phase: still runs the un-bypassable fallback regex.
      def verify_allow_classification!(ast, cmd_str)
        return false unless [:readonly, :local_effects, :external_effects].include?(ast.classification) && ast.parse_warnings.empty?

        verify_command_fallback_regex!(cmd_str)
        true
      end

      # Classifier-crash phase: unconditional warn + audit; shell gate fails closed.
      def handle_classifier_failure!(cmd_str, error, allow_unknown:)
        if allow_unknown
          Rubik::Log.warn(:security, "AST classification error on non-shell input, continuing to synthesis deny layers: #{error.class}: #{display_command(error.message)}")
          @audit.log_audit("classifier_error", command: cmd_str, reason: "#{error.class}: #{error.message}",
                                               decision: "synthesis_layers")
        else
          Rubik::Log.warn(:security, "AST classification error, failing closed: #{error.class}: #{display_command(error.message)}")
          allowlisted = allowlisted_fail_closed(cmd_str, cmd_str, raw: true)
          @block_responder.block_on_classifier_failure!(cmd_str, error, allowlisted: allowlisted)
        end
      end

      # Human-facing rendering only; the shared helper keeps every block-error
      # raise site consistent. Raw bytes still drive execution and the audit.
      def display_command(value)
        Rubik::Security.display_command(value)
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
        ProbePolicy.isolated_single_command?(ast)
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
        return @allowlist.allowlist_match_for_ast(ast) if ast.respond_to?(:commands)

        argv = ast.respond_to?(:argv) ? ast.argv : nil
        return nil if argv.nil? || argv.empty?

        @allowlist.allowlist_match_entry(argv)
      rescue StandardError, SystemStackError => e
        Rubik::Log.warn(:security, "[Guard] allowlist prefix audit lookup failed: #{e.class}: #{e.message}")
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

      # Expression-level elevations (Engine#build_expression_result) are
      # dangerous with no dangerous command to name — the composed evidence
      # rides on the ExpressionResult itself. Presence (non-nil) is the
      # expression-case signal.
      def expression_level_reason(ast)
        return nil unless ast.respond_to?(:classification_reason)

        reason = ast.classification_reason.to_s.strip
        reason.empty? ? nil : reason
      end
    end
  end
end
