# frozen_string_literal: true

require "json"

module Rubik
  module Storage
    # Shared lenient JSONL row reader. Long-horizon artifact files are
    # newline-delimited JSON that must tolerate torn rows (a crash between
    # an append and its durable write): blank lines are skipped, invalid
    # UTF-8 bytes are scrubbed per line, and malformed JSON yields nil
    # instead of raising — the caller decides whether to quarantine, count
    # or ignore the raw line. Only JSON::ParserError is swallowed; IO
    # errors propagate to the caller.
    module Jsonl
      module_function

      # Yields (parsed_row_or_nil, raw_stripped_line) for every non-blank
      # line and returns the number of skipped (non-object) rows.
      def each_row(path)
        skipped = 0
        File.foreach(path, encoding: "UTF-8") do |line|
          # Scrub before strip: String#strip raises on invalid byte
          # sequences, so a torn row must be scrubbed first or it crashes
          # the reader instead of being skipped. Scrub is content-identical
          # on already-valid strings.
          stripped = line.scrub.strip
          next if stripped.empty?

          parsed = begin
            JSON.parse(stripped)
          rescue JSON::ParserError
            nil
          end
          parsed = nil unless parsed.is_a?(Hash)
          yield(parsed, stripped)
          skipped += 1 unless parsed
        end
        skipped
      end
    end
  end
end
