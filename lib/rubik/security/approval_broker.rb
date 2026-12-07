# frozen_string_literal: true

require_relative "../storage/layout"

module Rubik
  module Security
    # Issue #809 — the mode-aware approval broker for would-be denials.
    #
    # A small, injectable policy object: mode + envelope + audit + an
    # interactive-prompt callable. It never mutates the envelope and never
    # grants anything the operator has not pre-authored: the envelope
    # (security.auto_approve) is the whole safety story.
    #
    # Mode semantics (unknown values normalize to "deny" — fail-closed):
    # · deny  — not brokered. Callers keep today's static behaviour; the
    #   broker resolves nothing (resolve returns nil) and is never consulted.
    # · ask   — escalate the would-be denial to the operator through the
    #   injected prompt callable. A session with no human present DENIES
    #   (audited) — the prompt seam has no auto-select branch, so permission
    #   questions must never route through AskQuestionTool#auto_select_fallback.
    # · auto  — the maestro decides, but ONLY inside the operator-authored
    #   envelope: an envelope hit allows (approver "maestro"),
    #   anything outside denies unconditionally (approver "envelope").
    # · allow — only envelope-listed capabilities are statically permitted
    #   (approver "policy"); everything else denies with no prompts.
    #
    # Envelope matching rule (pinned): CASE-SENSITIVE WHOLE-WORD matching on
    # the capability string — an entry matches only when the capability is
    # exactly the entry, or the entry is followed by a space. Entries are
    # trimmed of surrounding whitespace and empty entries are dropped.
    # "fd" matches "fd" and "fd ." but NOT "fdisk -l" or "fdupes -dN", and
    # "git status" matches "git status -s" but not "git statusx" or
    # "Git status". Raw String#start_with? is deliberately NOT used: any
    # attacker-planted sibling binary sharing an entry's prefix would slip
    # through. Dotted config-key entries are the one documented prefix form:
    # an entry ending in "." also matches by plain prefix, so "buffer."
    # covers "buffer.prompt_indicator" (and "bufferx." never does).
    #
    # Invariants (#809, enforced structurally by the callers and re-stated
    # here because the broker sits at the blast radius):
    # (a) the broker NEVER mutates mode/envelope from a decision — envelope
    #     changes require an operator-authored config write;
    # (b) callers must consult the broker only AFTER the catastrophic checks
    #     (dangerous_pattern / critical_path_write) have denied — an approval
    #     narrows the unknown/not-yet-listed class only and can never
    #     re-admit a catastrophic denial;
    # (c) permission questions use ONLY the keypress seam (Rubik::UI::Approvals)
    #     or deny — never AskQuestionTool#auto_select_fallback;
    # (d) the default mode is deny, reproducing pre-#809 behaviour exactly.
    class ApprovalBroker
      MODES = ["deny", "ask", "auto", "allow"].freeze

      # Approver identities for the audit trail ("who let this through?"):
      # operator — a human answered the interactive prompt; maestro — auto
      # mode admitted inside the envelope; envelope — auto mode denied
      # outside the envelope; policy — statically decided with no broker
      # judgement (allow-mode envelope membership, non-interactive ask deny,
      # and the pre-existing static gate records).
      APPROVER_OPERATOR = "operator"
      APPROVER_MAESTRO = "maestro"
      APPROVER_ENVELOPE = "envelope"
      APPROVER_POLICY = "policy"

      attr_reader :mode, :envelope

      def initialize(mode: "deny", envelope: [], audit: nil, prompt: nil)
        @audit = audit
        @prompt = prompt
        @mode = normalize_mode(mode)
        @envelope = normalize_envelope(envelope)
      end

      # Fail-closed: an unrecognized security.approval_mode value evaluates
      # to deny (belt-and-braces behind the schema enum validation).
      def mode=(val)
        @mode = normalize_mode(val)
      end

      # Replaces the whole envelope (operator-authored config write); an
      # incremental mutation API is deliberately absent (invariant a).
      def envelope=(val)
        @envelope = normalize_envelope(val)
      end

      # The one broker entry point for a would-be denial. Returns true only
      # when the broker ADMITS the capability; false when it denies; nil
      # when the mode does not broker (deny — the caller keeps its static
      # denial unchanged).
      def resolve(capability, interactive: false, question: nil, prompt: nil)
        case @mode
        when "deny"
          nil
        when "ask"
          ask(capability, interactive: interactive, question: question, prompt: prompt)
        else # "auto" / "allow"
          admit?(capability)
        end
      end

      # Unattended decision (auto/allow). Envelope membership only — no
      # human, no prompt, no heuristics. Outside the envelope the answer is
      # an unconditional deny (approver "envelope"), never an escalation.
      def admit?(capability)
        case @mode
        when "auto"
          prefix = envelope_match(capability)
          record(capability, allowed: !prefix.nil?, approver: prefix ? APPROVER_MAESTRO : APPROVER_ENVELOPE, prefix: prefix)
          !prefix.nil?
        when "allow"
          prefix = envelope_match(capability)
          record(capability, allowed: !prefix.nil?, approver: APPROVER_POLICY, prefix: prefix)
          !prefix.nil?
        end
      end

      # Interactive escalation (ask). A session with no human present denies
      # without prompting (audited, approver "policy" — the static no-human
      # rule decided). The answer comes ONLY from the injected prompt
      # callable; with no callable at all the answer is the fail-closed "n".
      def ask(capability, interactive:, question: nil, prompt: nil)
        unless interactive
          record(capability, allowed: false, approver: APPROVER_POLICY, prefix: nil)
          return false
        end

        effective = prompt || @prompt
        answer = effective ? effective.call(question || default_question(capability)) : "n"
        approved = ["y", "yes"].include?(answer.to_s.strip.downcase)
        record(capability, allowed: approved, approver: APPROVER_OPERATOR, prefix: nil)
        approved
      end

      # Case-sensitive whole-word match against the operator envelope (pinned
      # rule, see the class doc). Returns the matching entry, nil when
      # nothing matches. An entry admits only itself or a space-delimited
      # continuation of itself — never a longer word that merely starts with
      # it ("fd" must not admit "fdisk -l"). Entries ending in "." are the
      # explicit config-key prefix form ("buffer." -> "buffer.x").
      def envelope_match(capability)
        cap = capability.to_s
        @envelope.find do |entry|
          cap == entry || cap.start_with?("#{entry} ") || (entry.end_with?(".") && cap.start_with?(entry))
        end
      end

      # Builds a broker from live operator config (the REPL operator-only
      # gates read config per request so a mid-session !config set applies
      # with zero restart). audit is any object responding to log_audit.
      def self.from_config(config, audit: nil, prompt: nil)
        new(
          mode: Rubik::Storage::Layout.config_get(config, "security.approval_mode", "deny"),
          envelope: Array(Rubik::Storage::Layout.config_get(config, "security.auto_approve", [])),
          audit: audit,
          prompt: prompt
        )
      end

      # The sanctioned interactive prompt callable (invariant c): wraps the
      # Rubik::UI::Approvals keypress seam, hard fail-closed to "n" when the
      # UI is unavailable. There is deliberately NO auto-select branch.
      def self.keypress_prompt(shell)
        theme = (shell.respond_to?(:ui_theme) && shell.ui_theme) ||
                (shell.respond_to?(:theme) && shell.theme) ||
                (defined?(Rubik::UI::Theme) ? Rubik::UI::Theme.new : nil)
        lambda do |question|
          if defined?(Rubik::UI::Approvals)
            Rubik::UI::Approvals.keypress_yes_no(shell, question, theme: theme, default: "n")
          else
            "n"
          end
        end
      end

      # Canonical interactivity probe for bang-command gates: true only when
      # a human is present on both ends; fail-closed to false when the UI
      # layer is unavailable. The keypress seam re-checks and defaults to the
      # fail-closed answer anyway — this probe only decides whether an ask
      # escalation reaches a human at all.
      def self.session_interactive?(input, output)
        return false unless defined?(Rubik::UI::Capability)

        Rubik::UI::Capability.interactive?(input: input, output: output) == true
      end

      private

      def normalize_mode(val)
        m = val.to_s.strip.downcase
        MODES.include?(m) ? m : "deny"
      end

      def normalize_envelope(val)
        Array(val).map { |entry| entry.to_s.strip }.reject(&:empty?).uniq
      end

      def default_question(capability)
        "Allow '#{capability}'?"
      end

      # One audit record per brokered request+decision: capability, decision,
      # mode, approver identity, and the matching envelope entry (audited under
      # the historical field name `envelope_prefix`) — so "who let this
      # through?" is always answerable from the audit log.
      def record(capability, allowed:, approver:, prefix:)
        return unless @audit.respond_to?(:log_audit)

        @audit.log_audit(allowed ? "allowed_command" : "blocked_command",
                         capability: capability.to_s,
                         decision: allowed ? "allowed" : "denied",
                         reason: "approval_broker",
                         approver: approver,
                         mode: @mode,
                         envelope_prefix: prefix.to_s)
      end
    end
  end
end
