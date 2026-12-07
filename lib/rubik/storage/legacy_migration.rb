# frozen_string_literal: true

require "json"
require "fileutils"
require "time"
require_relative "../log"
require_relative "../platform"
require_relative "layout"
require_relative "store"

module Rubik
  module Storage
    # Otomatik legacy göçü (issue #715'ün devamı): bare-basename legacy
    # projesini kanonik digest-suffixed projeye SATIR düzeyinde birleştirir.
    #
    # Neden gerekli: Layout.merge_legacy_tree dosya-granüler çalışır ve hedef
    # dosya zaten varsa legacy dosyayı SONSUZA DEK yerinde bırakır. Kanonik
    # <type>.jsonl ilk kez yazıldığında okuma fallback'i artık legacy dosyaya
    # bakmadığı için legacy satırlar bir daha asla görünmez oluyordu.
    # Buradaki kimlik `id` alanıdır: kanonik satır kazanır (alan bazında,
    # satırın tamamı), legacy'ye özgü satırlar kanonik dosyanın SONUNA eklenir.
    #
    # Okuma fallback'i KALDIRILMAZ (operatör kararı, sunset YOK): göç onu
    # pratikte gereksiz kılar, güvenlik ağı olarak yerinde kalır.
    #
    # Sözleşme: idempotent; ikinci çağrı hiçbir şey yapmaz. Silme yalnız
    # kanonik yazım geri-okunup doğrulandıktan SONRA olur; herhangi bir hata
    # iki dizini de dokunulmamış bırakır.
    module LegacyMigration
      module_function

      LOCK_NOFOLLOW = defined?(File::NOFOLLOW) ? File::NOFOLLOW : 0

      # meta.json sayaçları: anahtar bazında MAX birleşimi (bkz. merge_meta).
      META_MAX_KEYS = ["counts", "next_row"].freeze

      Result = Struct.new(
        :status, :canonical_dir, :legacy_dir, :moved_types, :merged_types,
        :moved_rows, :merged_rows, :skipped_rows, :conflicts, :error,
        keyword_init: true
      ) do
        def changed?
          status == :migrated
        end

        def noop?
          status == :noop
        end

        def failed?
          status == :failed
        end

        def touch!
          self.status = :migrated
        end

        def summary
          return "legacy project migration failed: #{error}" if failed?
          return "legacy project migration: nothing to do" if noop?

          parts = ["legacy project migrated"]
          parts << "moved #{moved_types.size} file(s)/#{moved_rows} row(s)" unless moved_types.empty?
          parts << "merged #{merged_types.size} file(s)/#{merged_rows} row(s)" unless merged_types.empty?
          parts << "skipped #{skipped_rows} duplicate row(s)" if skipped_rows.positive?
          parts << "left #{conflicts.size} conflicting entry(ies) in place" unless conflicts.empty?
          parts.join(", ")
        end
      end

      # --- Wiring -----------------------------------------------------------
      # Otomatik göç kapıları: storage kapalıysa ya da
      # storage.auto_migrate_legacy=false ise hiç çalışmaz. Tek özet satırı
      # yalnız GERÇEKTEN bir şey taşındığında loglanır (sessiz no-op).
      def auto(config: nil, root_dir: Dir.pwd, root: nil, project: nil, legacy_project: nil)
        return nil unless Layout.config_get(config, "storage.enabled", true)
        return nil unless Layout.config_get(config, "storage.auto_migrate_legacy", true)

        result = run(
          root: root || Layout.storage_root(config),
          project: project || Layout.project_slug(root_dir, config),
          legacy_project: legacy_project.nil? ? Layout.legacy_project_slug(root_dir, config) : legacy_project
        )
        Rubik::Log.info(:storage, result.summary) if result.changed?
        result
      end

      # --- Engine -----------------------------------------------------------
      def run(root:, project:, legacy_project:)
        canonical_dir, legacy_dir, canonical_slug, legacy_slug, early_noop =
          resolve_migration_dirs(root, project, legacy_project)
        return early_noop if early_noop

        result = migrate(canonical_dir, legacy_dir)
        mark_index_superseded(File.expand_path(root.to_s), legacy_slug, canonical_slug) if result.changed?
        result
      rescue StandardError => e
        Rubik::Log.error(:storage, "legacy migration failed (#{e.class}: #{e.message}); " \
                                   "canonical and legacy projects left intact")
        Result.new(status: :failed, canonical_dir: canonical_dir, legacy_dir: legacy_dir,
                   moved_types: [], merged_types: [], moved_rows: 0, merged_rows: 0,
                   skipped_rows: 0, conflicts: [], error: "#{e.class}: #{e.message}")
      end

      # Dry-run report for `!storage migrate` (issue #836): inspects what would
      # move, merge, skip, or remain as conflicts without mutating disk.
      def preview(root:, project:, legacy_project:)
        canonical_dir, legacy_dir, _canonical_slug, _legacy_slug, early_noop =
          resolve_migration_dirs(root, project, legacy_project)
        return early_noop if early_noop

        result = Result.new(status: :noop, canonical_dir: canonical_dir, legacy_dir: legacy_dir,
                            moved_types: [], merged_types: [], moved_rows: 0, merged_rows: 0,
                            skipped_rows: 0, conflicts: [], error: nil)
        Store::TYPES.each { |type| preview_type(type, canonical_dir, legacy_dir, result) }
        preview_tree(legacy_dir, canonical_dir, result)
        result
      end

      def resolve_migration_dirs(root, project, legacy_project)
        storage_root = File.expand_path(root.to_s)
        canonical_slug = Layout.slugify(project)
        canonical_dir = Layout.project_dir(storage_root, canonical_slug)
        legacy = legacy_project.to_s.strip
        return [canonical_dir, nil, canonical_slug, nil, noop(canonical_dir, nil, "no legacy project")] if legacy.empty?

        legacy_slug = Layout.slugify(legacy)
        legacy_dir = Layout.project_dir(storage_root, legacy_slug)
        return [canonical_dir, legacy_dir, canonical_slug, legacy_slug, noop(canonical_dir, legacy_dir, "legacy equals canonical")] if legacy_dir == canonical_dir
        return [canonical_dir, legacy_dir, canonical_slug, legacy_slug, noop(canonical_dir, legacy_dir, "legacy project missing")] unless File.directory?(legacy_dir)
        return [canonical_dir, legacy_dir, canonical_slug, legacy_slug, noop(canonical_dir, legacy_dir, "legacy project is a symlink")] if File.symlink?(legacy_dir)

        [canonical_dir, legacy_dir, canonical_slug, legacy_slug, nil]
      end

      def preview_type(type, canonical_dir, legacy_dir, result)
        legacy_path = Layout.entities_path(legacy_dir, type)
        return unless File.file?(legacy_path) && !File.symlink?(legacy_path)

        canonical_path = Layout.entities_path(canonical_dir, type)
        legacy_rows = parse_file(legacy_path).first
        if !File.exist?(canonical_path)
          result.moved_types << type
          result.moved_rows += legacy_rows.size
          result.touch!
        elsif File.file?(canonical_path) && !File.symlink?(canonical_path)
          canonical_ids = parse_file(canonical_path).first.each_with_object({}) { |r, h| h[row_id(r)] = true if row_id(r) }
          new_rows = legacy_rows.reject { |r| row_id(r) && canonical_ids.key?(row_id(r)) }
          result.merged_types << type
          result.merged_rows += new_rows.size
          result.skipped_rows += (legacy_rows.size - new_rows.size)
          result.touch!
        end
      end

      def preview_tree(legacy_dir, canonical_dir, result, prefix = nil)
        return unless File.directory?(legacy_dir) && !File.symlink?(legacy_dir)

        Dir.children(legacy_dir).sort.each do |child|
          next if prefix.nil? && child == "store" && preview_store_dir(File.join(legacy_dir, child), File.join(canonical_dir, child), result)

          rel = prefix ? File.join(prefix, child) : child
          from = File.join(legacy_dir, child)
          to = File.join(canonical_dir, child)
          if !File.exist?(to)
            result.touch!
          elsif File.symlink?(to)
            result.conflicts << "#{rel} (canonical symlink)"
          elsif File.directory?(from) && !File.symlink?(from) && File.directory?(to)
            preview_tree(from, to, result, rel)
          else
            result.conflicts << rel
          end
        end
      end

      def preview_store_dir(legacy_store, canonical_store, result)
        return false unless File.directory?(legacy_store) && !File.symlink?(legacy_store)

        handled = Store::TYPES.map { |t| "#{t}.jsonl" } + ["meta.json"]
        Dir.children(legacy_store).sort.each do |child|
          if child == "meta.json"
            result.touch!
            next
          end
          next if handled.include?(child)

          to = File.join(canonical_store, child)
          if File.exist?(to)
            result.conflicts << File.join("store", child)
          else
            result.touch!
          end
        end
        true
      end

      def mark_index_superseded(storage_root, legacy_slug, canonical_slug)
        path = Layout.index_path(storage_root)
        return unless File.exist?(path)

        lock_path = "#{path}.lock"
        FileUtils.mkdir_p(File.dirname(lock_path))
        File.open(lock_path, File::RDWR | File::CREAT | LOCK_NOFOLLOW, 0o600) do |lock|
          lock.flock(File::LOCK_EX)
          begin
            snapshot = Store.index_snapshot(storage_root)
            entry = snapshot["projects"][legacy_slug]
            next unless entry.is_a?(Hash)

            entry["superseded"] = true
            entry["superseded_by"] = canonical_slug
            snapshot["updated_at"] = Time.now.utc.iso8601
            Rubik::Platform.atomic_write(path, JSON.pretty_generate(snapshot))
          ensure
            lock.flock(File::LOCK_UN)
          end
        end
      rescue StandardError => e
        Rubik::Log.warn(:storage, "could not mark legacy index entry '#{legacy_slug}' superseded (#{e.class}: #{e.message})")
      end

      def noop(canonical_dir, legacy_dir, reason)
        Result.new(status: :noop, canonical_dir: canonical_dir, legacy_dir: legacy_dir,
                   moved_types: [], merged_types: [], moved_rows: 0, merged_rows: 0,
                   skipped_rows: 0, conflicts: [], error: reason)
      end

      def migrate(canonical_dir, legacy_dir)
        result = Result.new(status: :noop, canonical_dir: canonical_dir, legacy_dir: legacy_dir,
                            moved_types: [], merged_types: [], moved_rows: 0, merged_rows: 0,
                            skipped_rows: 0, conflicts: [], error: nil)
        FileUtils.mkdir_p(Layout.store_dir(canonical_dir))
        before = tree_signature(legacy_dir)
        with_lock(canonical_dir) do
          Store::TYPES.each { |type| migrate_type(type, canonical_dir, legacy_dir, result) }
          migrate_meta(canonical_dir, legacy_dir, result)
          Layout.merge_legacy_tree(legacy_dir, canonical_dir)
        end
        result.touch! if tree_signature(legacy_dir) != before
        leftover(canonical_dir, legacy_dir, result)
        result
      end

      def leftover(_canonical_dir, legacy_dir, result)
        return unless File.directory?(legacy_dir)

        Dir.children(legacy_dir).sort.each { |child| result.conflicts << child }
      rescue SystemCallError
        nil
      end

      # --- Tip dosyaları ----------------------------------------------------
      def migrate_type(type, canonical_dir, legacy_dir, result)
        legacy_path = Layout.entities_path(legacy_dir, type)
        return unless File.file?(legacy_path) && !File.symlink?(legacy_path)

        canonical_path = Layout.entities_path(canonical_dir, type)
        return conflict(result, type) if File.symlink?(canonical_path)

        if File.exist?(canonical_path)
          merge_rows(type, canonical_path, legacy_path, result)
        else
          rows = parse_file(legacy_path).first
          FileUtils.mv(legacy_path, canonical_path)
          result.moved_types << type
          result.moved_rows += rows.size
          result.touch!
        end
      end

      def conflict(result, type)
        result.conflicts << "#{type}.jsonl (symlinked canonical)"
      end

      # Kanonik satırlar kendi sırasıyla başta, legacy'ye özgü satırlar kendi
      # sırasıyla sonda. Aynı id'de kanonik satır alan bazında kazanır ve
      # legacy satır HİÇ yazılmaz — çift id oluşmaz.
      def merge_rows(type, canonical_path, legacy_path, result)
        canonical_rows, canonical_extras = parse_file(canonical_path)
        legacy_rows, legacy_extras = parse_file(legacy_path)
        seen = {}
        canonical_rows.each do |row|
          id = row_id(row)
          seen[id] = true if id
        end

        appended = []
        legacy_rows.each do |row|
          id = row_id(row)
          if id && seen[id]
            result.skipped_rows += 1
            next
          end
          seen[id] = true if id
          appended << row
        end

        if appended.empty? && legacy_extras.empty?
          # Legacy dosya yalnız kopya satır taşıyor: kanonik zaten tamam.
          File.delete(legacy_path)
          result.touch!
          return
        end

        combined = canonical_rows + appended
        write_rows(canonical_path, combined, canonical_extras + legacy_extras)
        verify!(canonical_path, combined)
        File.delete(legacy_path)
        result.merged_types << type
        result.merged_rows += appended.size
        result.touch!
      end

      def write_rows(path, rows, extras)
        lines = rows.map { |row| Rubik::Platform.safe_json_generate(row) } + extras
        Rubik::Platform.atomic_write(path, lines.empty? ? "" : "#{lines.join("\n")}\n")
      end

      # Silme yetkisi yalnız buradan geçerse verilir: yazım geri okunur ve
      # beklenen her id sahada görülmeden legacy dosya SİLİNMEZ.
      def verify!(path, rows)
        verified, = parse_file(path)
        actual = {}
        verified.each do |row|
          id = row_id(row)
          actual[id] = true if id
        end
        missing = rows.filter_map { |row| row_id(row) }.reject { |id| actual[id] }
        raise "#{path}: #{missing.size} row(s) lost on rewrite" unless missing.empty?
        raise "#{path}: expected #{rows.size} row(s), found #{verified.size}" if verified.size < rows.size
      end

      def parse_file(path)
        rows = []
        extras = []
        return [rows, extras] unless File.file?(path)

        File.read(path, encoding: "UTF-8").scrub.split("\n").each do |line|
          next if line.strip.empty?

          parsed = begin
            JSON.parse(line)
          rescue JSON::ParserError
            nil
          end
          parsed.is_a?(Hash) ? rows << parsed : extras << line
        end
        [rows, extras]
      end

      def row_id(row)
        id = row["id"] || row[:id]
        id.is_a?(String) && !id.empty? ? id : nil
      end

      # --- meta.json --------------------------------------------------------
      def migrate_meta(canonical_dir, legacy_dir, result)
        legacy_path = Layout.meta_path(legacy_dir)
        return unless File.file?(legacy_path) && !File.symlink?(legacy_path)

        canonical_path = Layout.meta_path(canonical_dir)
        return if File.symlink?(canonical_path)

        legacy = read_meta(legacy_path)
        if legacy.nil?
          result.conflicts << "meta.json (unreadable legacy meta)"
          return
        end

        merged = merge_meta(read_meta(canonical_path, strict: true) || {}, legacy)
        Rubik::Platform.atomic_write(canonical_path, JSON.pretty_generate(merged))
        File.delete(legacy_path)
        result.touch!
      end

      # refs: kanonik ref adı kazanır. counts/next_row: anahtar bazında MAX —
      # ayrılmış bir satır numarası asla geri alınmaz. created_at kanonikte
      # kalır; updated_at tazelenir.
      def merge_meta(canonical, legacy)
        merged = canonical.dup
        refs = hash_of(legacy, "refs").merge(hash_of(canonical, "refs"))
        merged["refs"] = refs unless refs.empty?
        META_MAX_KEYS.each do |key|
          left = hash_of(legacy, key)
          right = hash_of(canonical, key)
          next if left.empty? && right.empty?

          merged[key] = left.merge(right) { |_k, lv, cv| max_number(lv, cv) }
        end
        merged["created_at"] ||= legacy["created_at"] if legacy["created_at"]
        merged["updated_at"] = Time.now.utc.iso8601
        merged
      end

      def max_number(left, right)
        return right if left.nil?
        return left if right.nil?

        left.is_a?(Numeric) && right.is_a?(Numeric) ? [left, right].max : right
      end

      def hash_of(meta, key)
        value = meta[key]
        value.is_a?(Hash) ? value : {}
      end

      def read_meta(path, strict: false)
        return {} unless File.file?(path)

        parsed = JSON.parse(File.read(path, encoding: "UTF-8").scrub)
        return parsed if parsed.is_a?(Hash)
        return nil unless strict

        raise "#{path}: non-object meta.json"
      rescue JSON::ParserError
        raise "#{path}: corrupt meta.json" if strict

        nil
      end

      # --- Altyapı ----------------------------------------------------------
      def with_lock(canonical_dir)
        lock_path = Layout.project_lock_path(canonical_dir)
        FileUtils.mkdir_p(File.dirname(lock_path))
        File.open(lock_path, File::RDWR | File::CREAT | LOCK_NOFOLLOW, 0o600) do |lock|
          lock.flock(File::LOCK_EX)
          begin
            yield
          ensure
            lock.flock(File::LOCK_UN)
          end
        end
      end

      def tree_signature(dir)
        return [] unless File.directory?(dir) && !File.symlink?(dir)

        Dir.glob("**/*", File::FNM_DOTMATCH, base: dir)
           .reject { |entry| [".", ".."].include?(File.basename(entry)) }
           .sort
      rescue SystemCallError
        []
      end
    end
  end
end
