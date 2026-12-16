# frozen_string_literal: true

require "json"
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
require_relative "../llm/tool_call_id"

module Rubik
  module Storage
    # Merkezi sanal FS-DB deposu: rubik://storage/<project>/<type>/<id>
    # adreslenebilir varlıklar (goal/plan/memory/wiki/transcript/review/note).
    #
    #   id      => "plan.3.9f86d081884c7d21" — tip + satır (row) + OLUŞTURMA
    #              anındaki içerik karmasının ilk 16 hexasi. Güncelleme id'yi
    #              korur (refs/linkler kopmaz), "hash" alanı güncel içeriği
    #              izler; row asla yeniden kullanılmaz.
    #   fiziki  => <root>/<project>/store/{meta.json,<type>.jsonl}
    #   indeks  => <root>/index.json (merkezi; proje sayıları + zaman damgaları)
    #
    # Tek kullanıcı CLI ölçeği: süreç içi Monitor ile thread-güvenli; proje
    # başına flock ile çapraz süreç yazımları da serileştirilir (issue #692).
    # index.json ayrı bir flock ile korunur ve yazım sonrası en iyi çabadır:
    # bir indeks hatası zaten tamamlanmış varlık verisini gölgelemez.
    # Yazmalar Platform.atomic_write ile tmp+rename; kurulum tembeldir —
    # ilk mutasyona kadar hiçbir dizin oluşturulmaz (standalone/test
    # kurulumu dosya sistemine dokunmaz).
    class Store
      TYPES = ["goal", "plan", "memory", "wiki", "transcript", "review", "note"].freeze
      # Omitted-field sentinel for put: nil/false are legitimate VALUES, so
      # presence cannot be inferred from falsiness (issue #714).
      UNSET = Object.new.freeze
      ID_PATTERN = /\A([a-z]+)\.(\d+)\.([0-9a-f]{16})\z/
      HASH_PREFIX_MIN = 8
      REF_PATTERN = /\A[a-zA-Z0-9._-]+\z/
      # resolve_record answers the tip.satır form BEFORE it consults aliases,
      # so an alias minted in that shape is permanently unreachable — reject
      # it at the ref write boundary (issue #764).
      TYPE_ROW_REF_PATTERN = /\A[a-z]+\.\d+\z/
      # File::NOFOLLOW is POSIX-only; on Windows the advisory-flock guard
      # remains and only the symlink refusal is unavailable.
      LOCK_NOFOLLOW = defined?(File::NOFOLLOW) ? File::NOFOLLOW : 0

      Summary = Struct.new(:id, :row, :title, :status, :updated_at, :tags, keyword_init: true)

      attr_reader :root, :project, :legacy_project

      def initialize(project:, root: Layout.storage_root, legacy_project: nil)
        @root = File.expand_path(root.to_s)
        @project = Layout.slugify(project)
        @legacy_project = legacy_project.nil? ? nil : Layout.slugify(legacy_project)
        @monitor = Monitor.new
        # Parse cache (vakanuvis-v2 §4-V8): tip => {mtime:, records:}. mtime
        # doğrulaması hem yazı sonrası tazeliği hem dış müdahaleyi kapatır.
        # Dönen dizi PAYLAŞILIR ve FROZEN (arch-deepening 2026-10-08 #10):
        # dondurma cache dolumunda yapılır — "arayan mutasyon yapmaz" sözü
        # artık yorum değil, FrozenError (put/list zaten kopya üzerinde
        # çalışır).
        @records_cache = {}
      end

      def project_dir
        Layout.project_dir(@root, @project)
      end

      # Legacy bare-basename store (issue #715): read-only fallback until
      # LegacyMigration / `!storage migrate --apply` moves it. nil when absent/same.
      # The legacy key carries no root identity, so a NEW checkout sharing the
      # basename can see this data until the legacy dir is migrated/removed.
      def legacy_project_dir
        return nil if @legacy_project.nil? || @legacy_project == @project

        Layout.project_dir(@root, @legacy_project)
      end

      def uri_for(type, id)
        Rubik::Uris.storage_entity(project: @project, type: type, id: id)
      end

      # Oluşturur veya günceller. id verilirse o kayıt (satır adresli)
      # güncellenir — version artar, hash yeniden hesaplanır, id sabit kalır.
      # ref verilirse alias o kaydın id'sine bağlanır.
      #
      # Alan semantiği (issue #714): güncellemede verilmeyen alanlar mevcut
      # kayıttan korunur; replace: true eski tam-değiştirme sözleşmesine
      # döner (verilmeyen alanlar varsayılana sıfırlanır). create ve
      # replace: true için title zorunludur.
      def put(type:, title: UNSET, body: UNSET, tags: UNSET, links: UNSET, status: UNSET, id: nil, ref: nil, replace: false)
        type = type.to_s.downcase
        raise ArgumentError, "unknown entity type '#{type}' (valid: #{TYPES.join(', ')})" unless TYPES.include?(type)

        # Fail fast on a blank supplied title; UNSET is only illegal when the
        # call cannot resolve an existing record to inherit from.
        if title.equal?(UNSET)
          raise ArgumentError, "title is required" if id.nil? || replace
        elsif Rubik::LLM::ToolCallId.trim_unicode_whitespace(title.to_s).to_s.empty? # Issue #985: invalid counts as blank, not Encoding::CompatibilityError
          raise ArgumentError, "title is required"
        end

        now = Time.now.utc.iso8601
        @monitor.synchronize do
          with_project_lock do
            # Validate the index lock path before committing a single byte: a
            # symlinked lock must fail fast, not after the row is on disk
            # where a retry would mint a duplicate (issue #692).
            preflight_index_lock!
            meta = load_meta(quarantine: true)
            records = load_records(type)
            # Issue #1011: derive ALL type counts from the rows actually on disk
            # — including the types this put does not touch. A stale counter
            # inherited from a crashed pre-commit meta must never survive into
            # the next meta (SSOT: rows are the authority).
            reconcile_counts_from_disk!(meta)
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
                row = allocate_row(meta, records, type)
                hash = content_hash(type, effective_title, effective_body, effective_tags, effective_links)
                { "id" => "#{type}.#{row}.#{hash[0, 16]}", "type" => type, "project" => @project,
                  "row" => row, "hash" => hash, "title" => effective_title.to_s, "body" => effective_body.to_s,
                  "tags" => normalize_tags(effective_tags), "links" => normalize_links(effective_links),
                  "status" => effective_status.to_s, "version" => 1, "created_at" => now, "updated_at" => now }
              end

            records = records.reject { |r| r["row"] == record["row"] } << record
            ensure_project_dirs
            meta_set_ref(meta, ref, record["id"]) if ref
            # Issue #1011: commit rows BEFORE publishing counts. The pre-commit
            # meta carries only the allocator cursor (next_row) — a crash in the
            # meta -> records seam then costs a harmless row gap, never an
            # inflated count or a central index entry ahead of the rows.
            # Journal order (issue #562) and the no-eviction rule of
            # allocate_row stay intact; issue #811 step 5's recovery rule now
            # needs no healing pass because no count ever runs ahead.
            reconcile_canonical_meta!(meta, written_type: type, written_count: nil)
            save_meta(meta)
            write_records(type, records.sort_by { |r| r["row"].to_i })
            # Post-commit: counts are SSOT-derived from the rows now on disk.
            # Persist them before the index so project_summary/index agree with
            # the committed set; a crash in the records -> counts seam leaves
            # a count BEHIND the rows (safe: the next write re-derives it).
            reconcile_counts_from_disk!(meta)
            save_meta(meta)
            touch_index(meta)
            record.dup
          end
        end
      end

      # Çözüm sırası: tam id ("plan.3.<hash16>") → "plan.3" (tip.satır) →
      # salt satır ("3") → karma öneki (>= 8 hex) → alias (refs). Bulunamazsa
      # nil — dürüst not-found arayan katmanda.
      def get(type:, id:)
        type = type.to_s.downcase
        return nil unless TYPES.include?(type)

        @monitor.synchronize do
          resolve_record(load_records(type), id.to_s, load_meta)
        end
      end

      def list(type: nil)
        @monitor.synchronize do
          resolve_types(type).flat_map { |t| load_records(t) }
                             .sort_by { |r| [r["type"].to_s, r["row"].to_i] }
                             .map { |r| summary_of(r) }
        end
      end

      def search(query:, type: nil)
        # Token-AND: her boşlukla ayrılmış terim, kaydın title/body/tags
        # alanlarından en az birinde geçmeli. Tüm sorgu tek substring olarak
        # arandığında "ratelimit-lock regression 11/11" gibi doğal çok
        # kelimeli sorgular kelimesi kelimesine eşleşmediği için 0 sonuç
        # dönüyordu (js-tangram olay raporu 2026-10-04, olay #2 — "indeks
        # bayatlığı" değil, eşleştirme semantiğiydi). Tek terimli sorgular
        # eski davranışın birebir aynısı. Tokenizasyon ve AND eşiği
        # Search'te (issue #473) — burada yalnız corpus montajı.
        tokens = Search.tokens(query)
        return [] if tokens.empty?

        @monitor.synchronize do
          matched = resolve_types(type).flat_map do |t|
            records = load_records(t)
            haystacks = haystacks_for(t, records)
            Search.matching_indices(records, haystacks, tokens).map { |i| records[i] }
          end
          matched.sort_by { |r| [r["type"].to_s, r["row"].to_i] }
        end
      end

      # BM25-lite ilgi sıralaması (vakanuvis-v2 §4-V8, Aşama 1): aday üretim
      # search ile AYNI token-AND eşiğidir; eşleşenler Okapi skoruna göre
      # sıralanır. Ek maliyet disiplini: df TEK include? geçişinden (AND
      # filtresinin kendisinden) gelir, uzunluk normalizasyonu bytesize (O(1))
      # üzerinden, tf yalnız eşleşen kayıtlarda scan edilir. Eşitlik bozma
      # updated_at desc → [type,row] ⇒ aynı depo ⇒ aynı sıra (replay/pin).
      # Alan kademeli bonus (issue #99 P3): skora terim başına +1.0 başlık
      # / +0.5 etiket izi eklenir — BM25 birincil kalmaya devam eder, bonus
      # yalnız alan-tierini kırar (belgelenmiş sözleşme değişikliği).
      # `search`'ün [type,row] sözleşmesi bilinçli olarak değişmez —
      # sıralama politikası yalnız recall sunum katmanının talebidir.
      # require_all (issue #99 P2): false iken aday eşiği OR'a gevşer
      # (herhangi bir terimi taşıyan kayıt) — fallback recall içindir;
      # skorlama iki ducte de aynıdır, default davranış birebir korunur.
      def search_ranked(query:, type: nil, require_all: true)
        tokens = Search.tokens(query)
        return [] if tokens.empty?

        @monitor.synchronize do
          corpus = resolve_types(type).filter_map do |t|
            records = load_records(t)
            next if records.empty?

            haystacks = haystacks_for(t, records)
            folded_fields = folded_fields_for(t, records)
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
            target = TYPES.lazy.map { |t| resolve_record(load_records(t), id.to_s, meta) }
                          .find(&:itself)
            raise ArgumentError, "entity '#{id}' not found in any type" unless target

            meta_set_ref(meta, name, target["id"])
            ensure_project_dirs
            save_meta(meta)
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
            preflight_index_lock!
            meta = load_meta(quarantine: true)
            records = load_records(type)
            target = resolve_record(records, id.to_s, meta)
            return nil unless target

            reconcile_counts_from_disk!(meta)
            remaining = records.reject { |r| r["row"] == target["row"] }
            meta["refs"] = meta.fetch("refs", {}).reject { |_k, v| v == target["id"] }
            # Journal order mirrors put (issue #562): commit the allocator
            # cursor and the ref removal BEFORE the entity row disappears, but
            # issue #1011: never publish a count for rows still on disk. A
            # crash in the meta -> records seam then leaves a count BEHIND the
            # rows (self-healing), never a dangling ref or a count ahead.
            reconcile_canonical_meta!(meta, written_type: type, written_count: nil)
            save_meta(meta)
            write_records(type, remaining)
            reconcile_counts_from_disk!(meta)
            save_meta(meta)
            touch_index(meta)
            target
          end
        end
      end

      # Proje özeti: tip başına sayı + son yazım zamanı.
      def project_summary
        @monitor.synchronize do
          meta = load_meta
          # Issue #1011: a summary must never project counts ahead of the
          # committed rows (e.g. after a crash between meta and records).
          reconcile_counts_from_disk!(meta)
          summary = {
            "project" => @project, "path" => project_dir,
            "entity_counts" => effective_counts,
            "created_at" => meta["created_at"], "updated_at" => meta["updated_at"],
            "refs" => meta.fetch("refs", {}).dup
          }
          if legacy_project_dir
            summary["legacy_project"] = @legacy_project
            summary["legacy_path"] = legacy_project_dir
            summary["legacy_fallback_types"] = legacy_fallback_types
          end
          summary
        end
      end

      # Read-only diagnostics for !storage doctor (issue #833): compares
      # canonical and legacy row counts and overlapping ids per type.
      def doctor
        @monitor.synchronize do
          legacy_dir = legacy_project_dir
          types = TYPES.each_with_object({}) do |type, acc|
            canonical_path = Layout.entities_path(project_dir, type)
            canonical_exists = File.exist?(canonical_path)
            canonical_rows = canonical_exists ? parse_records_file(canonical_path).first : []

            legacy_path = legacy_dir ? Layout.entities_path(legacy_dir, type) : nil
            legacy_exists = legacy_path && File.exist?(legacy_path)
            legacy_rows = legacy_exists ? parse_records_file(legacy_path).first : []

            overlap = canonical_rows.map { |r| r["id"] } & legacy_rows.map { |r| r["id"] }
            source = if canonical_exists
                       :canonical
                     elsif legacy_exists
                       :legacy
                     else
                       :none
                     end
            acc[type] = {
              "canonical_rows" => canonical_rows.size,
              "legacy_rows" => legacy_rows.size,
              "overlapping_ids" => overlap.size,
              "active_source" => source
            }
          end
          {
            "project" => @project,
            "path" => project_dir,
            "legacy_project" => @legacy_project,
            "legacy_path" => legacy_dir,
            "types" => types
          }
        end
      end

      # Merkezi indeks anlık görüntüsü (sınıf metodu — kök altındaki tüm
      # projeler). Disk okunur; eksikse boş iskelet.
      def self.index_snapshot(root)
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

      def index_snapshot
        self.class.index_snapshot(@root)
      end

      private

      def summary_of(record)
        Summary.new(id: record["id"], row: record["row"].to_i, title: record["title"].to_s,
                    status: record["status"].to_s, updated_at: record["updated_at"].to_s,
                    tags: Array(record["tags"]).dup)
      end

      # Resolve the fields a put actually persists. On an update-by-id without
      # replace, UNSET fields inherit the existing record; otherwise (create or
      # replace: true) the historical defaults apply (issue #714).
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
        # Issue #985: Unicode trim — an invalid selector counts as missing
        # (nil -> "" -> not found below) instead of raising on strip.
        selector = Rubik::LLM::ToolCallId.trim_unicode_whitespace(selector.to_s).to_s
        return nil if selector.empty?

        # Tam id içerik adreslemesidir: birebir eşleşme (bayat hash → not
        # found; satır kısa formu ayrı dalda ele alınır).
        return records.find { |r| r["id"] == selector } if selector.match?(ID_PATTERN)

        # tip.satır formları alias'tan ÖNCE denir; kronikçi alias'ları bu
        # şekle asla düşmez — tek Garantör: Vakanuvis::Vocabulary
        # (rakam koruması, slug mint'inde).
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

        # Son şans: alias — refs üzerinden tek sekme. Eski depolarda
        # transcript alias'ı ÇİFT önekle basılmıştı ("subagent-subagent-..."):
        # doğal form ("subagent-1-...") gelirse öneki ekleyip bir kez daha
        # bakarız — böylece completion-time transcript upsert'i eski satırı
        # bulur, kopya varlık açılmaz (uris.rb transcript_ref düzeltmesiyle
        # birlikte; js-tangram olay raporu 2026-10-04, olay #4).
        refs = meta.fetch("refs", {})
        resolved_id = refs[selector]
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

      # Yazım sınırında başarısız-hızlı (issue #100 P1): boolean/sayılar
      # sessizce "false"/"42" dizgelerine dönüşerek etiketi çöpüne
      # çeviriyordu — coercion yok, ret var. Mesaj ne geldiğini ve nasıl
      # düzeltileceğini söyler.
      def normalize_tags(tags)
        list = Array(tags)
        list.each do |tag|
          next if tag.is_a?(String)

          raise ArgumentError,
                "tags must be strings — got #{tag.class} (#{tag.inspect}). " \
                "Stringify the value before put, or pass an array of strings."
        end
        list.reject do |t|
          trimmed_tag = Rubik::LLM::ToolCallId.trim_unicode_whitespace(t)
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

      # Row allocation reads BOTH the meta cursor and the on-disk rows.
      # load_meta deliberately degrades to {} on corrupt/missing meta.json;
      # deriving the next row from meta alone then reused row 1 and evicted
      # the record already stored there (issue #562). A create is refused if
      # the computed row is somehow already occupied — eviction is never an
      # acceptable allocation strategy.
      def allocate_row(meta, records, type)
        rows = (meta["next_row"] ||= {})
        disk_max = records.map { |r| r["row"].to_i }.max || 0
        row = [rows[type].to_i, disk_max].max + 1
        raise ArgumentError, "row #{row} already exists in #{type}; refusing to overwrite" if records.any? { |r| r["row"].to_i == row }

        rows[type] = row
        meta["updated_at"] = Time.now.utc.iso8601
        row
      end

      def meta_set_ref(meta, name, id)
        # One ref-name guard for BOTH alias-creation paths (issue #602):
        # put(ref:) previously skipped the validation set_ref enforces, so
        # an alias with separators/unicode could reach meta.json and yield a
        # permanently unreadable refs route.
        name = name.to_s
        raise ArgumentError, "invalid ref name '#{name}'" unless name.match?(REF_PATTERN)
        # "memory.7" resolves as tip.satır before aliases are tried, so the
        # alias would be unreachable and Vakanuvis.upsert would mint a
        # duplicate row — refuse it at the write boundary (issue #764).
        raise ArgumentError, "ref name '#{name}' shadows the type.row lookup form and would never resolve as an alias" if name.match?(TYPE_ROW_REF_PATTERN)

        refs = (meta["refs"] ||= {})
        refs[name] = id
        meta["updated_at"] = Time.now.utc.iso8601
      end

      def ensure_project_dirs
        FileUtils.mkdir_p(Layout.store_dir(project_dir))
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
        canonical = Layout.meta_path(project_dir)
        return canonical if File.exist?(canonical)

        legacy = legacy_project_dir
        return nil unless legacy

        legacy_meta = Layout.meta_path(legacy)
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
        Rubik::Platform.atomic_write(Layout.meta_path(project_dir),
                                     JSON.pretty_generate(meta))
      end

      # nil => tüm tipler; String => tek tip; Array => çoklu tip (vakanuvis-v2
      # §4-V8: recall artık memory+wiki ikilisini TEK aramada ister — 7 tipin
      # tamamını parse etmekten kurtulur).
      # Arama samanlığı (title+body+tags, Folding.fold — TR I-sınıfı dahil
      # tek katlama kuralı, folding.rb): parse cache girdisinde tembel
      # memoize edilir — sorgu başına 1 MB'lık dizgi kurulumu tekrarlamaz.
      # Kayıt kümesi paylaşımlı olduğundan samanlıklar da dondurulmuş
      # paylaşılır (include?/scan/bytesize mutasyon yapmaz). Samanlık
      # kurulumu Search'te (issue #473) — burada yalnız sorgu başına
      # memoize disiplini.
      def haystacks_for(type, records)
        entry = @records_cache[type]
        return records.map { |r| Search.haystack_of(r) } unless entry

        entry[:haystacks] ||= records.map { |r| Search.haystack_of(r) }.freeze
      end

      # PERF: Memoize folded title and tags per record in @records_cache
      # to avoid re-folding and array joining on every search_ranked query.
      def folded_fields_for(type, records)
        entry = @records_cache[type]
        return records.map { |r| Search.folded_fields_of(r) } unless entry

        entry[:folded_fields] ||= records.map { |r| Search.folded_fields_of(r).freeze }.freeze
      end

      def resolve_types(type)
        return TYPES.dup if type.nil?

        Array(type).map { |t| t.to_s.downcase }.select { |t| TYPES.include?(t) }
      end

      def load_records(type)
        path = readable_records_path(type)
        return [] unless path && File.exist?(path)

        mtime = File.mtime(path)
        cached = @records_cache[type]
        return cached[:records] if cached && cached[:mtime] == mtime && cached[:path] == path

        # Depo dosyaları her zaman UTF-8 yazılır (safe_json_generate + "wb");
        # okuma da işlem dış kodlamasına değil UTF-8'a kilitlenir —
        # UTF-8 olmayan Windows yerelinde (TR: cp1254/cp857) yanlış etiketli
        # dizgiler ASCII olmayan recall sorgularında CompatibilityError
        # üretiyordu. Scrub bozuk baytı U+FFFD'ye düşürür, satırı düşürmez.
        # Bozuk/Hash-olmayan satır atlanır ve SAYILIR (review: sessiz
        # kısmi-okuma gözlemlenebilir olsun); Hash olmayan JSON değeri
        # (elle düzenleme: "42", ["x"]) tüm tipi zehirlemesin.
        records, skipped = parse_records_file(path)
        Rubik::Log.warn(:storage, "#{path}: skipped #{skipped.size} malformed row(s)") if skipped.any?
        # Paylaşılan cache girdisi dondurulur: dizi + her kayıt hash'i +
        # kayıtların iç koleksiyonları (tags/links — shallow freeze yeterli
        # değildi, en çok uzatılan alanlar sessiz bozulabilirdi).
        # Haystack'ler ilk memoize'da donar (haystacks_for). Paylaşım
        # korunur; kazara mutasyon fail-loud olur.
        records.freeze
        records.each do |record|
          record.each_value { |v| v.freeze if v.is_a?(Array) || v.is_a?(Hash) }
          record.freeze
        end
        @records_cache[type] = { mtime: mtime, path: path, records: records, corrupt: skipped.freeze }
        records
      rescue Errno::ENOENT
        []
      end

      def parse_records_file(path)
        records = []
        skipped = []
        Jsonl.each_row(path) do |row, raw|
          if row
            records << row
          else
            # Keep the raw line: write_records quarantines it before the
            # parsed set is rewritten, so a torn row is never silently lost.
            skipped << raw
          end
        end
        [records, skipped]
      end

      def reconcile_canonical_meta!(meta, written_type:, written_count:)
        next_row = {}
        existing_next_row = meta.fetch("next_row", {})
        TYPES.each do |t|
          next unless t == written_type || File.exist?(Layout.entities_path(project_dir, t))

          next_row[t] = existing_next_row[t] if existing_next_row.key?(t)
        end
        # Issue #1011: written_count is nil on the pre-commit put path — the
        # rows are not on disk yet, so publishing a count here would run
        # ahead of them. Post-commit callers derive counts from disk instead.
        meta["counts"] = written_count.nil? ? {} : meta.fetch("counts", {})
        meta["next_row"] = next_row
      end

      # Issue #1011: counts always mirror the rows actually on disk. Called
      # on read paths that consume meta (put/delete preflight and summary)
      # so a count left stale by an older crash cannot project a false total.
      def reconcile_counts_from_disk!(meta)
        counts = TYPES.each_with_object({}) do |type, acc|
          # Canonical meta describes CANONICAL rows only; a legacy fallback
          # file is a read-only migration view and must not leak its counts
          # into the canonical record (issue #715 contract).
          path = Layout.entities_path(project_dir, type)
          next unless File.exist?(path)

          acc[type] = count_records_at(type, path)
        end
        meta["counts"] = counts
      end

      def count_records_at(type, path)
        cached = @records_cache[type]
        mtime = File.mtime(path)
        return cached[:records].size if cached && cached[:path] == path && cached[:mtime] == mtime

        parse_records_file(path).first.size
      rescue Errno::ENOENT
        0
      end

      def effective_counts
        TYPES.each_with_object({}) do |t, acc|
          path = readable_records_path(t)
          next unless path && File.exist?(path)

          acc[t] = load_records(t).size
        end
      end

      def legacy_fallback_types
        legacy = legacy_project_dir
        return [] unless legacy

        TYPES.select do |t|
          !File.exist?(Layout.entities_path(project_dir, t)) &&
            File.exist?(Layout.entities_path(legacy, t))
        end
      end

      # Canonical <type>.jsonl wins; otherwise the legacy file is read (issue
      # #715). Reads never migrate — the first write lands canonical.
      def readable_records_path(type)
        canonical = Layout.entities_path(project_dir, type)
        return canonical if File.exist?(canonical)

        legacy = legacy_project_dir
        return nil unless legacy

        legacy_records = Layout.entities_path(legacy, type)
        return nil unless File.exist?(legacy_records)

        Rubik::Log.warn_once([:store_records, legacy_records], :storage,
                             "reading legacy #{type} records #{legacy_records} (canonical #{canonical} missing)")
        legacy_records
      end

      def write_records(type, records)
        entry = @records_cache.delete(type) # mtime da yenilenir; çifte güvence
        quarantine_rows(type, entry[:corrupt]) if entry && entry[:corrupt] && !entry[:corrupt].empty?
        body = records.map { |r| Rubik::Platform.safe_json_generate(r) }.join("\n")
        body += "\n" unless body.empty?
        Rubik::Platform.atomic_write(Layout.entities_path(project_dir, type), body)
      end

      # Malformed rows live on disk until a rewrite; move them aside first so
      # the parsed-set overwrite is not their only remaining copy (issue #692).
      # A failed quarantine aborts the rewrite: overwriting unbacked-up rows
      # would destroy evidence and data.
      def quarantine_rows(type, lines)
        path = "#{Layout.entities_path(project_dir, type)}.corrupt"
        File.open(path, "a", encoding: "UTF-8") { |f| lines.each { |line| f.puts(line) } }
      end

      # Cross-process serialisation of the whole read-modify-write (issue #692):
      # the in-process Monitor alone cannot stop two processes from minting the
      # same row or overwriting each other's meta/records.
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

      # Fail fast on an unsafe index lock path BEFORE any entity bytes are
      # committed: a symlinked lock must raise here, not after the row is on
      # disk where a retry would mint a duplicate (issue #692).
      def preflight_index_lock!
        lock_path = "#{Layout.index_path(@root)}.lock"
        FileUtils.mkdir_p(File.dirname(lock_path))
        File.open(lock_path, File::RDWR | File::CREAT | LOCK_NOFOLLOW, 0o600, &:close)
      rescue SystemCallError => e
        # A symlinked lock is a security condition: fail before committing a
        # row so a retry cannot mint a duplicate. Any other index failure
        # (permissions, disk) must not block the entity write — the index is
        # a secondary view and touch_index already degrades best-effort.
        raise if e.is_a?(Errno::ELOOP)

        Rubik::Log.warn(:storage,
                        "index lock preflight failed for '#{@project}' (#{e.class}: #{e.message}); continuing (index is best-effort)")
      end

      # Merkezi indeksi günceller: bu projenin girdisi canlı meta'dan
      # yeniden yazılır, diğer projelerin girdileri korunur. @monitor yalnızca
      # TEK Store örneğini serileştirir; farklı projelerin Store'ları (ve ayrı
      # süreçler) aynı indeksi hedefleyebilir. Okuma-değiştirme-yazımı indeksten
      # türetilen sabit bir kilit dosyasında flock ile seri hale getiririz.
      # İndeks ikincil bir görünümdür: varlık/meta yazımı tamamlandıktan sonra
      # burada hata olursa çağıranı asla düşürmeyiz (issue #692).
      def touch_index(meta)
        path = Layout.index_path(@root)
        lock_path = "#{path}.lock"
        FileUtils.mkdir_p(File.dirname(lock_path))
        # NOFOLLOW+0600: a pre-placed symlink at the derived lock path must not
        # redirect the flock to an arbitrary file in a shared storage root.
        File.open(lock_path, File::RDWR | File::CREAT | LOCK_NOFOLLOW, 0o600) do |lock|
          lock.flock(File::LOCK_EX)
          begin
            snapshot = self.class.index_snapshot(@root)
            snapshot["projects"][@project] = {
              "path" => project_dir,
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
        Rubik::Log.warn(:storage, "index update failed for '#{@project}' (#{e.class}: #{e.message}) — entity data is committed; index retries on the next write")
      end
    end
  end
end
