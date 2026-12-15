# frozen_string_literal: true

module Rubik
  module REPL
    # Interactive confirmation helpers mixed into Shell so every y/n prompt
    # (max-steps continue, !plan approval) routes through Reline with one
    # consistent notion of "interactive". Mixing raw #gets with Reline wedges
    # the prompt on Windows, so all confirmations live here.
    module Confirmations
      # Asks a yes/no question. Non-interactive contexts (tests, piped IO,
      # test-capture tees) short-circuit to the default answer WITHOUT
      # reading input. Returns the downcased answer String ("y"/"n"/...) so
      # call sites keep their %w[y yes evet] handling. Ctrl+C, EOF, or a bare
      # Enter all select the default answer instead of unwinding the loop.
      def ask_yes_no(prompt, default: "n")
        # Issue #985: Unicode trim (NBSP included) via the wire-edge leaf —
        # invalid bytes count as "" instead of raising on downcase.
        default_answer = Rubik::LLM::ToolCallId.trim_unicode_whitespace(default.to_s).to_s.downcase
        return default_answer unless interactive_input?

        # Fast single-key approval on color-capable TTYs (UI::Approvals);
        # plain terminals keep the classic Reline line prompt.
        return Rubik::UI::Approvals.keypress_yes_no(self, prompt, default: default_answer, theme: @ui_theme) if @ui_theme&.color?

        hint = default_answer.start_with?("y") ? "[Y/n]" : "[y/N]"
        # #684: route even the plain-terminal fallback through the guard so a
        # background notice arriving mid-prompt clears the line and redisplays
        # it instead of landing before the cursor.
        # Issue #754: reading + empty buffer is exactly what safe_wakeup!
        # treats as idle — a wake landing on the y/n prompt injected an Enter
        # and auto-answered the spurious default (the !plan approval,
        # !plugin delete and the boot wizard ask all default "n": a spurious
        # decline). The confirmation is a collecting state (paste-collection
        # semantics): the wake waits for the next regular prompt.
        reader = -> { @reline.readline("#{prompt} #{hint}: ", false) }
        answer = if @terminal_guard.respond_to?(:with_reading)
                   if @terminal_guard.respond_to?(:with_collecting)
                     @terminal_guard.with_collecting { @terminal_guard.with_reading(&reader) }
                   else
                     @terminal_guard.with_reading(&reader)
                   end
                 else
                   reader.call
                 end
        answer = default_answer if answer.nil? # EOF (Ctrl+D/Ctrl+Z) -> default
        # Issue #985: NBSP-padded "yes" counts, invalid counts as blank
        # ("" -> default below, fail-closed) instead of raising.
        answer = Rubik::LLM::ToolCallId.trim_unicode_whitespace(answer.to_s).to_s.downcase
        answer.empty? ? default_answer : answer
      rescue Interrupt
        Rubik::REPL::InterruptHandler.restore_console_after_interrupt
        @output.puts "^C"
        default_answer
      end

      # True only when the Shell is attached to a live interactive console.
      # A TeeIO wrapping REAL output (production command capture: its StringIO
      # target makes test_capture? true) still counts as interactive; only
      # tees whose every target is a StringIO (test harness) do not.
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
