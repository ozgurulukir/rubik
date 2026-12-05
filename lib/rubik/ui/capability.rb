# frozen_string_literal: true

require_relative "io_probe"

module Rubik
  module UI
    # Terminal capability detection: decides whether ANSI color, box-drawing
    # and live spinner surfaces may be used for a given IO target.
    #
    # Resolution order:
    #   1. RUBIK_TEST=1                     -> never (deterministic test output)
    #   2. NO_COLOR set                     -> never (https://no-color.org)
    #   3. CLICOLOR_FORCE set (not 0/false) -> always (CI with color-capable logs)
    #   4. ui.color config: always|never    -> explicit override
    #   5. output not a TTY                 -> never (pipe/redirect safety)
    #   6. TERM=dumb                        -> never
    #   7. Windows legacy conhost           -> try enabling VT, else never
    module Capability
      FALSY_ENV_VALUES = ["0", "false", "no", "off"].freeze

      # Every escape family model/tool text can smuggle into a terminal.
      # Longer sequences come first so a bare ESC/C1 fallback cannot eat only
      # the introducer and leave the parameters behind (issue #700).
      ANSI_ESCAPE_RE = %r{
        \e\][^\a\e]*(?:\a|\e\\|\z|(?=\e))                           # OSC (7-bit), incl. bare-ESC terminator
        | \u009d[^\a\u009c]*(?:\a|\u009c|\z)                       # OSC (8-bit)
        | (?:\e[PX^_]|\u0090|\u0098|\u009e|\u009f)[^\e\u009c]*(?:\e\\|\u009c|\z) # DCS SOS PM APC
        | (?:\e\[|\u009b)[0-?]*[ -/]*[@-~]                          # CSI 7 or 8 bit
        | \e[()*+-][\x20-\x7e]                              # charset selection
        | \e[0-~]                                                      # two-byte ESC controls
        | [\e\u0080-\u009f]                                          # leftover ESC or C1
      }x

      # C0 controls that render as nothing or overstrike (NUL, BEL, BS, VT,
      # FF, DEL, ...). Tab, newline and carriage return keep their layout
      # meaning, so they survive sanitization.
      CONTROL_CHARS_RE = /[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]/

      # Fast-path probe for anything strip_ansi must rewrite.
      STRIP_TARGET_RE = /[\e\u0080-\u009f\x00-\x08\x0b\x0c\x0e-\x1f\x7f]/

      module_function

      # Strips ANSI escape sequences from model- and tool-controlled text.
      # Invalid byte sequences are scrubbed first: matching an ESC next to an
      # invalid byte used to raise ArgumentError out of Renderer#render.
      def strip_ansi(str)
        return str unless str.is_a?(String)

        cleaned = if str.encoding == Encoding::UTF_8 && str.valid_encoding?
                    str
                  else
                    str.dup.force_encoding(Encoding::UTF_8).scrub
                  end
        return cleaned unless cleaned.match?(STRIP_TARGET_RE)

        # Drop escape families first, then overstrike/control bytes so a
        # backspaced payload cannot hide text on the terminal (issue #775).
        cleaned.gsub(ANSI_ESCAPE_RE, "").gsub(CONTROL_CHARS_RE, "")
      end

      # True when ANSI color output is allowed for `io` under `config`.
      def color?(io, config = nil)
        case resolve_mode(io, config)
        when :always then true
        when :never then false
        else
          real_io = unwrap_tee(io)
          real_io.respond_to?(:tty?) ? real_io.tty? : false
        end
      end

      # True when the target can animate a spinner line (real terminal only).
      def spinner?(io, config = nil)
        real_io = unwrap_tee(io)
        color?(io, config) && real_io.respond_to?(:tty?) && real_io.tty? && interactive_env?
      end

      def interactive_env?
        ENV["RUBIK_TEST"] != "1"
      end

      # True when both the input and the *real* output are interactive TTYs.
      # Single canonical interactivity predicate for UI surfaces: a TeeIO
      # wrapping a real terminal (REPL command capture) still counts as
      # interactive; pure StringIO captures and pipes never do.
      def interactive?(input:, output:)
        return false unless interactive_env?

        out_io = unwrap_tee(output)
        return false unless out_io

        input.respond_to?(:tty?) && input.tty? &&
          out_io.respond_to?(:tty?) && out_io.tty?
      end

      # Resolves the real terminal behind a tee-style output stream
      # (first target that is a live TTY); see Rubik::UI::IoProbe.
      def unwrap_tee(io)
        IoProbe.unwrap_tee(io)
      end

      def clicolor_force?
        val = ENV.fetch("CLICOLOR_FORCE", nil)
        return false if val.nil? || val.empty?

        !FALSY_ENV_VALUES.include?(val.downcase)
      end

      def resolve_mode(io, config)
        return :never if ENV["RUBIK_TEST"] == "1"
        return :never if ENV["NO_COLOR"] && !ENV["NO_COLOR"].to_s.empty?
        return :always if clicolor_force?

        cfg_mode = config&.fetch("ui.color", "auto").to_s.downcase if config
        return :always if cfg_mode == "always"
        return :never if cfg_mode == "never"

        return :never if ENV["TERM"] && ENV["TERM"].downcase == "dumb"

        real_io = unwrap_tee(io)
        return :never unless real_io.respond_to?(:tty?) && real_io.tty?

        enable_windows_virtual_terminal_if_needed
        :auto
      end

      # On legacy Windows consoles ANSI sequences are only rendered after
      # ENABLE_VIRTUAL_TERMINAL_PROCESSING is set on the output handle.
      # Modern terminals (Windows Terminal, WezTerm, Alacritty) already have
      # it on; this is a best-effort, failure-tolerant probe.
      def enable_windows_virtual_terminal_if_needed
        return unless Gem.win_platform?
        return if @vt_enabled

        @vt_enabled = begin
          require "fiddle"
          kernel32 = Fiddle.dlopen("kernel32.dll")
          get_std_handle = Fiddle::Function.new(kernel32["GetStdHandle"], [Fiddle::TYPE_LONG], Fiddle::TYPE_LONG)
          get_console_mode = Fiddle::Function.new(kernel32["GetConsoleMode"],
                                                  [Fiddle::TYPE_LONG, Fiddle::TYPE_VOIDP], Fiddle::TYPE_INT)
          set_console_mode = Fiddle::Function.new(kernel32["SetConsoleMode"],
                                                  [Fiddle::TYPE_LONG, Fiddle::TYPE_LONG], Fiddle::TYPE_INT)
          handle = get_std_handle.call(-11) # STD_OUTPUT_HANDLE
          mode_buf = [0].pack("L")
          ok = get_console_mode.call(handle, mode_buf)
          if ok != 0
            mode = mode_buf.unpack1("L")
            vt_flag = 0x0004 # ENABLE_VIRTUAL_TERMINAL_PROCESSING
            set_console_mode.call(handle, mode | vt_flag) != 0 if mode.nobits?(vt_flag)
          end
          true
        rescue StandardError
          false
        end
      end

      def reset_memoization!
        @vt_enabled = nil
      end
    end
  end
end
