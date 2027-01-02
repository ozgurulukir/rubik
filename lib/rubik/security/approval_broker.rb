# frozen_string_literal: true

require_relative "../coeffects"
require_relative "../config_reader"
require_relative "../log"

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
    # Two refinements (#851 / #853), both applied symmetrically to the
    # capability and to each entry at match time (stored entries are never
    # rewritten, and the STORED entry remains the return value):
    # · normalize_capability collapses internal whitespace runs to one
    #   space and strips ONE leading "./", so "./bin/watch.sh" and
    #   "bin/watch.sh" are the same capability. No expand_path / symlink
    #   canonicalization — the string form is the contract.
    # · Interpreter-led entries (INTERPRETER_TOKENS: sh, bash, ruby,
    #   python, node, env, xargs, …) match ONLY themselves exactly: no
    #   space continuation and no dotted prefix. A bare "ruby" entry must
    #   never admit "ruby -e <arbitrary code>" — the operator authors the
    #   full exact capability instead (issue #851).
    #
    # Invariants (#809, enforced structurally by the callers and re-stated
    # here because the broker sits at the blast radius):
    # (a) the broker NEVER mutates mode/envelope from a decision — envelope
    #     changes require an operator-authored config write;
    # (b) callers must consult the broker only AFTER the catastrophic checks
    #     (dangerous_pattern / critical_path_write) have denied — an approval
    #     narrows the unknown/not-yet-listed class only and can never
    #     re-admit a catastrophic denial. One narrow, deliberate exception
    #     (#852): the dangerous phase admits an EXACT, multi-token,
    #     script-path envelope entry (dangerous_exact_match) in auto/allow
    #     mode, after the operator allowlist and with the catastrophic
    #     fallback regex re-run before the admission audits — catastrophic
    #     fallback-regex hits are never admitted by any path;
    # (c) permission questions use ONLY the keypress seam (Rubik::UI::Approvals)
    #     or deny — never AskQuestionTool#auto_select_fallback;
    # (d) the default mode is deny, reproducing pre-#809 behaviour exactly.
    class ApprovalBroker
      MODES = ["deny", "ask", "auto", "allow"].freeze

      # Interpreter-led envelope entries match exactly or not at all (#851):
      # admitting "ruby -e <code>" from a bare "ruby" entry would hand the
      # agent unbounded code execution under a config the operator wrote
      # believing it covered a script. This is a deliberately HARDCODED
      # last-line denylist of the interpreter family — NOT classifier-derived
      # (a classifier rule change must never silently widen the envelope),
      # and exact-case like the rest of envelope matching ("/usr/bin/ruby"
      # counts via its basename; "RUBY" is not an interpreter token and
      # would not match a "ruby ..." capability anyway).
      INTERPRETER_TOKENS = ["sh", "bash", "zsh", "dash", "ksh", "fish", "pwsh", "env", "ruby", "python", "python3", "node", "npx", "perl", "php", "lua", "xargs"].freeze

      # A bare token that reads as a repo-relative script path: at least one
      # "/" separator and a ".ext" suffix ("bin/watch.sh", "scripts/run.rb").
      # One leading "./" never survives normalize_capability, so it is
      # optional here only for robustness. Surrounding single/double quotes
      # on the token are stripped before testing (see script_path_token?).
      SCRIPT_PATH_PATTERN = %r{\A(?:\./)?[\w.-]+(?:/[\w.-]+)+\.[A-Za-z0-9]+\z}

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

      # Bounded re-ask cap for a late WakeSignal (see keypress_prompt below).
      WAKE_PROMPT_RETRY_LIMIT = 3
      private_constant :WAKE_PROMPT_RETRY_LIMIT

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

      # The exact capability string (#853b): whitespace runs collapsed to a
      # single space (and ends trimmed), then ONE leading "./" stripped when
      # anything remains after it. Applied symmetrically to capability and
      # entry at match time only; the stored envelope is never rewritten.
      #
      # Collapsing whitespace INSIDE quotes too ("echo \"a  b\"" vs
      # 'echo "a b"') is a deliberate, symmetric relaxation: both sides
      # collapse identically, so an operator entry and a command carrying
      # the same words still match each other; a quote-aware tokenizer
      # (Shellwords) would DROP the quote characters and change the exact
      # string an operator authors ("sh -c 'bin/watch.sh'" must keep its
      # quotes). No expand_path / symlink canonicalization: "./x" and "x"
      # are the same capability string, "../x" is left untouched, and a
      # "./" NOT at the string start ("bash ./bin/watch.sh") is kept.
      def self.normalize_capability(capability)
        s = capability.to_s.strip.gsub(/\s+/, " ")
        s = s[2..] if s.start_with?("./") && s.length > 2
        s
      end

      # Instance delegation so callers holding a broker (or none) share one
      # normalization home.
      def normalize_capability(capability)
        self.class.normalize_capability(capability)
      end

      # True when the entry's FIRST token names an interpreter (exact case;
      # a path form counts by basename, so "/usr/bin/ruby" is an interpreter
      # entry but "RUBY" is not — envelope matching is case-sensitive).
      def self.interpreter_entry?(entry)
        token = entry.to_s.strip.split(/\s+/).first.to_s
        return false if token.empty?

        base = token.include?("/") ? File.basename(token) : token
        INTERPRETER_TOKENS.include?(base)
      end

      def interpreter_entry?(entry)
        self.class.interpreter_entry?(entry)
      end

      # Case-sensitive whole-word match against the operator envelope (pinned
      # rule, see the class doc). Returns the STORED entry (the original
      # @envelope element, un-normalized), nil when nothing matches.
      # Comparison happens on normalized forms (see normalize_capability).
      # An entry admits only itself or a space-delimited continuation of
      # itself — never a longer word that merely starts with it ("fd" must
      # not admit "fdisk -l"). Entries ending in "." are the explicit
      # config-key prefix form ("buffer." -> "buffer.x"). Interpreter-led
      # entries admit ONLY an exact match (#851): neither the space
      # continuation nor the dotted prefix applies, and the interpreter
      # check runs FIRST so a "ruby."-shaped entry cannot slip the dotted
      # form past it.
      def envelope_match(capability)
        raw_cap = capability.to_s.strip
        cap_multiline = raw_cap.match?(/[\r\n]/)
        cap = normalize_capability(capability)
        @envelope.find do |entry|
          raw_entry = entry.to_s.strip
          next false if cap_multiline && raw_entry != raw_cap

          e = normalize_capability(entry)
          next false if e.empty?

          if cap == e
            true
          elsif interpreter_entry?(e)
            false # exact only for interpreters — no continuation, no dotted prefix
          else
            cap.start_with?("#{e} ") || (e.end_with?(".") && cap.start_with?(e))
          end
        end
      end

      # Dangerous-phase admission (#852): EXACT-only match of the whole
      # capability against a ward-checked entry. Returns the stored entry
      # or nil. PURE — no audit record, no mode check (the gate owns the
      # mode decision and the phase audit; deny-side blocks are already
      # audited by the gate's block path, unlike admit? which records its
      # own denies — recording here would double-audit the allow).
      #
      # Ward criteria (mirror of the workspace-approval broad-token stance,
      # at the broker layer): the entry must be the capability EXACTLY
      # (after normalization), carry at least two tokens, and — when the
      # entry is interpreter-led — name a script-path token (a token with a
      # slash and a ".ext" suffix, quotes stripped): "bash bin/watch.sh"
      # qualifies, "ruby -e 'puts 1'" does not (inline code is not a path;
      # the operator's valve for that is !allow-cmd, never the envelope).
      # Exactness is the bound: "sh -c 'bin/watch.sh'" authored in full,
      # quotes and all, qualifies because the operator named the whole
      # invocation; a bare "sh" (one token) never does.
      def dangerous_exact_match(capability)
        cap_n = normalize_capability(capability)
        return nil if cap_n.empty?

        @envelope.find do |entry|
          e = normalize_capability(entry)
          next false unless cap_n == e && self.class.dangerous_exact_ward?(e)

          true
        end
      end

      # The ward criteria of #dangerous_exact_match as a pure predicate over a
      # single capability (issue #1001): exact-by-normalization is implicit
      # here, so the test is "≥2 tokens, and a script-path token when
      # interpreter-led". Remediation hints use it to avoid offering the
      # envelope valve for a capability no ward-checked entry could admit.
      def self.dangerous_exact_ward?(capability)
        cap = normalize_capability(capability)
        return false if cap.empty?

        tokens = cap.split(/\s+/)
        return false if tokens.size < 2
        return false if interpreter_entry?(cap) && !script_path_token?(tokens)

        true
      end

      # True iff any token (beyond the command word itself) reads as a
      # repo-relative script path. Surrounding single/double quotes are
      # stripped first, so "'bin/watch.sh'" (the -c payload token in
      # "sh -c 'bin/watch.sh'") counts, while a quoted code fragment such
      # as "\"bin/x.rb\"'" inside an -e payload does not match the pattern
      # (its leading quote survives the single-quote strip and fails \A).
      def self.script_path_token?(tokens)
        tokens.drop(1).any? do |token|
          stripped = token.delete_prefix("'").delete_suffix("'")
          stripped = stripped.delete_prefix('"').delete_suffix('"')
          stripped.match?(SCRIPT_PATH_PATTERN)
        end
      end

      # Builds a broker from live operator config (the REPL operator-only
      # gates read config per request so a mid-session !config set applies
      # with zero restart). audit is any object responding to log_audit.
      def self.from_config(config, audit: nil, prompt: nil)
        new(
          mode: Rubik::Config.get(config, "security.approval_mode", "deny"),
          envelope: Array(Rubik::Config.get(config, "security.auto_approve", [])),
          audit: audit,
          prompt: prompt
        )
      end

      # Resolves the embedder-supplied UI_APPROVAL coeffect callable from a
      # shell-like object (issue #1255): the real Shell and CommandContext
      # expose it via runtime_manager.context; a minimal embedder facade may
      # expose #context directly or be a runtime context itself. Duck-typed
      # on purpose — security/ must not require repl/ or runtime/ (component
      # DAG) — and the shell argument is overloaded (sandbox drivers pass
      # dialect strings like "bash"), which simply resolves to nil here.
      # Fail-closed: any resolution error means no callback.
      def self.ui_approval_callback(shell)
        return nil if shell.nil?

        ctx = nil
        if shell.respond_to?(:runtime_manager)
          manager = shell.runtime_manager
          ctx = manager.context if manager.respond_to?(:context)
        end
        ctx ||= shell.context if shell.respond_to?(:context)
        ctx ||= shell if shell.respond_to?(:get)
        return nil unless ctx

        callback = Rubik::Coeffects.get(ctx, Rubik::Coeffects::UI_APPROVAL)
        callback.respond_to?(:call) ? callback : nil
      rescue StandardError
        nil
      end

      # Maps a UI_APPROVAL return value onto the broker's answer vocabulary
      # ("y"/"yes" approve, anything else denies): booleans normalize like
      # Confirmations (true -> "y"), nil/blank -> fail-closed "n".
      def self.normalize_ui_approval_answer(answer)
        return "n" if answer.nil?
        return (answer ? "y" : "n") if [true, false].include?(answer)

        normalized = answer.to_s.strip.downcase
        normalized.empty? ? "n" : normalized
      end

      # The sanctioned interactive prompt callable (invariant c): wraps the
      # Rubik::UI::Approvals keypress seam, hard fail-closed to "n" when the
      # UI is unavailable. There is deliberately NO auto-select branch.
      # Issue #1255: when the shell's runtime context provides a UI_APPROVAL
      # coeffect (non-TTY embedder hosts), the question routes there first —
      # the same coeffect Confirmations#ask_yes_no honors — and only falls
      # back to the TTY keypress seam when no callable resolves.
      # Issue #1372: TerminalGuard#wake! raises WakeSignal (< Interrupt) on the
      # reader thread; a signal raised just before @collecting began can land on
      # this seam. Its callers (ApprovalFlow -> CommandGate, !config, !model) have
      # NO Confirmations retry loop above them, so re-raising would surface as a
      # fake ^C cancel while swallowing it as "n" would turn a wake into a
      # denial decision without user input. Re-ask locally instead, bounded:
      # wake! refuses while @collecting / !@reading so the REPL can deliver at
      # most one signal here, and the cap keeps embedder-host callbacks from
      # looping (fail-closed "n" once exhausted, never raw propagation).
      def self.keypress_prompt(shell)
        return ->(_question) { "n" } if shell.nil?

        theme = (shell.respond_to?(:ui_theme) && shell.ui_theme) ||
                (shell.respond_to?(:theme) && shell.theme) ||
                (defined?(Rubik::UI::Theme) ? Rubik::UI::Theme.new : nil)
        lambda do |question|
          wake_retries = 0
          begin
            callback = ui_approval_callback(shell)
            answer = if callback
                       begin
                         normalize_ui_approval_answer(callback.call(question, default: "n"))
                       rescue Interrupt => e
                         raise if wake_signal?(e)

                         "n"
                       rescue StandardError
                         "n"
                       end
                     elsif defined?(Rubik::UI::Approvals)
                       Rubik::UI::Approvals.keypress_yes_no(shell, question, theme: theme, default: "n")
                     else
                       "n"
                     end
            answer
          rescue Interrupt => e
            raise unless wake_signal?(e)

            wake_retries += 1
            if wake_retries > WAKE_PROMPT_RETRY_LIMIT
              Rubik::Log.warn_once(:broker_wake_prompt_cap, :security, "WakeSignal repeated during approval prompt; failing closed")
              next "n"
            end

            retry
          end
        end
      end

      # Defined? guard mirrors Rubik::UI::Approvals: security/ must not require
      # repl/ (component DAG), yet WakeSignal may be loaded in the process.
      def self.wake_signal?(error)
        defined?(Rubik::REPL::WakeSignal) && error.is_a?(Rubik::REPL::WakeSignal)
      end
      private_class_method :wake_signal?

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

      # Instance delegator kept for callers holding a broker instance.
      def script_path_token?(tokens)
        self.class.script_path_token?(tokens)
      end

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
