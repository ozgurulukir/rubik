# frozen_string_literal: true

module Rubik
  module Tools
    # Byte-preserving replacement over a CRLF-normalized view of a file
    # (issue #677): untouched lines keep their exact line endings.
    module LineEndingPreserver
      class << self
        # Maps each normalized character to the raw index where it started:
        # a CRLF pair collapses to one LF but maps to the CR, so a normalized
        # range [a, b) covers exactly raw[a...raw_index[b]].
        def normalize(raw)
          norm = (+"").force_encoding(raw.encoding)
          raw_index = []
          size = raw.length
          i = 0
          while i < size
            if raw[i] == "\r" && raw[i + 1] == "\n"
              norm << "\n"
              raw_index << i
              i += 2
            else
              norm << raw[i]
              raw_index << i
              i += 1
            end
          end
          raw_index << size
          [norm, raw_index]
        end

        # Replaces matches inside a normalized range, copying every other
        # raw byte unchanged.
        def replace_in_range(raw, norm, raw_index, range_start, range_end, target, insert_text, allow_multiple)
          pieces = []
          cursor = 0
          search_from = range_start
          while (idx = norm.index(target, search_from))
            break if idx + target.length > range_end

            pieces << raw[cursor...raw_index[idx]]
            pieces << insert_text
            cursor = raw_index[idx + target.length]
            search_from = idx + target.length
            break unless allow_multiple
          end
          pieces << raw[cursor..]
          pieces.join
        end
      end
    end
  end
end
