# frozen_string_literal: true

require "json"
require "time"
require_relative "../platform"
require_relative "layout"

module Rubik
  module Storage
    # Persistence, corrupt/non-object degradation & quarantine, canonical/legacy
    # path selection, ref validation/assignment, and meta/counts reconciliation
    # for meta.json inside Storage::Store.
    class MetaStore
      def initialize(project_dir:, record_repository:, legacy_project_dir: nil, types: Store::TYPES)
        @project_dir = project_dir
        @legacy_project_dir = legacy_project_dir
        @record_repository = record_repository
        @types = types
      end

      def load_meta(quarantine: false)
        path = readable_meta_path
        return {} unless path

        parsed = JSON.parse(File.read(path, encoding: "UTF-8").scrub)
        return parsed if parsed.is_a?(Hash)

        # Valid JSON that is not an object (hand edit: "[]", "42", null)
        # wedges every meta consumer exactly like a parse error — allocate_row,
        # refs, summary and alias resolution all index into it. Degrade the
        # same way: warn, quarantine on write paths, return {} (issue #764;
        # the index_snapshot non-Hash hardening precedent).
        degrade_meta(path, quarantine, "non-object meta.json (#{parsed.class})")
      rescue JSON::ParserError
        degrade_meta(path, quarantine, "corrupt meta.json")
      rescue Errno::ENOENT
        {}
      end

      # Degrade to {} on read (pinned), but preserve the unreadable bytes so a
      # later save cannot silently erase every ref/count (issue #692). Only
      # write paths quarantine: a read must not mutate the filesystem.
      def degrade_meta(path, quarantine, detail)
        suffix = quarantine ? "; original quarantined" : ""
        Rubik::Log.warn(:storage, "#{path}: #{detail} — refs and counts reset#{suffix}")
        quarantine_corrupt_meta(path) if quarantine
        {}
      end

      # Canonical meta wins; a legacy bare-basename store is only consulted
      # when the canonical file does not exist (issue #715). A corrupt file is
      # quarantined at the path actually read, never at the other one.
      def readable_meta_path
        canonical = Layout.meta_path(@project_dir)
        return canonical if File.exist?(canonical)

        return nil unless @legacy_project_dir

        legacy_meta = Layout.meta_path(@legacy_project_dir)
        return nil unless File.exist?(legacy_meta)

        Rubik::Log.warn_once([:store_meta, legacy_meta], :storage,
                             "reading legacy meta #{legacy_meta} (canonical #{canonical} missing)")
        legacy_meta
      end

      def quarantine_corrupt_meta(path)
        # Keep the first corrupt copy; a repeated corruption must not overwrite
        # the evidence an operator is about to inspect.
        File.rename(path, "#{path}.corrupt") unless File.exist?("#{path}.corrupt")
      rescue SystemCallError => e
        Rubik::Log.warn(:storage, "could not quarantine corrupt meta #{path} (#{e.class}: #{e.message})")
      end

      def save_meta(meta)
        meta["created_at"] ||= Time.now.utc.iso8601
        Rubik::Platform.atomic_write(Layout.meta_path(@project_dir),
                                     JSON.pretty_generate(meta))
      end

      def validate_ref_name!(name)
        # One ref-name guard for BOTH alias-creation paths (issue #602):
        # put(ref:) previously skipped the validation set_ref enforces, so
        # an alias with separators/unicode could reach meta.json and yield a
        # permanently unreadable refs route.
        name = name.to_s
        raise ArgumentError, "invalid ref name '#{name}'" unless name.match?(Store::REF_PATTERN)
        # "memory.7" resolves as tip.satır before aliases are tried, so the
        # alias would be unreachable and Vakanuvis.upsert would mint a
        # duplicate row — refuse it at the write boundary (issue #764).
        raise ArgumentError, "ref name '#{name}' shadows the type.row lookup form and would never resolve as an alias" if name.match?(Store::TYPE_ROW_REF_PATTERN)

        name
      end

      def set_ref(meta, name, id)
        name = validate_ref_name!(name)

        refs = (meta["refs"] ||= {})
        refs[name] = id
        meta["updated_at"] = Time.now.utc.iso8601
      end

      def reconcile_canonical_meta!(meta, written_type:)
        next_row = {}
        existing_next_row = meta.fetch("next_row", {})
        @types.each do |t|
          next unless t == written_type || File.exist?(Layout.entities_path(@project_dir, t))

          next_row[t] = existing_next_row[t] if existing_next_row.key?(t)
        end
        meta["counts"] = {}
        meta["next_row"] = next_row
      end

      # Counts mirror the rows on disk, never a stale counter from meta.
      def reconcile_counts_from_disk!(meta)
        counts = @types.each_with_object({}) do |type, acc|
          # Only canonical rows count; a legacy fallback is a read-only view.
          path = Layout.entities_path(@project_dir, type)
          next unless File.exist?(path)

          acc[type] = @record_repository.count_records_at(type, path)
        end
        meta["counts"] = counts
      end

      # Reads both the meta cursor and on-disk rows so degraded/corrupt meta
      # cannot reuse an existing row and evict data (issue #562).
      def allocate_row(meta, records, type)
        rows = (meta["next_row"] ||= {})
        disk_max = records.map { |r| r["row"].to_i }.max || 0
        row = [rows[type].to_i, disk_max].max + 1
        raise ArgumentError, "row #{row} already exists in #{type}; refusing to overwrite" if records.any? { |r| r["row"].to_i == row }

        rows[type] = row
        meta["updated_at"] = Time.now.utc.iso8601
        row
      end
    end
  end
end
