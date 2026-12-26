# frozen_string_literal: true

require "find"
require_relative "diff"

module Rubik
  module Buffer
    # Read-only disk view helpers (working-tree enumeration and unified diffs)
    # for Buffer::Manager.
    class WorkingTree
      def initialize(root_dir:, buffer_keys:, dirty_entries:, disk:)
        @root_dir = root_dir
        @buffer_keys = buffer_keys
        @dirty_entries = dirty_entries
        @disk = disk
      end

      # Returns list of all known files in the buffer and on disk within root_dir.
      # The disk walk happens OUTSIDE the monitor (review 2026-09-17, Finding 4):
      # a full-tree Dir.glob under the lock used to block every concurrent
      # buffer operation on large repos. We snapshot the in-buffer keys under
      # the lock, glob without it, then merge — results may be a few ms stale
      # for callers that only need a fuzzy-match candidate list.
      def all_files
        buffer_keys = @buffer_keys.call
        return buffer_keys unless File.directory?(@root_dir)

        disk_files = begin
          files = []
          root_size = @root_dir.bytesize
          Find.find(@root_dir) do |path|
            next if path.bytesize == root_size

            rel = path.byteslice((root_size + 1)..-1)
            rel = rel.tr("\\", "/") if File::ALT_SEPARATOR

            if rel == ".git" || rel.start_with?(".git/")
              Find.prune if File.directory?(path)
              next
            end

            next if File.directory?(path)

            files << rel
          end
          files
        rescue SystemCallError
          []
        end
        (buffer_keys + disk_files).uniq
      end

      def diff_all
        snapshot = @dirty_entries.call

        diffs = snapshot.map do |rel_path, new_content|
          full_path = File.expand_path(rel_path, @root_dir)
          orig_content = File.exist?(full_path) ? @disk.read_file_content(full_path) : ""
          Diff.unified_diff(rel_path, orig_content, new_content)
        end

        diffs.join("\n")
      end
    end
  end
end
