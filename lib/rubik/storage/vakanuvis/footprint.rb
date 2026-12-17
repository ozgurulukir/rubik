# frozen_string_literal: true

require "digest"

module Rubik
  module Storage
    module Vakanuvis
      module DistillGate
        # Incremental compile-footprint cache (issue #1044). The gate's dirty
        # flag is polled on every flush; a full re-read of every record on each
        # poll turned a session of n events into O(n²) store reads. Cache one
        # tuple per record and recompute only rows whose Store#version changed
        # (or that appeared/disappeared). Output stays byte-identical to the
        # original full scan, so digest replay is unaffected.
        class Footprint
          TYPES = ["memory", "wiki", "note"].freeze

          def initialize
            @rows = {}
          end

          # One list pass per type; `store.get` only for changed rows.
          def compute(store)
            present = {}
            result = TYPES.flat_map do |type|
              summaries = store.list(type: type).sort_by(&:id)
              summaries.each { |summary| present[[type, summary.id]] = true }
              refresh_rows(store, type, summaries)
              summaries.map { |summary| @rows[[type, summary.id]][:tuple] }
            end
            @rows.delete_if { |key, _| !present.key?(key) }
            result
          end

          private

          def refresh_rows(store, type, summaries)
            summaries.each do |summary|
              key = [type, summary.id]
              cached = @rows[key]
              version = summary.respond_to?(:version) ? summary.version : nil
              next if cached && version && cached[:version] == version

              @rows[key] = { version: version, tuple: tuple_for(store, type, summary) }
            end
          end

          # Byte-for-byte the original Gate#footprint row computation.
          def tuple_for(store, type, summary)
            record = store.get(type: type, id: summary.id)
            return [type, summary.id, nil] unless record

            hash = record["hash"]
            if type == "note" && (Vocabulary::ANNAL_TAGS - Array(record["tags"])).empty?
              body = record["body"].to_s.lines.grep_v(/\A- \[\d+\] turn .*\(event=turn\.\d+\.[^)]*\)\s*\z/)
              body = body.reject { |line| line.strip == AnnalWriter::TRIM_MARKER }.join.rstrip
              hash = Digest::SHA256.hexdigest([record["title"], body, record["tags"], record["links"]].to_json)
            end
            [type, summary.id, hash, record["status"]]
          end
        end
      end
    end
  end
end
