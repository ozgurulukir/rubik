# frozen_string_literal: true

require "shellwords"
require_relative "../storage/layout"
require_relative "allowlist"
require_relative "approval_broker"
require_relative "classifier"
require_relative "command_gate"

module Rubik
  module Security
    # Pure dry-run of the gate's adjudication ingredients for `!broker
    # explain` (issue #1004). It reuses the SAME classifier, token-prefix
    # matcher, envelope matchers and catastrophic predicate as the live
    # gate — but never executes the command, writes config or audits. The
    # caller owns all I/O; this module returns plain data only.
    module AdjudicationTrace
      MODES_WITH_ENVELOPE = ["auto", "allow"].freeze

      # The dry run models only the enumerated valves (allowlist, envelope,
      # fallback regex, classification phase). The live gate ALSO has a
      # safe-probe exemption and workspace-trust discovery recognition, which
      # can allow a command this model reports as blocked. Surface that limit
      # so an operator never mistakes the output for the live gate's verdict.
      UNMODELED_EXEMPTIONS_NOTE = "safe-probe and workspace-trust discovery exemptions are not modeled and may allow this command"

      def self.call(command, config:, classifier: Classifier)
        cmd = command.to_s
        phase = classification_phase(cmd, classifier)
        allowlist_entry = matching_allowlist_entry(cmd, config)
        envelope_prefix = matching_envelope_prefix(cmd, config, phase)
        fallback = CommandGate.fallback_regex_match?(cmd)
        mode = Rubik::Storage::Layout.config_get(config, "security.approval_mode", "deny").to_s
        decision = decide(phase: phase, allowlist_entry: allowlist_entry, envelope_prefix: envelope_prefix,
                          fallback: fallback, mode: mode)

        {
          phase: phase,
          allowlist_entry: allowlist_entry,
          envelope_prefix: envelope_prefix,
          fallback_regex: fallback,
          decision: decision,
          summary: "#{cmd.empty? ? '<empty>' : cmd} → #{decision}. Note: #{UNMODELED_EXEMPTIONS_NOTE}",
          mode: mode
        }
      end

      # :ambiguous is reported separately from :unknown: a partial verdict
      # is not a verdict, and neither a prompt nor an envelope continuation
      # can open it — only the operator allowlist valve remains.
      def self.classification_phase(cmd, classifier)
        ast = classifier.classify(cmd)
        return :ambiguous if ast.respond_to?(:parse_warnings) && !ast.parse_warnings.to_a.empty?

        case ast.respond_to?(:classification) ? ast.classification : nil
        when :dangerous then :dangerous
        when :unknown then :unknown
        else :allow
        end
      rescue StandardError, SystemStackError
        :unknown # fail-closed, same stance as the gate's classifier-crash path
      end

      def self.matching_allowlist_entry(cmd, config)
        argv = Shellwords.split(cmd)
        return nil if argv.empty?

        entries = Array(Rubik::Storage::Layout.config_get(config, "security.command_allowlist", []))
        matched = Allowlist.new(entries).allowlist_match_entry(argv)
        Allowlist.entry_text(matched) if matched
      rescue StandardError, SystemStackError
        nil
      end

      # The dangerous phase has no continuation valve: only a ward-checked
      # exact envelope entry in auto/allow mode can admit it (#852). Every
      # other phase uses the ordinary envelope_match continuation rule.
      def self.matching_envelope_prefix(cmd, config, phase)
        broker = ApprovalBroker.from_config(config)
        phase == :dangerous ? broker.dangerous_exact_match(cmd) : broker.envelope_match(cmd)
      rescue StandardError, SystemStackError
        nil
      end

      # Gate precedence, mirrored without side effects: catastrophic regex
      # first, then the phase's own valves. An envelope hit only admits in
      # auto/allow mode; deny/ask are reported as blocked (an interactive
      # prompt is deliberately not simulated by a dry run). Only the modeled
      # valves are decided here — see UNMODELED_EXEMPTIONS_NOTE.
      def self.decide(phase:, allowlist_entry:, envelope_prefix:, fallback:, mode:)
        return "blocked — catastrophic fallback regex" if fallback

        case phase
        when :dangerous
          return "allowed — operator allowlist entry \"#{allowlist_entry}\"" if allowlist_entry
          return "allowed — exact envelope entry \"#{envelope_prefix}\" (#{mode} mode)" if envelope_prefix && MODES_WITH_ENVELOPE.include?(mode)

          "blocked — dangerous classification (no modeled admitting valve)"
        when :unknown
          return "allowed — operator allowlist entry \"#{allowlist_entry}\"" if allowlist_entry
          return "allowed — envelope entry \"#{envelope_prefix}\" (#{mode} mode)" if envelope_prefix && MODES_WITH_ENVELOPE.include?(mode)

          "blocked — unknown classification (fail-closed)"
        when :ambiguous
          return "allowed — operator allowlist entry \"#{allowlist_entry}\"" if allowlist_entry

          "blocked — ambiguous parse (fail-closed)"
        else
          "allowed — classified #{phase}"
        end
      end
    end
  end
end
