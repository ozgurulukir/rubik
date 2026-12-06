# frozen_string_literal: true

require "json"

module Rubik
  module Buffer
    # Issue #811 step 4: a crash-recoverable apply intent log. Multi-file
    # apply! is explicitly non-transactional (the #146 partial-progress
    # contract), but that is only defensible if a crash leaves a durable
    # record of what was intended and what landed. The log is a JSONL file
    # under the snapshot storage dir (same validated per-project root as the
    # snapshots):
    #
    #   {"op":"begin","paths":[...]}   intended path set, written before the loop
    #   {"op":"commit","path":"..."}   one line per completed atomic write
    #   {"op":"finish"}                the loop completed
    #
    # On boot, an incomplete log (a "begin" with no later "finish") signals an
    # interrupted apply; SnapshotStore#recover_interrupted_apply rolls the
    # pre-apply snapshot forward to a consistent on-disk state and clears it.
    class ApplyIntentLog
      FILE = "apply-intent.jsonl"

      def initialize(storage_dir)
        @path = File.join(storage_dir, FILE)
      end

      def begin!(paths, root_dir:)
        record = JSON.generate({ "op" => "begin", "paths" => paths,
                                 "root_dir" => root_dir, "ts" => Time.now.utc.iso8601 })
        File.binwrite(@path, "#{record}\n")
      end

      # The workspace root recorded at begin! — recovery restores the snapshot
      # files relative to it. nil when no begin record exists.
      def root_dir
        return nil unless File.exist?(@path)

        record = File.readlines(@path).find { |line| !line.strip.empty? }
        record ? JSON.parse(record)["root_dir"] : nil
      rescue JSON::ParserError
        nil
      end

      def commit!(path)
        File.open(@path, "a") do |f|
          f.write("#{JSON.generate({ 'op' => 'commit', 'path' => path })}\n")
          f.flush
          begin
            f.fsync
          rescue StandardError, ScriptError
            nil
          end
        end
      end

      def finish!
        File.open(@path, "a") { |f| f.write("#{JSON.generate({ 'op' => 'finish', 'ts' => Time.now.utc.iso8601 })}\n") }
      end

      # True when the log's last record is not "finish" — an apply began but
      # never completed (a crash or a mid-loop raise).
      def incomplete?
        return false unless File.exist?(@path)

        last = File.readlines(@path).reverse.find { |line| !line.strip.empty? }
        return false unless last

        JSON.parse(last)["op"] != "finish"
      rescue JSON::ParserError
        true
      end

      def clear!
        FileUtils.rm_f(@path)
      end
    end
  end
end
