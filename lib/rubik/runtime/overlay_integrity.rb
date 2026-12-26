# frozen_string_literal: true

require "digest"
require "time"
require_relative "../log"

module Rubik
  module Runtime
    # Overlay integrity, manifest-backed verification, and one-time bootstrap
    # mechanics. Delegates manifest primitives to ManifestStore and containment
    # / trust / bootstrap screening to OverlayGuard.
    class OverlayIntegrity
      def initialize(manifest_store:, overlay_guard:, sentinels:)
        @manifest_store = manifest_store
        @overlay_guard = overlay_guard
        @sentinels = sentinels.freeze
      end

      def normalize_content(raw)
        raw.delete("\r")
      end

      # Üç durumlu manifest yoklaması ve bozuk-manifest reddi ManifestStore'da
      # tek home'da (issue #426): kayıt yolu (record_hash) ve delete iskeleti
      # bozuk manifestte {} davranışına değil, fail-closed redde bağlı.
      def manifest_state(dir)
        @manifest_store.manifest_state(dir)
      end

      # Single home of the fail-closed corrupt-manifest contract (issue #407,
      # single-homed in ManifestStore by issue #426): record_hash and the
      # delete skeleton refuse through this one raise. `verb` reproduces the
      # per-site messages ("cannot record '...'" vs "cannot delete '...'");
      # the rest of the template is verbatim shared.
      def refuse_corrupt_manifest!(dir, verb, filename)
        @manifest_store.refuse_corrupt_manifest!(dir, verb, filename)
      end

      def record_hash(dir, filename, scope)
        refuse_corrupt_manifest!(dir, :record, filename)

        path = File.join(dir, filename)
        @overlay_guard.ensure_contained_path!(path, dir)
        hash = Digest::SHA256.hexdigest(normalize_content(File.binread(path)))
        @manifest_store.record_hash(dir, filename, hash, scope: scope)
      end

      def verify_integrity(file_path, dir, bootstrap_eligible: false)
        return :trusted if @overlay_guard.trust_mode?

        unless @overlay_guard.safe_path_under?(file_path, dir)
          Rubik::Log.warn(:overlay, "[SECURITY] Path traversal attempt detected for overlay '#{file_path}'. Skipping.")
          return :rejected
        end

        basename = File.basename(file_path)
        manifest = @manifest_store.load_manifest(dir)
        current_content = File.exist?(file_path) ? File.binread(file_path) : ""
        current_hash = Digest::SHA256.hexdigest(normalize_content(current_content))

        case @manifest_store.verify_entry(manifest, basename, current_hash)
        when :verified
          :verified
        when :drift
          # Constant-time comparison policy is single-homed in ManifestStore
          # (issue #426), same as plugin verification.
          expected_hash = manifest[basename]["sha256"]
          Rubik::Log.warn(:overlay, "[SECURITY] Integrity check failed for overlay '#{basename}': file modified " \
                                    "since synthesis. Skipping. (expected: #{expected_hash}, got: #{current_hash})")
          :rejected
        when :unknown
          if bootstrap_eligible && sentinel_content?(current_content)
            # Bootstrap (tek seferlik): yalnızca manifest dosyasının hiç var olmadığı ilk taramada,
            # sentinel başlıklı dosya kabul edilip hash'i manifest'e yazılır; uygunluk kararını
            # verified_dir_entries taramanın başında verir. Manifest varken bootstrap asla çalışmaz.
            # Kabul ÖNCE synthesis guard'ından geçer (Aday 07 ertelemesi): klonlanan depodaki
            # dosya bu ortamda sentezlenmemişti; reddedilen dosya manifest'e yazılmaz.
            verdict = @overlay_guard.screen_bootstrap_content(current_content, basename)
            return verdict unless verdict == :ok

            scope_match = current_content.match(/# Scope:\s*(.*)/)
            scope = scope_match ? scope_match[1].strip : "unknown"

            # The bootstrap read was taken before any lock; re-load and write
            # under the manifest lock so a concurrent consent record is not
            # clobbered (issue #748).
            entry = {
              "sha256" => current_hash,
              "scope" => scope,
              "created_at" => Time.now.iso8601
            }
            @manifest_store.with_manifest_lock(dir) do
              # A corrupt manifest loads as {}; writing only this entry would
              # erase every other consent record. Refuse instead, matching
              # record_hash (issue #748).
              refuse_corrupt_manifest!(dir, :record, basename)
              locked = @manifest_store.load_manifest(dir)
              unless locked.key?(basename)
                locked[basename] = entry
                @manifest_store.save_manifest(dir, locked)
              end
            end
            :bootstrapped
          else
            Rubik::Log.warn(:overlay, "[SECURITY] Unknown overlay file '#{basename}' not in manifest. Skipping.")
            :rejected
          end
        end
      end

      # Dizin taraması başına bootstrap uygunluğu: manifest dosyası hiç yokken sentinel
      # başlıklı dosyalar bir kez kabul edilir; manifest varken kayıtsız dosyalar her
      # koşulda reddedilir. Bozuk manifest, o taramada dizini tamamen dışlar.
      def verified_dir_entries(dir, scope)
        files = Dir.glob(File.join(dir, "*.rb"))

        # Kaçış kapısı: trust modu manifest durumundan bağımsız olarak tüm dosyaları güvenilir sayar.
        return files.map { |f| { name: File.basename(f, ".rb"), scope: scope, path: f, integrity: :trusted } } if @overlay_guard.trust_mode?

        case manifest_state(dir)
        when :corrupt
          Rubik::Log.warn(:overlay, "[SECURITY] Corrupt manifest in #{dir}; skipping #{files.size} overlay(s).")
          []
        when :missing
          if @overlay_guard.bootstrap_opt_in?
            bootstrapped = 0
            entries = files.map do |f|
              integrity = verify_integrity(f, dir, bootstrap_eligible: true)
              bootstrapped += 1 if integrity == :bootstrapped
              { name: File.basename(f, ".rb"), scope: scope, path: f, integrity: integrity }
            end
            if bootstrapped.positive?
              Rubik::Log.warn(:overlay, "[BOOTSTRAP] First scan of #{dir}: recorded #{bootstrapped} overlay(s) into .manifest.json; " \
                                        "unknown files will be rejected from now on.")
            end
            entries
          else
            # Opt-in yokken ilk tarama bile bootstrap yapmaz (yabancı depo klonu senaryosu);
            # sentinel dosyalar görünür tek satırlık bildirimle atlanır.
            gated = files.count { |f| sentinel_file?(f) }
            if gated.positive?
              Rubik::Log.warn(:overlay, "[BOOTSTRAP] #{gated} unrecorded sentinel overlay(s) in #{dir} were skipped; " \
                                        "first-time acceptance requires RUBIK_BOOTSTRAP_OVERLAYS=1.")
            end
            files.map { |f| { name: File.basename(f, ".rb"), scope: scope, path: f, integrity: verify_integrity(f, dir) } }
          end
        else
          files.map { |f| { name: File.basename(f, ".rb"), scope: scope, path: f, integrity: verify_integrity(f, dir) } }
        end
      end

      def sentinel_content?(content)
        @sentinels.any? { |sentinel| content.include?(sentinel) }
      end

      def sentinel_file?(path)
        File.file?(path) && sentinel_content?(File.binread(path))
      rescue StandardError => e
        # Audit 1: unreadable => fail-closed (not a sentinel), but traceable.
        Rubik::Log.warn(:overlay, "[OVERLAY] sentinel check failed for #{path}: #{e.class}: #{e.message}") if ENV["RUBIK_DEBUG"]
        false
      end
    end
  end
end
