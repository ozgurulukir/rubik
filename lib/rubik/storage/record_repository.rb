# frozen_string_literal: true

require_relative "../platform"
require_relative "layout"
require_relative "jsonl"
require_relative "search"

module Rubik
  module Storage
    # JSONL record persistence, mtime-keyed frozen parse caching, search
    # haystack/folded-field memoization, legacy read-only fallback, and
    # corrupt-row quarantine for Storage::Store.
    class RecordRepository
      def initialize(project_dir:, legacy_project_dir: nil, types: Store::TYPES)
        @project_dir = project_dir
        @legacy_project_dir = legacy_project_dir
        @types = types
        # Parse cache (vakanuvis-v2 §4-V8): tip => {mtime:, path:, records:, corrupt:}.
        # mtime doğrulaması hem yazı sonrası tazeliği hem dış müdahaleyi kapatır.
        # Dönen dizi PAYLAŞILIR ve FROZEN (arch-deepening 2026-10-08 #10):
        # dondurma cache dolumunda yapılır — "arayan mutasyon yapmaz" sözü
        # artık yorum değil, FrozenError (put/list zaten kopya üzerinde çalışır).
        @records_cache = {}
      end

      def clear_cache
        @records_cache.clear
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

      def write_records(type, records)
        entry = @records_cache.delete(type) # mtime da yenilenir; çifte güvence
        quarantine_rows(type, entry[:corrupt]) if entry && entry[:corrupt] && !entry[:corrupt].empty?
        body = records.map { |r| Rubik::Platform.safe_json_generate(r) }.join("\n")
        body += "\n" unless body.empty?
        Rubik::Platform.atomic_write(Layout.entities_path(@project_dir, type), body)
      end

      # Malformed rows live on disk until a rewrite; move them aside first so
      # the parsed-set overwrite is not their only remaining copy (issue #692).
      # A failed quarantine aborts the rewrite: overwriting unbacked-up rows
      # would destroy evidence and data.
      def quarantine_rows(type, lines)
        path = "#{Layout.entities_path(@project_dir, type)}.corrupt"
        File.open(path, "a", encoding: "UTF-8") { |f| lines.each { |line| f.puts(line) } }
      end

      # Canonical <type>.jsonl wins; otherwise the legacy file is read (issue
      # #715). Reads never migrate — the first write lands canonical.
      def readable_records_path(type)
        canonical = Layout.entities_path(@project_dir, type)
        return canonical if File.exist?(canonical)

        return nil unless @legacy_project_dir

        legacy_records = Layout.entities_path(@legacy_project_dir, type)
        return nil unless File.exist?(legacy_records)

        Rubik::Log.warn_once([:store_records, legacy_records], :storage,
                             "reading legacy #{type} records #{legacy_records} (canonical #{canonical} missing)")
        legacy_records
      end

      def count_records_at(type, path)
        cached = @records_cache[type]
        mtime = File.mtime(path)
        return cached[:records].size if cached && cached[:path] == path && cached[:mtime] == mtime

        parse_records_file(path).first.size
      rescue Errno::ENOENT
        0
      end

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

      def effective_counts
        @types.each_with_object({}) do |t, acc|
          path = readable_records_path(t)
          next unless path && File.exist?(path)

          acc[t] = load_records(t).size
        end
      end

      def legacy_fallback_types
        return [] unless @legacy_project_dir

        @types.select do |t|
          !File.exist?(Layout.entities_path(@project_dir, t)) &&
            File.exist?(Layout.entities_path(@legacy_project_dir, t))
        end
      end

      def doctor_types
        @types.each_with_object({}) do |type, acc|
          canonical_path = Layout.entities_path(@project_dir, type)
          canonical_exists = File.exist?(canonical_path)
          canonical_rows = canonical_exists ? parse_records_file(canonical_path).first : []

          legacy_path = @legacy_project_dir ? Layout.entities_path(@legacy_project_dir, type) : nil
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
      end
    end
  end
end
