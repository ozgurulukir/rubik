# frozen_string_literal: true

require "tty-prompt"
require_relative "interrupt_handler"

module Rubik
  module UI
    # Interactive agent/fiber board (`!agents`, the Antigravity /agents
    # counterpart): lists runtime fibers with state and current activity,
    # then offers an arrow-key detail view (state history, coeffect
    # dependencies, orchestrator progress, Omega accumulator depth).
    # Falls back to a static listing for pipes and tests.
    module Panel
      STATE_GLYPHS = {
        active: "🟢",
        pending: "⏳",
        failed: "🔴",
        disposed: "⚫",
        unloaded: "⚪"
      }.freeze

      module_function

      def render(shell, theme)
        fibers = shell.runtime_manager&.fibers || {}
        if fibers.empty?
          shell.output.puts "No registered fiber/agent."
          return
        end

        shell.output.puts "=== Agent / Fiber Panel ==="
        rows = fibers.values.sort_by { |f| STATE_ORDER[f.state] || 99 }
        rows.each do |fiber|
          shell.output.puts detail_line(fiber, theme)
        end

        return unless interactive?(shell)

        choice = select_fiber(shell, rows, theme)
        show_fiber_detail(shell, choice, theme) if choice
      end

      def detail_line(fiber, theme)
        glyph = STATE_GLYPHS[fiber.state] || "❔"
        activity = current_activity(fiber)
        name_col = Capability.strip_ansi(fiber.name.to_s).ljust(24)
        "#{glyph} #{theme.paint(name_col, fiber.state == :active ? :accent : :dim)} #{activity}"
      end

      def current_activity(fiber)
        inst = fiber.instance
        if inst.respond_to?(:step_count)
          depth = fiber.sub_context ? " · Ω#{fiber.sub_context.disposable_count}" : ""
          "step #{inst.step_count}/#{inst.max_steps}#{depth}"
        elsif fiber.state == :failed
          "error: #{Capability.strip_ansi(fiber.last_error&.message.to_s)[0, 50]}"
        else
          deps = fiber.inject
          deps.empty? ? "-" : "coeffects: #{deps.join(', ')}"
        end
      end

      def select_fiber(shell, rows, _theme)
        prompt = Approvals.build_prompt(shell)
        choices = rows.map { |f| { name: "#{STATE_GLYPHS[f.state]} #{Capability.strip_ansi(f.name.to_s)}", value: f } }
        choices << { name: "← exit", value: nil }
        prompt.select("Select a fiber for details:") do |menu|
          choices.each { |c| menu.choice c[:name], c[:value] }
        end
      rescue Interrupt
        Rubik::UI::InterruptHandler.restore_console_after_interrupt
        nil
      rescue StandardError
        nil
      end

      def show_fiber_detail(shell, fiber, theme)
        inst = fiber.instance
        shell.output.puts
        shell.output.puts theme.paint("── #{Capability.strip_ansi(fiber.name.to_s)} ──", :bold)
        shell.output.puts "  State       : #{STATE_GLYPHS[fiber.state]} #{fiber.state}"
        shell.output.puts "  Coeffects   : #{fiber.inject.join(', ')}"
        shell.output.puts "  Ω depth     : #{fiber.sub_context ? fiber.sub_context.disposable_count : 0}"
        if inst.respond_to?(:step_count)
          shell.output.puts "  Step        : #{inst.step_count}/#{inst.max_steps}"
          shell.output.puts "  Token       : #{inst.total_tokens.inspect}" if inst.respond_to?(:total_tokens)
        end
        shell.output.puts "  Last error  : #{Capability.strip_ansi(fiber.last_error&.message.to_s)}" if fiber.last_error
        shell.output.puts theme.paint("  (press enter to return to the panel)", :dim)
      end

      def interactive?(shell)
        Capability.interactive?(input: shell.input, output: shell.output)
      end

      STATE_ORDER = { active: 0, pending: 1, failed: 2, disposed: 3, unloaded: 4 }.freeze
    end
  end
end
