# frozen_string_literal: true

require "json"
require "fileutils"
require "time"
require_relative "../log"

module Rubik
  module Buffer
    # Issue #811 step 4: a crash-recoverable apply intent log. Multi-file
    # apply! is explicitly non-transactional (the #146 partial-progress
    # contract), but that is only defensible if a crash leaves a durable
    # record of what was intended and what landed. The log is a JSONL file
    # under the snapshot storage dir (same validated per-project root as the
    # snapshots):
    #
    #   {"op":"begin","paths":[...],"snapshot_id":"...","pid":123}
    #   {"op":"commit","path":"..."}    one line per completed atomic write
    #   {"op":"skip"/"conflict","path":"..."}  not written (external change)
    #   {"op":"finish"}                 the apply exited at the Ruby level
    #
    # Only a hard crash (SIGKILL/power loss — no `ensure` runs) leaves the log
    # without a trailing "finish". SnapshotStore#recover_interrupted_apply then
    # replays the recorded pre-apply snapshot's intended, unsettled paths.
    class ApplyIntentLog
      FILE = "apply-intent.jsonl"
      SETTLED_OPS = ["commit", "skip", "conflict"].freeze

      def initialize(storage_dir)
        @path = File.join(storage_dir, FILE)
      end

      def begin!(paths, root_dir:, snapshot_id: nil)
        record = JSON.generate({ "op" => "begin", "paths" => Array(paths).map(&:to_s),
                                 "root_dir" => root_dir, "snapshot_id" => snapshot_id,
                                 "pid" => Process.pid, "ts" => Time.now.utc.iso8601 })
        File.open(@path, "wb") do |f|
          f.write("#{record}\n")
          sync(f)
        end
      end

      # The workspace root recorded at begin! — recovery restores the snapshot
      # files relative to it. nil when no begin record exists.
      def root_dir
        first_record&.dig("root_dir")
      end

      # The pre-apply snapshot id recorded at begin!. Recovery must restore
      # exactly this snapshot; a missing id means no known-good restore point.
      def snapshot_id
        first_record&.dig("snapshot_id")
      end

      # The intended path set (the apply target), used to avoid replaying
      # dirty files the caller never asked to apply.
      def intended_paths
        Array(first_record&.dig("paths"))
      end

      def commit!(path)
        append("commit", "path" => path)
      end

      def skip!(path)
        append("skip", "path" => path)
      end

      def conflict!(path)
        append("conflict", "path" => path)
      end

      def finish!
        append("finish", "ts" => Time.now.utc.iso8601)
      end

      # Paths the apply already disposed of (written, skipped or conflicted).
      # Recovery must never rewrite these: a skip/conflict preserved an
      # external modification that a replay would clobber.
      def settled_paths
        records.filter_map { |record| record["path"] if SETTLED_OPS.include?(record["op"]) }
      end

      # True when the log's last record is not "finish" — an apply began but
      # never completed (a hard crash; Ruby-level failures write finish!).
      def incomplete?
        return false unless File.exist?(@path)

        last = records.last
        return false unless last

        last["op"] != "finish"
      rescue JSON::ParserError
        true
      end

      # Recover only when the log is incomplete AND its owning process is gone.
      # A live peer process (or another manager in this process) may be
      # mid-apply; replaying under it would corrupt its writes.
      def recoverable?
        return false unless incomplete?

        pid = first_record&.dig("pid")
        return true if pid.nil? || pid == Process.pid

        !process_alive?(pid)
      end

      def clear!
        FileUtils.rm_f(@path)
      end

      private

      def records
        return [] unless File.exist?(@path)

        File.readlines(@path).filter_map do |line|
          next if line.strip.empty?

          begin
            JSON.parse(line)
          rescue JSON::ParserError
            nil
          end
        end
      end

      def first_record
        records.find { |record| record["op"] == "begin" }
      end

      def append(op, fields)
        File.open(@path, "a") do |f|
          f.write("#{JSON.generate({ 'op' => op }.merge(fields))}\n")
          sync(f)
        end
      end

      def sync(file)
        file.flush
        file.fsync
      rescue StandardError, ScriptError
        nil
      end

      def process_alive?(pid)
        Process.kill(0, pid)
        true
      rescue Errno::ESRCH
        false
      rescue Errno::EPERM
        true
      end
    end
  end
end
