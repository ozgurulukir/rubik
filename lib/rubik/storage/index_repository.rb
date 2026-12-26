# frozen_string_literal: true

require "fileutils"
require "json"
require_relative "../platform"
require_relative "layout"

module Rubik
  module Storage
    # Central index.json snapshot reading, index-lock preflight, and
    # best-effort flock-guarded index updates for Storage::Store.
    class IndexRepository
      # File::NOFOLLOW is POSIX-only; on Windows the advisory-flock guard
      # remains and only the symlink refusal is unavailable.
      LOCK_NOFOLLOW = defined?(File::NOFOLLOW) ? File::NOFOLLOW : 0

      def self.snapshot(root)
        path = Layout.index_path(File.expand_path(root.to_s))
        empty = { "version" => 1, "updated_at" => nil, "projects" => {} }
        return empty unless File.exist?(path)

        raw = JSON.parse(File.read(path, encoding: "UTF-8").scrub)
        return empty unless raw.is_a?(Hash)

        # A hand-edited index must not turn the next touch into a TypeError
        # after the entity rows are already committed (issue #692).
        projects = raw["projects"].is_a?(Hash) ? raw["projects"] : {}
        raw.merge("projects" => projects)
      rescue JSON::ParserError, Errno::ENOENT
        empty
      end

      def initialize(root:, project:, project_dir:, snapshot_reader: nil)
        @root = root
        @project = project
        @project_dir = project_dir
        @snapshot_reader = snapshot_reader || ->(r) { self.class.snapshot(r) }
      end

      # Fail fast on an unsafe index lock path BEFORE any entity bytes are
      # committed: a symlinked lock must raise here, not after the row is on
      # disk where a retry would mint a duplicate (issue #692).
      def preflight_lock!
        lock_path = "#{Layout.index_path(@root)}.lock"
        FileUtils.mkdir_p(File.dirname(lock_path))
        File.open(lock_path, File::RDWR | File::CREAT | LOCK_NOFOLLOW, 0o600, &:close)
      rescue SystemCallError => e
        raise if e.is_a?(Errno::ELOOP)

        Rubik::Log.warn(:storage,
                        "index lock preflight failed for '#{@project}' (#{e.class}: #{e.message}); continuing (index is best-effort)")
      end

      # Best-effort central index update guarded by flock on <index_path>.lock.
      # Entity/meta writes are already committed; index failures never raise.
      def touch(meta)
        path = Layout.index_path(@root)
        lock_path = "#{path}.lock"
        FileUtils.mkdir_p(File.dirname(lock_path))
        File.open(lock_path, File::RDWR | File::CREAT | LOCK_NOFOLLOW, 0o600) do |lock|
          lock.flock(File::LOCK_EX)
          begin
            snapshot = @snapshot_reader.call(@root)
            snapshot["projects"][@project] = {
              "path" => @project_dir,
              "entity_counts" => meta.fetch("counts", {}).dup,
              "created_at" => (snapshot["projects"][@project] || {})["created_at"] || meta["created_at"],
              "updated_at" => meta["updated_at"]
            }
            snapshot["updated_at"] = meta["updated_at"]
            Rubik::Platform.atomic_write(path, JSON.pretty_generate(snapshot))
          ensure
            lock.flock(File::LOCK_UN)
          end
        end
      rescue StandardError => e
        Rubik::Log.warn(:storage,
                        "index update failed for '#{@project}' (#{e.class}: #{e.message}) — entity data is committed; index retries on the next write")
      end
    end
  end
end
