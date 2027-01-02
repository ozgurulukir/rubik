# frozen_string_literal: true

require_relative "interrupt_handler"
require_relative "../shell_sync"

module Rubik
  module UI
    # Colorized unified-diff viewer for `!diff`: added/removed lines carry a
    # color-blind safe cyan/red pair (never green-vs-red), hunk headers blue.
    # The +/- signs stay in the text, so color is never the only channel.
    # On interactive consoles a follow-up single-keypress menu offers apply.
    # Non-TTY runs keep the plain diff byte-for-byte (tests, pipes, session
    # replay).
    module DiffViewer
      module_function

      def render(shell, theme, diff_text)
        return if diff_text.to_s.empty?

        require_relative "../redactor" unless defined?(Rubik::Redactor)
        clean_diff = Capability.strip_ansi(Rubik::Redactor.redact(diff_text.to_s))

        if theme.color?
          shell.output.puts colorize(clean_diff, theme)
        else
          shell.output.puts clean_diff
        end

        offer_actions(shell, theme) if interactive?(shell)
      end

      def colorize(diff_text, theme)
        diff_text.lines.map do |line|
          stripped = line.chomp
          styled =
            if stripped.start_with?("+++", "---", "===")
              theme.paint(stripped, :bold)
            elsif stripped.start_with?("@@")
              theme.paint(stripped, :info)
            elsif stripped.start_with?("+")
              theme.paint(stripped, :added)
            elsif stripped.start_with?("-")
              theme.paint(stripped, :removed)
            else
              theme.paint(stripped, :dim)
            end
          "#{styled}\n"
        end.join
      end

      # Single-key follow-up. Never raw #gets: mixing plain gets with the line editor
      # wedges the prompt on Windows (see Confirmations) — tty-prompt's
      # keypress uses the same raw-mode path as every other UI surface.
      def offer_actions(shell, theme)
        prompt = Approvals.build_prompt(shell)
        shell.input.iflush if shell.input.respond_to?(:iflush)
        key = prompt.keypress(theme.paint("  a: apply (!apply) · q or enter: exit ", :dim))
        apply_all(shell) if key.to_s.strip.downcase == "a"
      rescue Interrupt
        Rubik::UI::InterruptHandler.restore_console_after_interrupt
      rescue StandardError => e
        # apply! fails loud on containment breaks and IO errors — the user
        # pressed "a", so the verdict must reach them, not vanish here.
        shell.output.puts "\n[Error] Apply failed: #{e.message}"
      end

      def apply_all(shell)
        applied = shell.buffer_manager.apply!
        if applied.empty?
          shell.output.puts "No changes left to apply."
        else
          Rubik::ShellSync.call(shell, applied)
          shell.output.puts "Applied: #{applied.join(', ')}"
        end
      end

      def interactive?(shell)
        Capability.interactive?(input: shell.input, output: shell.output)
      end
    end
  end
end
