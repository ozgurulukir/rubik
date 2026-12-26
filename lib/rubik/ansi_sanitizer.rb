# frozen_string_literal: true

module Rubik
  # Core leaf for stripping ANSI/C1 escape sequences and non-layout C0 control
  # bytes from model- and tool-controlled text before it reaches a terminal.
  #
  # Public input contract for {.strip}:
  # - Non-String values (e.g. +nil+, +Integer+, +Symbol+) are returned as-is.
  # - Non-UTF-8 or invalid UTF-8 strings are scrubbed to valid UTF-8 prior to
  #   matching so malformed byte sequences never raise +ArgumentError+.
  # - Layout whitespace (+\t+, +\n+, +\r+) is preserved.
  module AnsiSanitizer
    # Every escape family model/tool text can smuggle into a terminal.
    # Longer sequences come first so a bare ESC/C1 fallback cannot eat only
    # the introducer and leave the parameters behind (issue #700).
    ANSI_ESCAPE_RE = %r{
      \e\][^\a\e]*(?:\a|\e\\|\z|(?=\e))                                       # OSC (7-bit), incl. bare-ESC terminator
      | \u009d[^\a\u009c]*(?:\a|\u009c|\z)                                    # OSC (8-bit)
      | (?:\e[PX^_]|\u0090|\u0098|\u009e|\u009f)[^\e\u009c]*(?:\e\\|\u009c|\z) # DCS SOS PM APC
      | (?:\e\[|\u009b)[0-?]*[ -/]*[@-~]                                      # CSI 7 or 8 bit
      | \e[()*+-][\x20-\x7e]                                                  # charset selection
      | \e[0-~]                                                               # two-byte ESC controls
      | [\e\u0080-\u009f]                                                     # leftover ESC or C1
    }x

    # C0 controls that render as nothing or overstrike (NUL, BEL, BS, VT,
    # FF, DEL, ...). Tab, newline and carriage return keep their layout
    # meaning, so they survive sanitization.
    CONTROL_CHARS_RE = /[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]/

    # Fast-path probe for anything {.strip} must rewrite.
    STRIP_TARGET_RE = /[\e\u0080-\u009f\x00-\x08\x0b\x0c\x0e-\x1f\x7f]/

    module_function

    # Strips ANSI escape sequences and non-layout control bytes from +str+.
    # Returns non-String inputs unchanged.
    def strip(str)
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
  end
end
