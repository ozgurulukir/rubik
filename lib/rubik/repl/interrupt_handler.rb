# frozen_string_literal: true

require "reline"

module Rubik
  module REPL
    # Encapsulates Ctrl+C (SIGINT) handling for the interactive REPL loop.
    #
    # On Windows, Reline's default interrupt behavior can leave the line editor
    # in a wedged state after a Ctrl+C: the next prompt neither echoes input nor
    # honors EOF (Ctrl+D / Ctrl+Z), so the REPL appears frozen and cannot be
    # exited. This module installs a SIGINT handler that raises Interrupt (so a
    # running command -- orchestrator loop, HTTP call -- aborts promptly and
    # Reline's own teardown restores console mode) and provides a best-effort
    # line-editor reset to recover an unresponsive prompt.
    module InterruptHandler
      # Install a SIGINT handler that raises Interrupt, returning the previous
      # handler so the caller can restore it on exit. Reline captures this trap
      # as its @old_trap and calls it, so the Interrupt propagates out of
      # Reline.readline cleanly.
      def self.install
        Signal.trap("INT") { raise Interrupt }
      end

      # Restore a previously captured SIGINT handler (value from .install).
      def self.restore(prev_handler)
        Signal.trap("INT", prev_handler) if prev_handler
      end

      # Run a block with the Interrupt-raising SIGINT handler installed, always
      # restoring the previous handler and the console afterwards. Usage:
      #   Rubik::REPL::InterruptHandler.with_handler { ... loop body ... }
      def self.with_handler
        prev = install
        yield
      ensure
        restore(prev)
        restore_console_after_interrupt
      end

      # Best-effort reset of Reline's line editor and console state after an interrupt.
      # Resetting the editor drops any half-entered buffer and clears IOGate
      # input/output buffers so control bytes don't bleed into the next prompt.
      def self.restore_console_after_interrupt
        return unless defined?(Reline)

        if Reline.respond_to?(:line_editor) && (le = Reline.line_editor)
          begin
            if le.respond_to?(:reset)
              # reline's released signature varies across versions (reset(prompt='', encoding: ...) vs reset(prompt=''))
              begin
                enc = (Reline.respond_to?(:encoding_system) ? Reline.encoding_system : Encoding.default_external)
                le.reset("", encoding: enc)
              rescue ArgumentError
                begin
                  le.reset("")
                rescue ArgumentError
                  le.reset
                end
              end
            elsif le.respond_to?(:reset_line)
              le.reset_line
            end
          rescue StandardError
            nil
          end
        end

        if defined?(Reline::IOGate) && (io = Reline::IOGate)
          # Clear internal buffers so unconsumed control characters/interrupt bytes don't bleed into next prompt
          begin
            if io.instance_variable_defined?(:@output_buf) && (buf = io.instance_variable_get(:@output_buf)).is_a?(Array)
              buf.clear
            end
            if io.instance_variable_defined?(:@input_buf) && (buf = io.instance_variable_get(:@input_buf)).is_a?(Array)
              buf.clear
            end
            io.instance_variable_set(:@hsg, nil) if io.instance_variable_defined?(:@hsg)
          rescue StandardError
            nil
          end
        end
      rescue StandardError => e
        # Best-effort by design — but the blanket method-level rescue must
        # not hide real bugs in the restore logic itself; the granular
        # rescues above stay silent on purpose.
        Rubik::Log.debug(:repl, "[Repl] console restore after interrupt failed: #{e.class}: #{e.message}")
        nil
      end
    end
  end
end
