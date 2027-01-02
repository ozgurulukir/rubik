# frozen_string_literal: true

require "monitor"
require_relative "../ui/capability"
require_relative "console_io_errors"

module Rubik
  module REPL
    # Async wake that unwinds like Ctrl+C so Reline restores raw mode/echo.
    class WakeSignal < Interrupt; end

    # Guards Reline's input buffer and screen from async notices (Plan 105).
    class TerminalGuard
      include MonitorMixin

      QUIET_INBOX_LIMIT = 100 # #686: quiet stream session flush bound

      attr_accessor :quiet, :output, :reline

      def initialize(output: $stdout, reline: Reline, quiet: false)
        super()
        @output = output
        @reline = reline
        @quiet = quiet
        @reading = false
        @reader_thread = nil
        @wake_inflight = false
        @collecting = false
        @inbox = []
        @inbox_dropped = 0
        @write_monitor = Monitor.new
      end

      def reading?
        synchronize { @reading }
      end

      def with_reading
        synchronize do
          @reading = true
          @reader_thread = Thread.current
          @wake_inflight = false # a fresh read means any prior wake was handled
        end
        yield
      ensure
        synchronize do
          @reading = false
          @reader_thread = nil
        end
      end

      # Clear the wake claim around console restore so the next read can accept a fresh wake.
      def clear_wake_inflight
        synchronize { @wake_inflight = false }
      end

      def print_safe_notice(text, force: false)
        return false if text.nil? || text.to_s.empty?

        clean_text = Rubik::UI::Capability.strip_ansi(text.to_s).sub(/\A\n+/, "")
        buffered, reading = synchronize do
          if @quiet && !force
            @inbox << clean_text
            if @inbox.size > QUIET_INBOX_LIMIT
              @inbox.shift
              @inbox_dropped += 1
            end
            [true, false]
          else
            [false, @reading]
          end
        end
        return false if buffered

        write_notices([clean_text], reading: reading)
        true
      end

      def quiet?
        synchronize { @quiet }
      end

      def inbox
        synchronize { @inbox.dup }
      end

      def flush_notices!
        items, reading = synchronize do
          next [nil, false] if @inbox.empty? && @inbox_dropped.zero?

          drained = @inbox.dup
          dropped = @inbox_dropped
          @inbox.clear
          @inbox_dropped = 0
          [dropped.positive? ? ["…#{dropped} more notice(s) suppressed", *drained] : drained, @reading]
        end
        return false if items.nil?

        write_notices(items, reading: reading)
        true
      end

      # Plan 109 / #1372: reading with a blank line is the only wake-safe state.
      def idle_and_empty?
        synchronize do
          return false unless @reading

          unless @reline.respond_to?(:line_buffer)
            Rubik::Log.warn_once(:missing_line_buffer, :repl, "Reline double lacks line_buffer; reactive wake skipped")
            return false
          end
          @reline.line_buffer.to_s.strip.empty?
        end
      end

      # #1372: raise WakeSignal (< Interrupt) on the reader so Reline restores
      # raw mode/echo; claim the wake under the monitor before raising (#1389: log once).
      def wake!
        reader = synchronize do
          return false if @collecting || @wake_inflight || !idle_and_empty?

          thread = @reader_thread
          return false if thread.nil? || thread == Thread.current || !thread.alive?

          @wake_inflight = true # claim before raising outside the monitor; surplus wakes coalesce
          thread
        end
        reader.raise(WakeSignal)
        true
      rescue StandardError => e
        clear_wake_inflight
        ConsoleIoErrors.log_once(:wake, e)
        false
      end

      def with_collecting
        synchronize { @collecting = true }
        yield
      ensure
        synchronize { @collecting = false }
      end

      private

      # Terminal writes happen outside the monitor (issue #635).
      def write_notices(items, reading:)
        # Re-check under the monitor: with_reading does not hold it across the user's read (#635).
        effective_reading = reading && synchronize { @reading }
        ConsoleIoErrors.notice_write(:terminal_notice_write) do
          @write_monitor.synchronize do
            @output.print "\r\e[2K" if effective_reading
            items.each { |item| @output.puts item.to_s }
            redisplay_cleanly if effective_reading
            @output.flush if @output.respond_to?(:flush)
          end
        end
      end

      def redisplay_cleanly
        le = @reline.line_editor if @reline.respond_to?(:line_editor)
        le.send(:clear_rendered_screen_cache) if le.respond_to?(:clear_rendered_screen_cache, true)
        @reline.redisplay if @reline.respond_to?(:redisplay)
      rescue StandardError
        nil
      end
    end
  end
end
