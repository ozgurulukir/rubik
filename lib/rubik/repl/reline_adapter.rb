# frozen_string_literal: true

require "reline"
require_relative "../log"
require_relative "console_io_errors"

module Rubik
  module REPL
    # Single boundary between the interactive REPL and the Reline line editor
    # (issue #1374). All third-party private-API access — line-editor reset
    # signature fallbacks, rendered-screen-cache clearing, IOGate buffer
    # purging and paste-state duck-typing — lives here. REPL flows talk only to
    # this narrow contract; the Shell (composition root) wires one instance per
    # session and registers it with Rubik::UI::InterruptHandler.
    #
    # Console fault *policy* (transient classification, bounded retry, crash-log
    # persistence, give-up line) stays in the REPL layer (InputLoop +
    # ConsoleIoErrors): this adapter owns the console *mechanism* only, and
    # never rescues Interrupt/WakeSignal so callers keep their cancellation and
    # wake semantics.
    #
    # Migrating REPL turn submission, cancellation and approval/notice events
    # onto this contract (same tests as the headless-core client) is tracked in
    # follow-up #1392.
    class RelineAdapter
      attr_reader :impl

      # Composition-root helper for shell-less entrypoints (`rubik connect`):
      # registers the console-restore adapter only when none is present, so an
      # already-registered REPL shell adapter (or injected test double) is never
      # clobbered. Idempotent across repeated calls.
      def self.register_if_unset(impl = Reline)
        Rubik::UI::InterruptHandler.console_adapter ||= wrap(impl)
      end

      # Accepts either a line-editor implementation / test double or an
      # existing adapter, so injected doubles and composition-root wiring use
      # one entry point. Avoids Class#=== / is_a? on third-party test doubles.
      def self.wrap(impl)
        impl.class == self ? impl : new(impl) # rubocop:disable Style/ClassEqualityComparison -- duck-typed doubles may override is_a?
      end

      def initialize(impl)
        @impl = impl
      end

      # --- Reading (Interrupt / WakeSignal propagate untouched) ---
      def read_line(prompt, add_history)
        @impl.readline(prompt, add_history)
      end

      # Restored-prompt continuation: the { true } block tells the multiline
      # reader that every line is confirmed; adapter owns that library detail.
      def read_restored_line(prompt)
        @impl.readmultiline(prompt, false) { true }
      end

      def line_buffer_supported?
        @impl.respond_to?(:line_buffer)
      end

      def line_buffer
        @impl.respond_to?(:line_buffer) ? @impl.line_buffer : nil
      end

      # --- Prefill hook for restored prompts ---
      # Saves the previous hook, chains insertion ahead of it, and restores the
      # previous hook on exit (including on exception/cancellation). The restore
      # failure is logged narrowly so it cannot mask an in-flight WakeSignal or
      # Interrupt raised by the block (issue #1374).
      def with_prefill(text)
        previous = @impl.pre_input_hook
        @impl.pre_input_hook = lambda do
          previous&.call
          @impl.insert_text(text)
        end
        yield
      ensure
        begin
          @impl.pre_input_hook = previous if defined?(previous)
        rescue StandardError => e
          ConsoleIoErrors.log_once(:restored_prompt_dispose, e)
        end
      end

      # --- Display ---
      def redisplay
        @impl.redisplay if @impl.respond_to?(:redisplay)
      end

      # Clears the cached rendered screen before redrawing so async notices do
      # not leave stale prompt fragments on the terminal.
      def redisplay_cleanly
        le = @impl.line_editor if @impl.respond_to?(:line_editor)
        le.send(:clear_rendered_screen_cache) if le.respond_to?(:clear_rendered_screen_cache, true)
        redisplay
      rescue StandardError
        nil
      end

      # --- Paste state (IOGate duck-typing lives here) ---
      def pasting?
        gate = gate_object
        return false unless gate.respond_to?(:in_pasting?)

        gate.in_pasting? == true
      rescue StandardError
        false
      end

      # --- History ---
      def history
        return nil unless @impl.respond_to?(:const_defined?) && @impl.const_defined?(:HISTORY, false)

        @impl::HISTORY
      end

      def clear_history
        history&.clear
      rescue StandardError
        nil
      end

      # --- Console restore after interrupt / wake / failed read ---
      # Best-effort by design: released line-editor versions differ in #reset
      # arity, and IOGate's private buffers are third-party internals. The
      # granular rescues stay silent; only a failure of the restore logic
      # itself is logged at debug level.
      def reset_after_interrupt
        reset_line_editor
        purge_gate_buffers
      rescue StandardError => e
        Rubik::Log.debug(:repl, "[Repl] console restore after interrupt failed: #{e.class}: #{e.message}")
        nil
      end

      private

      def gate_object
        return nil unless @impl.respond_to?(:const_defined?) && @impl.const_defined?(:IOGate)

        @impl::IOGate
      end

      def reset_line_editor
        return unless @impl.respond_to?(:line_editor) && (le = @impl.line_editor)

        begin
          if le.respond_to?(:reset)
            # Released signature varies across versions (reset('', encoding: ...)
            # vs reset('') vs reset).
            begin
              enc = (@impl.respond_to?(:encoding_system) ? @impl.encoding_system : Encoding.default_external)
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

      def purge_gate_buffers
        return unless (io = gate_object)

        begin
          # Clear internal buffers so unconsumed control bytes don't bleed into
          # the next prompt.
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
    end

    # Shared accessor for REPL mixins (and their minimal test hosts) that hold
    # @reline as the raw module/double. Always yields the adapter so callers
    # never need to know which side of the boundary they are on.
    module LineEditorAccess
      def line_editor
        wrap_line_editor(@reline)
      end

      def wrap_line_editor(impl)
        RelineAdapter.wrap(impl)
      end
    end
  end
end
