# frozen_string_literal: true

require_relative "../errors"

module Rubik
  module Security
    CONTROL_ESCAPES = { "\n" => "\\n", "\r" => "\\r", "\t" => "\\t", "\0" => "\\0", "\e" => "\\e" }.freeze
    CONTROL_CHAR_PATTERN = /[\x00-\x1F\x7F\u0080-\u009F]/

    # Escape control characters before command text reaches human- or
    # model-facing output (errors, warnings, approval prompts). Raw bytes still
    # drive classification, execution and the JSONL audit record. Shared so
    # every BlockedWriteError raise site renders identically (#638).
    def self.display_command(value)
      value.to_s.scrub.gsub(CONTROL_CHAR_PATTERN) do |ch|
        CONTROL_ESCAPES.fetch(ch) { format("\\x%02X", ch.ord) }
      end
    end

    # Carries structured context (command, rule name, probe-ness, block kind,
    # offending path) so callers can render situation-specific guidance
    # instead of regex-munging #message. Kept in its own file: consumers that
    # only rescue/raise the error (sandbox runner, buffer manager) must not
    # load the whole guard/classifier stack for the constant.
    class BlockedWriteError < Rubik::Error
      attr_accessor :blocked_command, :rule_name, :probe_like, :kind, :path,
                    :segment_report, :classification_reason, :capability,
                    :broker_eligible, :catastrophic

      # Keyword form lets raise sites state every field up front (a field
      # cannot be forgotten). The attr_accessors (not just readers) keep the
      # error mutable for test fixtures and future live annotation — no lib
      # raise site needs the writers today.
      # segment_report: frozen plain Hash or nil, built by the Guard from the
      # classifier AST — {segments: [{display:, argv:, rule:, option:, reason:,
      # depth:}], safe: [String], wrapper_preview: String|nil,
      # allowlist_entries: [String]}. classification_reason: composed Engine
      # evidence for expression-level elevations (no segment report exists);
      # nil for per-command blocks. Plain data only: this file must stay
      # loadable without the guard/classifier stack.
      #
      # capability (#853b): the exact normalized capability string an operator
      # would author as a security.auto_approve envelope entry (whitespace
      # collapsed, one leading "./" stripped — see
      # ApprovalBroker.normalize_capability). blocked_command stays the
      # display-escaped raw command for humans; capability is the
      # copy-pasteable machine form for escalation surfaces (the future
      # !broker editor). nil when the raise site does not compute one.
      #
      # broker_eligible (#853b): whether the approval broker's
      # continuation/prompt paths can admit this block class. true only for
      # the unknown-class blocks (:unknown_command / :approval_unavailable),
      # where envelope continuation (auto/allow) or an interactive prompt
      # (ask) is the designed valve. false for the dangerous phase,
      # ambiguous-parse, classifier-error, and catastrophic fallback-regex
      # blocks: no continuation and no prompt can open them (the dangerous
      # phase's narrow exact-script envelope valve, #852, is a separate
      # admission path and deliberately does not count here — agents must
      # not read broker_eligible: false as "retry with a broader entry").
      # nil when the raise site predates the split.
      #
      # catastrophic (#1059): the gate's fallback-regex verdict on the RAW
      # command string, computed at the raise site. Guidance must read this
      # field instead of re-running the predicate on #capability (whitespace
      # collapsed) or #blocked_command (control chars escaped) — both are
      # lossy and can miss a catastrophic command that the gate actually
      # vetoed. nil when the raise site predates the field.
      def initialize(message = nil, kind: nil, path: nil, blocked_command: nil,
                     rule_name: nil, probe_like: nil, segment_report: nil,
                     classification_reason: nil, capability: nil,
                     broker_eligible: nil, catastrophic: nil)
        super(message)
        @kind = kind
        @path = path
        @blocked_command = blocked_command
        @rule_name = rule_name
        @probe_like = probe_like
        @segment_report = segment_report
        @classification_reason = classification_reason
        @capability = capability
        @broker_eligible = broker_eligible
        @catastrophic = catastrophic
      end
    end
  end
end
