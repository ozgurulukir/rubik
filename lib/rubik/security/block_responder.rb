# frozen_string_literal: true

require_relative "../log"
require_relative "approval_broker"
require_relative "errors"
require_relative "probe_policy"
require_relative "segment_report"

module Rubik
  module Security
    # Block audit logging and BlockedWriteError payload/message construction,
    # extracted from CommandGate (#1231). Keeps @last_blocked_* single-writer
    # on CommandGate via the on_record_blocked callback, evaluates catastrophic
    # status on raw commands via fallback_regex_match, and gives the
    # catastrophic fallback regex first refusal on classifier failures via
    # verify_fallback_regex.
    class BlockResponder
      def initialize(audit:, on_record_blocked:, fallback_regex_match:, verify_fallback_regex:)
        @audit = audit
        @on_record_blocked = on_record_blocked
        @fallback_regex_match = fallback_regex_match
        @verify_fallback_regex = verify_fallback_regex
      end

      def block_fallback_regex!(cmd_str)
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

      # Dangerous-classification block path: audit the block, then raise with
      # the blocked-segment guidance report attached.
      def block_dangerous_command!(ast, cmd_str, reason:, expression_reason:)
        report = dangerous_segment_report_or_nil(ast.commands)
        @on_record_blocked.call(cmd_str, phase: :dangerous, broker_eligible: false)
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
        catastrophic = @fallback_regex_match.call(cmd_str)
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

      def block_unknown_command!(cmd_str)
        @on_record_blocked.call(cmd_str, phase: :unknown, broker_eligible: true)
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
          catastrophic: @fallback_regex_match.call(cmd_str)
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
        catastrophic = @fallback_regex_match.call(cmd_str)
        @on_record_blocked.call(cmd_str, phase: :approval_unavailable, broker_eligible: true)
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
          catastrophic: @fallback_regex_match.call(cmd_str)
        )
      end

      # Classifier-crash gate for the shell path: structured block by
      # default, one sanctioned rescue — an operator allowlist entry
      # covering the exact single-command prefix (the same explicit
      # authorization contract as the unknown-command gate). The
      # catastrophic fallback regex still runs afterwards on the rescue
      # path; on the block path it gets first refusal so a catastrophic
      # command keeps its precise :dangerous_pattern reason.
      def block_on_classifier_failure!(cmd_str, error, allowlisted:)
        @audit.log_audit("classifier_error", command: cmd_str, reason: "#{error.class}: #{error.message}",
                                             decision: allowlisted ? "operator_allowlist" : "blocked")

        if allowlisted
          @audit.log_audit("allowed_command", command: cmd_str, reason: "operator_allowlist_classifier_error")
          return
        end

        @verify_fallback_regex.call(cmd_str)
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
          catastrophic: @fallback_regex_match.call(cmd_str)
        )
      end

      private

      def display_command(value)
        Rubik::Security.display_command(value)
      end

      def probe_shape?(cmd_str)
        ProbePolicy.probe_shape?(cmd_str)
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

      def segment_count(report)
        report ? report[:segments].size : 0
      end
    end
  end
end
