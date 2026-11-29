# frozen_string_literal: true

require "digest"
require "fileutils"
require_relative "../platform"
require_relative "../uris"

module Rubik
  module Storage
    # Dosya düzeni SSOT: storage kökü, proje slug'ı, absorbe edilen oturum /
    # subagent transcript yolları — yazıcı (Store, Service, supervisor) ve
    # okuyucu (read_file rubik:// rotaları, Session::Manager) aynı kararı
    # buradan alır; TranscriptFormatter'daki "tek karar noktası" ilkesinin
    # storage tarafındaki karşılığı.
    module Layout
      module_function

      DEFAULT_ROOT = "~/.rubik/rubikstorage"

      # Noktalı anahtar okuması her iki config şeklinde aynı çalışsın:
      # Rubik::Config#fetch noktalı yolları böler, düz Hash için hem düz
      # anahtar (config[key]) hem de iç içe Hash (dig) desteklenir —
      # Hash için flat || dig, diğerleri için fetch, nil durumunda default.
      def config_get(config, key, default = nil)
        return default if config.nil?

        val = if config.is_a?(Hash)
                if config.key?(key)
                  config[key]
                elsif config.key?(key.to_s)
                  config[key.to_s]
                else
                  begin
                    config.dig(*key.to_s.split("."))
                  rescue TypeError
                    nil
                  end
                end
              elsif config.respond_to?(:fetch)
                config.fetch(key, nil)
              end
        val.nil? ? default : val
      end

      # storage.root yapılandırması (~ dahil) — EXPAND_PATH Home'u kendisi
      # çözer; boş/nil değer DEFAULT_ROOT'a düşer.
      def storage_root(config = nil)
        raw = config_get(config, "storage.root", DEFAULT_ROOT).to_s.strip
        File.expand_path(raw.empty? ? DEFAULT_ROOT : raw)
      end

      # storage.project override'u varsa o, yoksa worktree kök dizininin
      # adı + kökün mutlak yol karması slug'laştırılır (nil/boş root_dir
      # Dir.pwd'e düşer — bazı test kabukları root_dir'siz kurulur).
      #
      # Bare basename paylaşımı (issue #715): /srv/a/app ile
      # /home/u/other/app aynı depoyu paylaşıyordu. Karma yalnız OTOMATİK
      # kimlikte eklenir; açık storage.project override'ı aynen korunur.
      def project_slug(root_dir = Dir.pwd, config = nil)
        source = config_get(config, "storage.project", nil).to_s.strip
        return slugify(source) unless source.empty?

        expanded = expanded_root(root_dir)
        slugify("#{File.basename(expanded)}-#{project_digest(expanded)}")
      end

      # Eski (dar basename) kimlik: yalnız geriye dönük okuma temizliği için.
      # Açık storage.project override'ı varsa legacy kavramı yoktur — nil.
      # UYARI: legacy anahtar kaynak kökü kodlamaz; aynı taban adlı YENİ bir
      # checkout eski veriyi kendisinin sanabilir (bkz. configuration.md).
      def legacy_project_slug(root_dir = Dir.pwd, config = nil)
        return nil unless config_get(config, "storage.project", nil).to_s.strip.empty?

        slugify(File.basename(expanded_root(root_dir)))
      end

      # Belgelendirilmiş opt-in temizlik yolu. Kanonik dizin yoksa legacy
      # dizini bütün olarak taşır. Kanonik dizin zaten varsa (örneğin ilk
      # çalıştırmada session recorder `sessions/` oluşturduysa) alt girişleri
      # özyinelemeli birleştirir ve kanonik dosyaların ÜZERİNE YAZMAZ.
      # Çakışan girişler legacy dizinde bırakılır (okuma fallback'i çalışır).
      def migrate_legacy_project(root, root_dir = Dir.pwd, config = nil)
        legacy = legacy_project_slug(root_dir, config)
        current = project_slug(root_dir, config)
        return nil if legacy.nil? || legacy == current

        legacy_dir = project_dir(root, legacy)
        current_dir = project_dir(root, current)
        return nil unless File.directory?(legacy_dir)

        if File.exist?(current_dir)
          merge_legacy_tree(legacy_dir, current_dir)
        else
          FileUtils.mv(legacy_dir, current_dir)
        end
        current_dir
      end

      # Canonical-wins merge: move `from` only when `to` is absent; recurse
      # into shared directories. Never overwrites and never nests the legacy
      # directory inside the canonical one.
      def merge_legacy_tree(from, to)
        unless File.exist?(to)
          FileUtils.mv(from, to)
          return
        end
        return unless File.directory?(from) && !File.symlink?(from) && File.directory?(to)

        Dir.children(from).each do |child|
          target = File.join(to, child)
          next if File.symlink?(target) # never write through a planted symlink

          merge_legacy_tree(File.join(from, child), target)
        end
        Dir.rmdir(from) if Dir.empty?(from)
      end

      def expanded_root(root_dir)
        clean_root = root_dir.to_s.strip.empty? ? Dir.pwd : root_dir
        File.expand_path(clean_root)
      end

      def project_digest(expanded_root)
        Digest::SHA256.hexdigest(Rubik::Platform.normalize_path(expanded_root))[0, 12]
      end

      # [a-z0-9._-] dışını tireye çevirir; boş kalırsa "default".
      def slugify(name)
        slug = name.to_s.downcase.gsub(/[^a-z0-9._-]+/, "-")
        slug = slug.delete_prefix("-").delete_prefix(".") while slug.start_with?("-", ".")
        slug = slug.delete_suffix("-").delete_suffix(".") while slug.end_with?("-", ".")
        slug.empty? ? "default" : slug
      end

      def project_dir(root, slug)
        File.join(root, slug)
      end

      def store_dir(project_directory)
        File.join(project_directory, "store")
      end

      # Cross-process flock for a project's whole read-modify-write cycle.
      # The per-instance Monitor in Store only serialises threads of one
      # process; two rubik processes sharing a storage root need this file.
      def project_lock_path(project_directory)
        File.join(store_dir(project_directory), ".lock")
      end

      def index_path(root)
        File.join(root, "index.json")
      end

      def entities_path(project_directory, type)
        File.join(store_dir(project_directory), "#{type}.jsonl")
      end

      def meta_path(project_directory)
        File.join(store_dir(project_directory), "meta.json")
      end

      # Absorb (storage.absorb_artifacts): yeni oturum dosyaları ve subagent
      # transcriptları worktree'deki .rubik/ yerine proje storage köküne
      # yazılır; okuyucular önce absorbe yolu, sonra eski yolu tarar.
      # Dikkat (DI doktrini): config yoksa veya anahtar eksikse LEGACY kalır
      # — defaults.yaml'daki true değeri üretimde absorb'u açar; bare
      # construction'lar (testler) davranış değişikliği görmez.
      def absorb_artifacts?(config = nil)
        return false if config.nil?

        config_get(config, "storage.absorb_artifacts", false)
      end

      # Recorder'ın kullanacağı oturum dizini: absorb açıksa proje storage
      # kökü, değilse worktree'deki klasik .rubik/sessions.
      def sessions_dir_for(root_dir, config = nil)
        clean_root = root_dir.to_s.strip.empty? ? Dir.pwd : root_dir
        return File.join(File.expand_path(clean_root), ".rubik", "sessions") unless absorb_artifacts?(config)

        absorbed_sessions_dir(storage_root(config), project_slug(clean_root, config))
      end

      def absorbed_sessions_dir(root, slug)
        File.join(project_dir(root, slug), "sessions")
      end

      # Read-side compatibility for session files written under the old
      # bare-basename identity (issue #715). nil when there is no legacy
      # identity (explicit storage.project) or it equals the canonical slug.
      def legacy_absorbed_sessions_dir(root, root_dir = Dir.pwd, config = nil)
        legacy = legacy_project_slug(root_dir, config)
        return nil if legacy.nil?

        canonical = project_slug(root_dir, config)
        return nil if legacy == canonical

        absorbed_sessions_dir(root, legacy)
      end

      def absorbed_transcript_path(root, slug, id)
        File.join(project_dir(root, slug), "subagents", id, "transcript.jsonl")
      end

      # Fiziksel storage yolu -> kanonik rubik:// okuma rotaları. Sandbox
      # kapısı diagnostic'ına beslenir: engellenen yol merkezi storage
      # altındaysa aynı içerik, sandbox'ı genişletmeden izinli rotadan
      # okunabilir (js-tangram olay raporu 2026-10-04, olay #1). Yol storage
      # kökünün altında değilse, hedef proje gerçekten depo verisi içermiyorsa
      # veya yol normalize edilemezse boş dizi — ipucu üretimi en iyi çabadır,
      # asla raise etmez. config=nil DEFAULT_ROOT varsayar; config'li
      # kurulumlarda kök farklıysa dürüstçe ipucu yok.
      def storage_route_hints(path, config = nil)
        root = storage_root(config)
        expanded = File.expand_path(path.to_s)
        return [] unless expanded.start_with?("#{root}/", "#{root}\\")

        rel = expanded.delete_prefix(root).tr("\\", "/").sub(%r{\A/}, "")
        return [Rubik::Uris.storage_index] if rel == "index.json" && File.exist?(index_path(root))

        project, *rest = rel.split("/")
        return [] if project.to_s.strip.empty?

        project = slugify(project)
        # Yanlış-pozitif gönderme (olay takibi M2): custom storage.root
        # kurulumlarında DEFAULT kök altındaki bayat yollar "depo içi"
        # sanılıp var olmayan rotalara yönlendirilmesin — ipucu yalnız
        # gerçekten depo verisi olan projelere verilir.
        return [] unless File.exist?(project_dir(root, project))

        if rest.size == 2 && rest[0] == "store" && rest[1].end_with?(".jsonl")
          [Rubik::Uris.storage_listing(project: project, type: rest[1].delete_suffix(".jsonl"))]
        elsif rest.size == 3 && rest[0] == "subagents" && rest[2] == "transcript.jsonl"
          [Rubik::Uris.subagent_transcript(rest[1]),
           Rubik::Uris.storage_listing(project: project, type: "transcript")]
        else
          # store/meta.json dahil bilinmeyen her şekil: proje özeti en yakın
          # dürüst adres — oradan tüm rotalar liste çıktısında görünür.
          [Rubik::Uris.storage_project(project: project)]
        end
      rescue ArgumentError, TypeError
        [] # bozuk ~kullanıcı ya da tipli girdi: ipucu yok, kapı mesajı aynen
      end
    end
  end
end
