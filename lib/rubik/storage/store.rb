# frozen_string_literal: true

require "digest"
require "monitor"
require "time"
require "fileutils"
require_relative "../platform"
require_relative "../uris"
require_relative "layout"
require_relative "jsonl"
require_relative "folding"
require_relative "ranking"
require_relative "search"
require_relative "record_repository"
require_relative "meta_store"
require_relative "index_repository"
require_relative "../tool_call_id"

module Rubik
  module Storage
    # Central virtual FS-DB store: rubik://storage/<project>/<type>/<id>.
    # Thread-safe via Monitor, cross-process serialized via project flock
    # (issue #692), lazy directory creation on first mutation.
    class Store
      TYPES = ["goal", "plan", "memory", "wiki", "transcript", "review", "note"].freeze
      # Omitted-field sentinel for put: nil/false are legitimate VALUES (issue #714).
      UNSET = Object.new.freeze
      ID_PATTERN = /\A([a-z]+)\.(\d+)\.([0-9a-f]{16})\z/
      HASH_PREFIX_MIN = 8
      REF_PATTERN = /\A[a-zA-Z0-9._-]+\z/
      # Reject type.row-shaped aliases at write boundary since resolve_record matches them first (issue #764).
      TYPE_ROW_REF_PATTERN = /\A[a-z]+\.\d+\z/
      LOCK_NOFOLLOW = IndexRepository::LOCK_NOFOLLOW

      # `version` rides along so consumers (vakanuvis footprint) can detect changes from a single list pass.
      Summary = Struct.new(:id, :row, :title, :status, :updated_at, :tags, :version, keyword_init: true)

      attr_reader :root, :project, :legacy_project

      def initialize(project:, root: Layout.storage_root, legacy_project: nil)
        @root = File.expand_path(root.to_s)
        @project = Layout.slugify(project)
        @legacy_project = legacy_project.nil? ? nil : Layout.slugify(legacy_project)
        @monitor = Monitor.new
        @records = RecordRepository.new(
          project_dir: project_dir,
          legacy_project_dir: legacy_project_dir
        )
        @meta = MetaStore.new(
          project_dir: project_dir,
          legacy_project_dir: legacy_project_dir,
          record_repository: @records
        )
        @index = IndexRepository.new(
          root: @root,
          project: @project,
          project_dir: project_dir,
          snapshot_reader: ->(r) { self.class.index_snapshot(r) }
        )
      end

      def project_dir
        Layout.project_dir(@root, @project)
      end

      # Legacy bare-basename store (issue #715): read-only fallback until migrated.
      def legacy_project_dir
        return nil if @legacy_project.nil? || @legacy_project == @project

        Layout.project_dir(@root, @legacy_project)
      end

      def uri_for(type, id)
        Rubik::Uris.storage_entity(project: @project, type: type, id: id)
      end

      # Create or update an entity. Omitted fields on update-by-id inherit
      # existing values unless replace: true (issue #714).
      def put(type:, title: UNSET, body: UNSET, tags: UNSET, links: UNSET, status: UNSET, id: nil, ref: nil, replace: false)
        type = type.to_s.downcase
        raise ArgumentError, "unknown entity type '#{type}' (valid: #{TYPES.join(', ')})" unless TYPES.include?(type)

        if title.equal?(UNSET)
          raise ArgumentError, "title is required" if id.nil? || replace
        elsif Rubik::ToolCallId.trim_unicode_whitespace(title.to_s).to_s.empty? # Issue #985: invalid counts as blank
          raise ArgumentError, "title is required"
        end

        now = Time.now.utc.iso8601
        @monitor.synchronize do
          with_project_lock do
            # Validate index lock before committing any bytes (issue #692).
            @index.preflight_lock!
            meta = load_meta(quarantine: true)
            records = @records.load_records(type)
            existing = id && resolve_record(records, id.to_s, meta)
            raise ArgumentError, "entity '#{id}' not found in #{type}" if id && !existing

            effective_title, effective_body, effective_tags, effective_links, effective_status =
              effective_fields(existing, replace, title: title, body: body, tags: tags, links: links, status: status)

            record =
              if existing
                existing.merge(
                  "title" => effective_title.to_s, "body" => effective_body.to_s,
                  "tags" => normalize_tags(effective_tags), "links" => normalize_links(effective_links),
                  "status" => effective_status.to_s,
                  "hash" => content_hash(type, effective_title, effective_body, effective_tags, effective_links),
                  "version" => existing["version"].to_i + 1, "updated_at" => now
                )
              else
                row = @meta.allocate_row(meta, records, type)
                hash = content_hash(type, effective_title, effective_body, effective_tags, effective_links)
                { "id" => "#{type}.#{row}.#{hash[0, 16]}", "type" => type, "project" => @project,
                  "row" => row, "hash" => hash, "title" => effective_title.to_s, "body" => effective_body.to_s,
                  "tags" => normalize_tags(effective_tags), "links" => normalize_links(effective_links),
                  "status" => effective_status.to_s, "version" => 1, "created_at" => now, "updated_at" => now }
              end

            records = records.reject { |r| r["row"] == record["row"] } << record
            ensure_project_dirs
            @meta.validate_ref_name!(ref) if ref
            # Rows commit before meta/refs/counts so a failed write cannot leave a dangling ref.
            write_records(type, records.sort_by { |r| r["row"].to_i })
            @meta.set_ref(meta, ref, record["id"]) if ref
            @meta.reconcile_canonical_meta!(meta, written_type: type)
            @meta.reconcile_counts_from_disk!(meta)
            @meta.save_meta(meta)
            @index.touch(meta)
            record.dup
          end
        end
      end

      # Resolution order: full id -> type.row -> bare row -> hash prefix (>= 8 hex) -> alias (refs).
      def get(type:, id:)
        type = type.to_s.downcase
        return nil unless TYPES.include?(type)

        @monitor.synchronize do
          resolve_record(@records.load_records(type), id.to_s, load_meta)
        end
      end

      def list(type: nil)
        @monitor.synchronize do
          resolve_types(type).flat_map { |t| @records.load_records(t) }
                             .sort_by { |r| [r["type"].to_s, r["row"].to_i] }
                             .map { |r| summary_of(r) }
        end
      end

      # Token-AND search across title/body/tags (issue #473); returns [type, row]-sorted records.
      def search(query:, type: nil)
        tokens = Search.tokens(query)
        return [] if tokens.empty?

        @monitor.synchronize do
          matched = resolve_types(type).flat_map do |t|
            records = @records.load_records(t)
            haystacks = @records.haystacks_for(t, records)
            Search.matching_indices(records, haystacks, tokens).map { |i| records[i] }
          end
          matched.sort_by { |r| [r["type"].to_s, r["row"].to_i] }
        end
      end

      # BM25-lite ranked search with field bonuses (issue #99 P2/P3); require_all: false relaxes to OR.
      def search_ranked(query:, type: nil, require_all: true)
        tokens = Search.tokens(query)
        return [] if tokens.empty?

        @monitor.synchronize do
          corpus = resolve_types(type).filter_map do |t|
            records = @records.load_records(t)
            next if records.empty?

            haystacks = @records.haystacks_for(t, records)
            folded_fields = @records.folded_fields_for(t, records)
            { records: records, haystacks: haystacks, folded_fields: folded_fields,
              has: tokens.map { |token| haystacks.map { |h| h.include?(token) } } }
          end
          return [] if corpus.empty?

          Ranking.rank(tokens: tokens, corpus: corpus, require_all: require_all)
        end
      end

      def set_ref(name, id)
        name = name.to_s
        raise ArgumentError, "invalid ref name '#{name}'" unless name.match?(REF_PATTERN)

        @monitor.synchronize do
          with_project_lock do
            meta = load_meta(quarantine: true)
            target = TYPES.lazy.map { |t| resolve_record(@records.load_records(t), id.to_s, meta) }
                          .find(&:itself)
            raise ArgumentError, "entity '#{id}' not found in any type" unless target

            @meta.set_ref(meta, name, target["id"])
            ensure_project_dirs
            @meta.save_meta(meta)
            { "ref" => name, "id" => target["id"], "uri" => uri_for(target["type"], target["id"]) }
          end
        end
      end

      def refs
        @monitor.synchronize do
          load_meta.fetch("refs", {}).dup
        end
      end

      def delete(type:, id:)
        type = type.to_s.downcase
        return nil unless TYPES.include?(type)

        @monitor.synchronize do
          with_project_lock do
            @index.preflight_lock!
            meta = load_meta(quarantine: true)
            records = @records.load_records(type)
            target = resolve_record(records, id.to_s, meta)
            return nil unless target

            remaining = records.reject { |r| r["row"] == target["row"] }
            meta["refs"] = meta.fetch("refs", {}).reject { |_k, v| v == target["id"] }
            # Meta commits before rows; counts stay behind until rows land.
            @meta.reconcile_canonical_meta!(meta, written_type: type)
            @meta.save_meta(meta)
            write_records(type, remaining)
            @meta.reconcile_counts_from_disk!(meta)
            @meta.save_meta(meta)
            @index.touch(meta)
            target
          end
        end
      end

      def project_summary
        @monitor.synchronize do
          meta = load_meta
          summary = {
            "project" => @project, "path" => project_dir,
            "entity_counts" => @records.effective_counts,
            "created_at" => meta["created_at"], "updated_at" => meta["updated_at"],
            "refs" => meta.fetch("refs", {}).dup
          }
          if legacy_project_dir
            summary["legacy_project"] = @legacy_project
            summary["legacy_path"] = legacy_project_dir
            summary["legacy_fallback_types"] = @records.legacy_fallback_types
          end
          summary
        end
      end

      # Read-only diagnostics for !storage doctor (issue #833).
      def doctor
        @monitor.synchronize do
          {
            "project" => @project,
            "path" => project_dir,
            "legacy_project" => @legacy_project,
            "legacy_path" => legacy_project_dir,
            "types" => @records.doctor_types
          }
        end
      end

      def self.index_snapshot(root)
        IndexRepository.snapshot(root)
      end

      def index_snapshot
        self.class.index_snapshot(@root)
      end

      private

      def summary_of(record)
        Summary.new(id: record["id"], row: record["row"].to_i, title: record["title"].to_s,
                    status: record["status"].to_s, updated_at: record["updated_at"].to_s,
                    tags: Array(record["tags"]).dup, version: record["version"].to_i)
      end

      def effective_fields(existing, replace, title:, body:, tags:, links:, status:)
        if existing && !replace
          [title.equal?(UNSET) ? existing["title"].to_s : title,
           body.equal?(UNSET) ? existing["body"].to_s : body,
           tags.equal?(UNSET) ? existing["tags"] : tags,
           links.equal?(UNSET) ? existing["links"] : links,
           status.equal?(UNSET) ? existing["status"].to_s : status]
        else
          [title.equal?(UNSET) ? "" : title,
           body.equal?(UNSET) ? "" : body,
           tags.equal?(UNSET) ? [] : tags,
           links.equal?(UNSET) ? {} : links,
           status.equal?(UNSET) ? "active" : status]
        end
      end

      def resolve_record(records, selector, meta)
        # Issue #985: Unicode trim — invalid selector counts as missing rather than raising.
        selector = Rubik::ToolCallId.trim_unicode_whitespace(selector.to_s).to_s
        return nil if selector.empty?
        return records.find { |r| r["id"] == selector } if selector.match?(ID_PATTERN)

        if (m = selector.match(/\A([a-z]+)\.(\d+)\z/))
          type = m[1]
          row = m[2].to_i
          return records.find { |r| r["type"] == type && r["row"] == row }
        end
        if selector.match?(/\A\d+\z/)
          found = records.find { |r| r["row"].to_s == selector }
          return found if found
        end
        return records.find { |r| r["hash"].to_s.start_with?(selector.downcase) } if selector.match?(/\A[0-9a-f]{#{HASH_PREFIX_MIN},64}\z/i)

        refs = meta.fetch("refs", {})
        resolved_id = refs[selector]
        # Legacy stores doubled the transcript prefix ("subagent-subagent-...").
        resolved_id = refs["#{Rubik::Uris::TRANSCRIPT_REF_PREFIX}#{selector}"] if resolved_id.nil? && selector.start_with?(Rubik::Uris::TRANSCRIPT_REF_PREFIX)
        resolved_id ? records.find { |r| r["id"] == resolved_id } : nil
      end

      def content_hash(type, title, body, tags, links)
        canonical = {
          "type" => type.to_s, "title" => title.to_s, "body" => body.to_s,
          "tags" => normalize_tags(tags), "links" => normalize_links(links)
        }
        Digest::SHA256.hexdigest(Rubik::Platform.safe_json_generate(canonical))
      end

      # Fail-fast on non-string or invalid-UTF8 tags (issue #100 P1).
      def normalize_tags(tags)
        list = Array(tags)
        list.each do |tag|
          next if tag.is_a?(String)

          raise ArgumentError,
                "tags must be strings — got #{tag.class} (#{tag.inspect}). " \
                "Stringify the value before put, or pass an array of strings."
        end
        list.reject do |t|
          trimmed_tag = Rubik::ToolCallId.trim_unicode_whitespace(t)
          if trimmed_tag.nil?
            raise ArgumentError,
                  "tags must be valid UTF-8 strings — got invalid encoding for tag #{t.inspect}. " \
                  "Stringify the value before put, or pass an array of strings."
          end

          trimmed_tag.empty?
        end.uniq.sort
      end

      def normalize_links(links)
        links.to_h { |k, v| [k.to_s, v.to_s] }.sort.to_h
      end

      def ensure_project_dirs
        FileUtils.mkdir_p(Layout.store_dir(project_dir))
      end

      def load_meta(quarantine: false)
        @meta.load_meta(quarantine: quarantine)
      end

      def resolve_types(type)
        return TYPES.dup if type.nil?

        Array(type).map { |t| t.to_s.downcase }.select { |t| TYPES.include?(t) }
      end

      def readable_records_path(type)
        @records.readable_records_path(type)
      end

      def write_records(type, records)
        @records.write_records(type, records)
      end

      # Cross-process serialization of read-modify-write (issue #692).
      def with_project_lock
        ensure_project_dirs
        File.open(Layout.project_lock_path(project_dir), File::RDWR | File::CREAT | LOCK_NOFOLLOW, 0o600) do |lock|
          lock.flock(File::LOCK_EX)
          begin
            yield
          ensure
            lock.flock(File::LOCK_UN)
          end
        end
      end
    end
  end
end
