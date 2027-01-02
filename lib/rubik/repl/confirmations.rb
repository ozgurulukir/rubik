# frozen_string_literal: true

require_relative "console_io_errors"
require_relative "reline_adapter"
require_relative "terminal_guard"

module Rubik
  module REPL
    # Interactive confirmation helpers mixed into Shell so every y/n prompt
    # (max-steps continue, !plan approval) routes through the line editor with
    # one consistent notion of "interactive". Mixing raw #gets with the line
    # editor wedges the prompt on Windows, so all confirmations live here.
    module Confirmations
      include LineEditorAccess

      # Asks a yes/no question. Non-interactive contexts (tests, piped IO,
      # test-capture tees) short-circuit to the default answer WITHOUT
      # reading input. Returns the downcased answer String ("y"/"n"/...) so
      # call sites keep their %w[y yes evet] handling. Ctrl+C, EOF, or a bare
      # Enter all select the default answer instead of unwinding the loop.
      def ask_yes_no(prompt, default: "n")
        # Issue #985: Unicode trim (NBSP included) via the wire-edge leaf —
        # invalid bytes count as "" instead of raising on downcase.
        default_answer = Rubik::LLM::ToolCallId.trim_unicode_whitespace(default.to_s).to_s.downcase
        approval_cb = ui_approval_callback
        return invoke_ui_approval(approval_cb, prompt, default_answer) if approval_cb
        return default_answer unless interactive_input?

        # Fast single-key approval on color-capable TTYs (UI::Approvals);
        # plain terminals keep the classic line prompt. Both paths
        # run under with_collecting + with_reading so reactive wakes cannot
        # auto-answer a pending confirmation prompt (#754, #1118).
        begin
          return run_guarded_prompt { Rubik::UI::Approvals.keypress_yes_no(self, prompt, default: default_answer, theme: @ui_theme) } if @ui_theme&.color?

          hint = default_answer.start_with?("y") ? "[Y/n]" : "[y/N]"
          answer = begin
            run_guarded_prompt { line_editor.read_line("#{prompt} #{hint}: ", false) }
          rescue StandardError => e
            raise unless ConsoleIoErrors.transient?(e)

            ConsoleIoErrors.log_once(:confirmation_readline, e)
            nil
          end
          answer = default_answer if answer.nil? # EOF (Ctrl+D/Ctrl+Z) or stale console -> default
          # Issue #985: NBSP-padded "yes" counts, invalid counts as blank
          # ("" -> default below, fail-closed) instead of raising.
          answer = Rubik::LLM::ToolCallId.trim_unicode_whitespace(answer.to_s).to_s.downcase
          answer.empty? ? default_answer : answer
        rescue Interrupt => e
          # A late WakeSignal (raised just before @collecting began) must never
          # be consumed as a confirmation default: re-ask the same prompt.
          # wake! refuses while @collecting, so only the single in-flight
          # signal can land here; a genuine Ctrl+C keeps the default semantics.
          retry if e.is_a?(Rubik::REPL::WakeSignal)

          Rubik::UI::InterruptHandler.restore_console_after_interrupt
          ConsoleIoErrors.notice_write(:confirmation_interrupt_echo) { @output.puts "^C" }
          default_answer
        end
      end

      def run_guarded_prompt(&reader)
        if @terminal_guard.respond_to?(:with_reading)
          if @terminal_guard.respond_to?(:with_collecting)
            @terminal_guard.with_collecting { @terminal_guard.with_reading(&reader) }
          else
            @terminal_guard.with_reading(&reader)
          end
        else
          reader.call
        end
      end

      # True only when the Shell is attached to a live interactive console.
      # A TeeIO wrapping REAL output (production command capture: its StringIO
      # target makes test_capture? true) still counts as interactive; only
      # tees whose every target is a StringIO (test harness) do not.
      def ui_approval_callback
        ctx = @runtime_manager&.context
        return nil unless ctx.respond_to?(:get)

        cb = Rubik::Coeffects.get(ctx, Rubik::Coeffects::UI_APPROVAL)
        cb.respond_to?(:call) ? cb : nil
      end

      def invoke_ui_approval(callback, prompt, default_answer)
        res = callback.call(prompt, default: default_answer)
        return default_answer if res.nil?
        return (res ? "y" : "n") if [true, false].include?(res)

        ans = Rubik::LLM::ToolCallId.trim_unicode_whitespace(res.to_s).to_s.downcase
        ans.empty? ? default_answer : ans
      end

      def interactive_input?
        return false if ENV["RUBIK_TEST"] == "1"

        out = @output
        if out.is_a?(TeeIO)
          real_targets = out.targets.compact.grep_v(StringIO)
          return false if real_targets.empty?

          out = real_targets.first
        end
        return false if out.is_a?(StringIO)
        return false if out.respond_to?(:test_capture?) && out.test_capture?

        input = @input || $stdin
        input.respond_to?(:tty?) && input.tty?
      end
    end
  end
end
