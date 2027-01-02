# frozen_string_literal: true

module Rubik
  module UI
    # Encapsulates Ctrl+C (SIGINT) handling for the interactive REPL loop.
    #
    # On Windows, the default interrupt behavior can leave the line editor in
    # a wedged state after a Ctrl+C: the next prompt neither echoes input nor
    # honors EOF (Ctrl+D / Ctrl+Z), so the REPL appears frozen and cannot be
    # exited. This module installs a SIGINT handler that raises Interrupt (so a
    # running command -- orchestrator loop, HTTP call -- aborts promptly and
    # the line editor's own teardown restores console mode) and delegates the
    # best-effort console restore to the front-end adapter wired by the
    # composition root.
    module InterruptHandler
      @console_adapter = nil

      class << self
        # The console-touching adapter registered by the composition root
        # (REPL::Shell); nil in headless/embedder processes.
        attr_accessor :console_adapter
      end

      # Install a SIGINT handler that raises Interrupt, returning the previous
      # handler so the caller can restore it on exit. The line editor captures
      # this trap as its @old_trap and calls it, so the Interrupt propagates
      # cleanly out of a blocked read.
      def self.install
        Signal.trap("INT") { raise Interrupt }
      end

      # Restore a previously captured SIGINT handler (value from .install).
      def self.restore(prev_handler)
        Signal.trap("INT", prev_handler) if prev_handler
      end

      # Run a block with the Interrupt-raising SIGINT handler installed, always
      # restoring the previous handler and the console afterwards. Usage:
      #   Rubik::UI::InterruptHandler.with_handler { ... loop body ... }
      def self.with_handler
        prev = install
        yield
      ensure
        restore(prev)
        restore_console_after_interrupt
      end

      # Best-effort console restore after an interrupt. All line-editor
      # signature fallbacks and private buffer purging live in the adapter.
      def self.restore_console_after_interrupt
        @console_adapter&.reset_after_interrupt
      end
    end
  end
end
