# frozen_string_literal: true

require "digest"

module Rubik
  module Buffer
    # Raw file IO and content hashing for Buffer::Manager.
    #
    # Preserves raw bytes (including CRLF line endings and invalid UTF-8
    # sequences) end-to-end: valid UTF-8 is re-tagged as UTF-8 for the text
    # pipeline while invalid sequences remain verbatim ASCII-8BIT so distinct
    # binary files hash differently and apply byte-identically.
    class DiskIO
      MAX_FILE_BYTES = 10 * 1024 * 1024

      def initialize(root_dir:, max_bytes: MAX_FILE_BYTES, too_large_error: nil)
        @root_dir = root_dir
        @max_bytes = max_bytes
        @too_large_error = too_large_error || FileTooLargeError
      end

      # File.binread keeps raw bytes (text-mode File.read would normalize
      # CRLF on Windows, issue #544). Valid UTF-8 bytes are re-tagged as
      # UTF-8 for the text pipeline; invalid sequences stay verbatim as
      # ASCII-8BIT instead of being scrubbed away, so distinct binary files
      # hash differently and apply byte-identically (issue #628).
      def read_file_content(full_path)
        size = File.size(full_path)
        raise @too_large_error, "Cannot read '#{full_path}': file exceeds the #{@max_bytes}-byte limit (#{size} bytes)." if size > @max_bytes

        raw = File.binread(full_path, @max_bytes) || +"".b
        text = raw.dup.force_encoding(Encoding::UTF_8)
        text.valid_encoding? ? text : raw
      end

      def disk_hash(rel_path)
        full_path = File.expand_path(rel_path, @root_dir)
        return nil unless File.file?(full_path)

        Digest::SHA256.hexdigest(read_file_content(full_path))
      rescue Errno::ENOENT, Errno::EACCES, Errno::EISDIR
        nil
      end
    end
  end
end
