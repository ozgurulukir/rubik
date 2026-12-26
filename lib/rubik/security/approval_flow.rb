# frozen_string_literal: true

require_relative "allowlist"
require_relative "approval_broker"
require_relative "classifier"
require_relative "errors"

module Rubik
  module Security
    # Workspace-trust recognition, dangerous-phase exact-envelope admission,
    # and interactive/mode-aware operator approval, extracted from CommandGate
    # (#1230). Reads live-reconfigurable root_dir/shell state via lambdas so
    # zero-restart updates on CommandGate take effect immediately, and invokes
    # CommandGate's un-bypassable catastrophic fallback regex before any
    # broker or prompt admission.
    class ApprovalFlow
      def initialize(approval_broker:, audit:, root_dir_reader:, shell_reader:, verify_fallback_regex:)
        @approval_broker = approval_broker
        @audit = audit
        @root_dir_reader = root_dir_reader
        @shell_reader = shell_reader
        @verify_fallback_regex = verify_fallback_regex
      end

      def workspace_trust_candidate_allowed?(cmd_str, ast = nil)
        return false if cmd_str.to_s.match?(Allowlist::RAW_ALLOWLIST_UNSAFE_PATTERN)

        root_dir = @root_dir_reader.call
        ast ||= begin
          Rubik::Security::Classifier.classify(cmd_str.to_s, root: root_dir)
        rescue StandardError, SystemStackError
          nil
        end
        return false unless ast
        return false if ast.respond_to?(:parse_warnings) && ast.parse_warnings.to_a.any?
        return false unless ast.respond_to?(:commands) && ast.commands.to_a.size == 1

        cmd = ast.commands.first
        return false if cmd.respond_to?(:inner_commands) && cmd.inner_commands && !cmd.inner_commands.empty?

        effective_root = root_dir || Dir.pwd
        return false unless defined?(Rubik::CLI::WorkspaceTrust) && Rubik::CLI::WorkspaceTrust.trusted?(effective_root)
        return false unless defined?(Rubik::Runtime::Discovery)

        Rubik::Runtime::Discovery.recognized_candidate?(cmd_str, root_dir: effective_root)
      end

      # Dangerous-phase envelope valve (#852): honours the operator envelope
      # ONLY in auto/allow mode (ask is deliberately excluded — an interactive
      # prompt for a dangerous-classified command would contradict the
      # phase's no-broker-reachability guidance) and ONLY for an exact,
      # ward-checked entry (see ApprovalBroker#dangerous_exact_match: exact
      # string, >=2 tokens, script-path token when interpreter-led). The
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

        @verify_fallback_regex.call(cmd_str)
        @audit.log_audit("allowed_command", command: cmd_str, reason: "approval_broker",
                                            phase: "dangerous",
                                            approver: (@approval_broker.mode == "auto" ? "maestro" : "policy"),
                                            envelope_prefix: entry)
        true
      end

      # True when an interactive approval prompt could actually be shown
      # (issue #805): the shell exposes interactive_input? and it is on.
      def interactive_input_available?(shell)
        effective_shell = shell || @shell_reader.call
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
          @verify_fallback_regex.call(cmd_str)
          return @approval_broker.admit?(cmd_str)
        end

        effective_shell = shell || @shell_reader.call
        interactive = interactive_input_available?(shell)

        if mode == "ask"
          @verify_fallback_regex.call(cmd_str)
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
        @verify_fallback_regex.call(cmd_str)

        question = "Allow unclassified command execution: '#{display_command(cmd_str)}'?"
        answer = ApprovalBroker.keypress_prompt(effective_shell).call(question)

        return false unless ["y", "yes"].include?(answer.to_s.downcase)

        @audit.log_audit("allowed_command", command: cmd_str, reason: "operator_interactive_approval")
        true
      end

      private

      def display_command(value)
        Rubik::Security.display_command(value)
      end
    end
  end
end
