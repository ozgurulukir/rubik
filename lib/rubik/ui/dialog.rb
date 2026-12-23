# frozen_string_literal: true

require "tty-prompt"
require_relative "capability"
require_relative "frame"
require_relative "theme"
require_relative "../repl/interrupt_handler"

module Rubik
  module UI
    # Interactive question and decision dialog for the human operator (Plan 92).
    # Presents single-choice and multi-choice menus with clean ANSI/VT100 cards
    # and handles keyboard interrupts gracefully.
    class Dialog
      attr_reader :shell, :theme

      def initialize(shell: nil, theme: nil, prompt: nil)
        @shell = shell
        @theme = theme || Theme.for(shell&.output || $stdout, shell&.config)
        @prompt = prompt
      end

      # Prompts the user with a single-choice question.
      #
      # @param question [String] Question text
      # @param options [Array<String>] List of selectable options
      # @param allow_custom [Boolean] Whether to provide a free-text write-in option
      # @return [String, Symbol] Selected answer, custom string, or :cancelled
      def ask_single(question, options, allow_custom: true)
        return :non_interactive unless interactive?

        render_card(question, multi: false)
        p = build_prompt
        choices = options.map { |opt| Capability.strip_ansi(opt.to_s) }.uniq
        choices << "Other (write-in response)" if allow_custom

        answer = p.select("Select an option:", choices, filter: true, per_page: 10)
        if answer == "Other (write-in response)"
          custom = p.ask("Your answer:")
          # An empty write-in is "no selection" — never bind the
          # model-authored first option as the user's choice (#559).
          custom.to_s.strip.empty? ? nil : "Other (write-in): #{custom.strip}"
        else
          answer
        end
      rescue Interrupt, StandardError
        :cancelled
      ensure
        restore_console
      end

      # Prompts the user with a multi-choice question.
      #
      # @param question [String] Question text
      # @param options [Array<String>] List of selectable options
      # @return [Array<String>, Symbol] Array of selected answers, or :cancelled
      def ask_multi(question, options)
        return :non_interactive unless interactive?

        render_card(question, multi: true)
        p = build_prompt
        answers = p.multi_select("Select options (Space: toggle, Enter: confirm):",
                                 options.map { |opt| Capability.strip_ansi(opt.to_s) }.uniq, filter: true, per_page: 10)
        # An empty confirmation means no selection, not the first option (#559).
        answers
      rescue Interrupt, StandardError
        :cancelled
      ensure
        restore_console
      end

      # True when the input/output streams are interactive TTYs.
      def interactive?
        return true if @prompt # Injected prompt for test mockability

        inp = @shell&.input || $stdin
        out = @shell&.output || $stdout
        Capability.interactive?(input: inp, output: out)
      end

      private

      def render_card(question, multi: false)
        return unless @shell&.output

        # The question is model-authored; strip CSI/OSC escapes before they
        # are painted (issue #592) — Frame.draw strips only for width
        # measurement, so raw sequences would reach the terminal.
        safe_question = Capability.strip_ansi(question.to_s)
        subtitle = multi ? "Multi-Select (Space: Select/Deselect · Enter: Confirm)" : "Single-Select (Arrow keys: Navigate · Enter: Confirm)"
        card = Frame.draw(
          [@theme.paint(safe_question, :bold), @theme.paint(subtitle, :dim)],
          theme: @theme,
          title: @theme.paint("#{@theme.glyph(:action)} AGENT QUESTION", :accent)
        )
        @shell.output.puts(card)
      end

      def build_prompt
        return @prompt if @prompt

        out = Capability.unwrap_tee(@shell&.output) || $stdout
        TTY::Prompt.new(input: @shell&.input || $stdin, output: out)
      end

      def restore_console
        Rubik::REPL::InterruptHandler.restore_console_after_interrupt
      rescue StandardError
        nil
      end
    end
  end
end
