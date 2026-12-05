# frozen_string_literal: true

module Rubik
  module Storage
    module Vakanuvis
      # Düzlem 2'nin durumlu yarısı: digest iş kuyruğu, doğum sicili ve
      # kirli işaret — DistillGate kurallarının (doğrulayıcı, brif,
      # makbuz) biriktirici Ω'su. ctx servisi DEĞİLDİR, kendi thread'i
      # YOKTUR (worker Harness'te kalır); ömrü sahibi Harness'in ömrüdür
      # (kompozisyon) — o yüzden ctx.on_dispose tersi gerekmez.
      #
      # Tek kilit (@lock) kuyruk + sicil + kirli işareti SAHİPLENİR ve
      # kilit sıralaması kendiliğinden tekyönlüdür: @lock altında yalnız
      # store/supervisor çağrılır (store monitoru asla geri çağırmadığı
      # için @lock → store TEK yuvalanmadır); Harness'in @monitor'u @lock
      # altında ASLA alınmaz. Eski with_gate → @monitor dansı silindi,
      # taşınmadı — gate durumu ile harness durumu artık aynı kod yolunu
      # paylaşmaz.
      module DistillGate
        # Doğum kapısı + iş defteri. Kurucu enjeksiyonuyla çalışır: store,
        # supervisor, event_bus ve sözlü girdiler dışarıdan verilir —
        # Harness'e ASLA geri dokunmaz.
        class Gate
          DEFAULT_MAX_DIGEST_JOBS = 100
          # A targeted digest that can never compile must not spawn a fresh
          # LLM subagent on every flush forever (issue #694).
          MAX_DISTILLER_ATTEMPTS = 3
          attr_reader :store, :supervisor, :dmesg, :session_slug, :max_steps, :model

          def initialize(store:, max_steps:, session_slug:, supervisor: nil, dmesg: nil,
                         event_bus: nil, enabled: true, model: nil, max_digest_jobs: DEFAULT_MAX_DIGEST_JOBS)
            raise ArgumentError, "max_digest_jobs must be a positive integer" unless max_digest_jobs.is_a?(Integer) && max_digest_jobs.positive?

            @max_digest_jobs = max_digest_jobs
            @digest_targets = {} # accepted targets retain their slot through harvest/retry
            @store = store
            @supervisor = supervisor
            @dmesg = dmesg
            @event_bus = event_bus
            @enabled = enabled
            @max_steps = max_steps
            @model = model
            @session_slug = session_slug
            @pending_digests = []
            @distillers = {}
            @lock = Mutex.new
            # v2 §4-V5: kirli işareti — son başarılı derlemeden bu yana KALICI
            # içerik (memory+wiki+note içerik ayak izi) değişmediyse toplu
            # damıtıcı doğmaz. Turn satırları ayak izini değiştirmez: saf
            # turn akışında derleme boşa yakılmaz.
            @compile_footprint = nil
            @retry_pending = false # a requeued digest awaits a tick even when clean (#767)
          end

          # ---- Seam 1: maestro tool thread'i (Harness#digest delege eder) --

          # Hedef için dedupe denetimi + itme TEK @lock kritik bölümünde;
          # hemen ardından doğum denemesi AYRI bir @lock penceresinde
          # (iki fazlı — tek büyük kritik bölüm İÇİNE ALMA). Doğum
          # başarısızsa iş kuyrukta kalır: yarım durum birikmez.
          # Dönen makbuz dizgesi bayt-bayt eski Harness#digest çıktısıdır;
          # submit_with_status aynı kabulü [makbuz, durum] ikilisi olarak
          # verir (:accepted|:duplicate|:full) — otomatik damıtım red'i
          # makbuz dizgesinden ayırt edebilsin diye (review #346).
          # goal_ordinal: goal-end auto-digest'in kanıt hedefi (tarama kartı 1,
          # 2026-11-01) — işe işlenir, brief goal kaydını kaynak gösterir.
          def submit_with_status(query, spawn: true, goal_ordinal: nil)
            target = Vocabulary.wiki_ref(query)
            # wiki.home is rebuilt from the compiled pages; a targeted digest
            # promises a page that would be overwritten immediately (issue #694).
            return [DistillGate.reserved_receipt(target), :reserved] if target == Vocabulary::HOME_REF

            # v2 §4-V5: aynı hedefli iş zaten kuyrukta ya da uçuştaysa makbuz
            # 'already queued' varyantına düşer — çift doğum yok.
            admission = @lock.synchronize do
              next :duplicate if @digest_targets.key?(target)
              next :full if @digest_targets.size >= @max_digest_jobs

              @pending_digests << Job.new(query: query, target: target, transcript_uris: source_transcript_uris, goal_ordinal: goal_ordinal)
              @digest_targets[target] = true
              :accepted
            end
            return [DistillGate.duplicate_receipt(query, target), admission] if admission == :duplicate

            return [DistillGate.full_receipt(target, @max_digest_jobs), admission] if admission == :full

            spawned = spawn ? spawn_job!(batch: false) : nil
            # REVIEW: patlak doğum "disabled" makbuzuyla yalanlanmasın (F2).
            failed_spawn = spawn && spawned.nil? && spawn_allowed?
            [DistillGate.receipt(query: query, target: target, spawned: !spawned.nil?, spawn_failed: failed_spawn), admission]
          end

          def submit(query, spawn: true) = submit_with_status(query, spawn: spawn)[0]

          # ---- Seam 2: worker thread'i (Harness#handle_subagent çağırır) ---

          # Ham subagent tamamlanma olayı. İş sicilden @lock altında
          # silinir, KİLİT BIRAKILIR, sonra supervisor.get + hasat TEK
          # kurtarma bölgesinde koşar: get/inst.result (hedeflenmemiş
          # double, kayıp kayıt) ve DistillGate.harvest (disk hatası, bozuk
          # satır) raise ederse iş kaybolmaz — hedefli iş kuyruğa geri
          # konur (review: sessiz-yutma sınıfı), toplu iş dürüstçe düşer.
          # Dönen değer: :compiled | :incomplete | :crashed | :rejected | nil.
          def completion_event(payload)
            job = @lock.synchronize { @distillers.delete(payload[:id].to_s) }
            return unless job

            crash_detail = nil
            outcome = begin
              inst = @supervisor.respond_to?(:get) ? @supervisor.get(payload[:id].to_s) : nil
              finish_body = inst.respond_to?(:result) ? inst.result : nil
              if payload[:state].to_s != "completed" || finish_body.nil?
                :incomplete
              else
                DistillGate.harvest(self, job, finish_body)
              end
            rescue StandardError => e
              crash_detail = "harvest crashed for #{job[:target] || 'batch compile'} (#{e.class}: #{e.message})"
              :crashed
            end

            case outcome
            when :compiled
              Vakanuvis.log_via(@dmesg, :info, "distiller compiled #{job[:target] || 'a wiki page'}")
            when :incomplete, :crashed
              if job[:target]
                detail = crash_detail || "distiller for #{job[:target]} ended state=#{payload[:state]}"
                retry_or_drop(job, detail)
              else
                Vakanuvis.log_via(@dmesg, :warn,
                                  crash_detail || "batch distiller ended state=#{payload[:state]} — compile dropped")
              end
            when :rejected then nil # kendi dalında detay loglandı (B6 ret sebebi + trim)
            else
              # Beklenmedik outcome — yanlış "schema ret" etiketi yerine
              # gerçek değeri yaz (future harvest sembolleri sessiz kalmasın).
              Vakanuvis.log_via(@dmesg, :warn, "distiller ended with unexpected outcome=#{outcome.inspect} — dropped, store untouched")
            end
            @lock.synchronize { @digest_targets.delete(job[:target]) } unless [:incomplete, :crashed].include?(outcome)
            outcome
          end

          # ---- Seam 3: worker thread'inin flush noktası (Harness#maintain) --

          # Toplu doğum kararı kirli işarete bağlıdır (v2 §4-V5): kalıcı içerik
          # değişmediyse yakılmaz; requeue'lu hedefli işler temizken bile yeniden doğar (#767).
          def flush_tick
            retry_pending = @lock.synchronize { @retry_pending }
            spawned = spawn_job!(batch: true) if dirty? || retry_pending
            @lock.synchronize { @retry_pending = @pending_digests.any?(&:target) } if retry_pending
            spawned
          end

          # Salt-okunuma peeki (test/kurcalama yüzeyi): kuyruğun başını
          # gösterir — tüketmez. Üretim görünürlüğü aşağıdaki job_targets'tır.
          def peek_job(batch: false)
            @lock.synchronize { @pending_digests.first || (batch ? Job.new(batch: true) : nil) }
          end

          # İş defteri görünümü (issue #100 P2b): kuyruktaki + uçuştaki
          # hedefler. @lock altında YALNIZ kuyruk/sicil okunur — store'a
          # dokunulmaz (kilit sırası tekyönlü kalır).
          def job_targets
            @lock.synchronize do
              { queued: @pending_digests.map { |j| j[:target] || "batch compile" },
                in_flight: @distillers.values.map { |j| j[:target] || "batch compile" } }
            end
          end

          # Başarılı derlemenin hemen ardından DistillGate çağırır — ayak izi
          # o anki hale snapshot'lanır; sonraki flush ancak YENİ kalıcı
          # içerikte doğum kararı verir. Snapshot'ın kendisi patlarsa sayfa
          # zaten başarılı yazılmıştır: gate kirli kalır (bir sonraki
          # flush'ta yeniden snapshot denenir) — ekonomi kaybı, doğruluk değil.
          def mark_compiled!
            @lock.synchronize { @compile_footprint = footprint }
          end

          # Oturum annal'ının rubik:// URI'si (DistillGate.brief kaynak
          # listesi için okur). Annal yoksa nil — brif o kaynağı listelemez.
          def session_annal_uri
            rec = @store.get(type: "note", id: Vocabulary.session_ref(@session_slug))
            rec && @store.uri_for("note", rec["id"])
          end

          private

          # Doğum kararı: digest kuyruğu önceliklidir. İş claim→spawn→confirm
          # dizisiyle TEK kapıdan (@lock) alınır: maestro thread'i (submit)
          # ile worker'ın flush'u aynı iş için çift doğum yarışamaz; doğum
          # başarısızsa iş kuyruğa geri konur, sonraki flush'ta yeniden
          # denenir.
          def spawn_job!(batch:)
            return unless spawn_allowed?

            @lock.synchronize do
              job = claim_job(batch: batch)
              next unless job

              begin
                inst = @supervisor.spawn(
                  role: DISTILLER_ROLE, prompt: DistillGate.brief(self, job), type_name: TYPE_NAME,
                  # parent_id omitted — the root plane is spawn's default
                  # (ConversationId::ROOT_ID); storage stays plane-blind.
                  max_steps: @max_steps, model: @model || "inherit"
                )
                confirm(inst.id, job)
                Vakanuvis.log_via(@dmesg, :info, "distiller spawned for #{DistillGate.job_description(job)}")
                inst
              rescue StandardError => e
                restore_job(job)
                Vakanuvis.log_via(@dmesg, :warn,
                                  "distiller spawn failed (#{DistillGate.job_description(job)}): #{e.class}: #{e.message}")
                nil
              end
            end
          end

          # Requeue while attempts remain; after the cap release the slot and
          # leave a durable trace (an uncompilable target must not respawn forever, #694).
          def retry_or_drop(job, detail)
            attempts = job[:attempts].to_i + 1
            if attempts < MAX_DISTILLER_ATTEMPTS
              job[:attempts] = attempts
              @lock.synchronize do
                @pending_digests << job
                @retry_pending = true
              end
              Vakanuvis.log_via(@dmesg, :warn,
                                "#{detail} — digest requeued (attempt #{attempts}/#{MAX_DISTILLER_ATTEMPTS})")
            else
              @lock.synchronize { @digest_targets.delete(job[:target]) }
              persist_digest_failure(job, attempts)
              Vakanuvis.log_via(@dmesg, :warn,
                                "#{detail} — digest dropped after #{attempts} failed attempts; see the persisted failure note")
            end
          end

          def persist_digest_failure(job, attempts)
            slug = Vocabulary.wiki_slug(job[:target]) || Vocabulary.slug(job[:target])
            Vakanuvis.upsert(
              @store, type: "note", ref: "annal.digest-failed.#{slug}",
                      title: "Digest failed — #{job[:target]}",
                      body: "- Target: #{job[:target]}\n- Query: #{AnnalWriter.one_line(job[:query], 120)}\n" \
                            "- Failed attempts: #{attempts}",
                      tags: Vocabulary::ANNAL_TAGS,
                      links: { "target" => job[:target].to_s }
            )
          rescue StandardError => e
            Vakanuvis.log_via(@dmesg, :warn,
                              "could not persist digest failure note for #{job[:target]} (#{e.class}: #{e.message})")
          end

          # Bus yoksa hasat da olamaz (damıtıcının tamamlanma olayı gelmez):
          # doğum kapısı kapalı kalır, makbuz dürüst kalır.
          def spawn_allowed?
            @enabled && @event_bus.respond_to?(:subscribe) &&
              @supervisor.respond_to?(:spawn) &&
              @supervisor.respond_to?(:type_registry) && @supervisor.type_registry.get(TYPE_NAME)
          end
          # Genel durum sorgusu (inceleme turu 2): Harness, kabul edilen
          # digest topic'lerinin hiç derlenemeyeceğini dürüstçe
          # bildirmek için doğum kapısını sorabilir olmalı.
          public :spawn_allowed?

          # Aşağısı YALNIZ @lock altından çağrılır (çağıran: submit /
          # spawn_job! / completion_event) — kendi kilidi almaz.
          def claim_job(batch: false)
            @pending_digests.shift || (batch ? Job.new(batch: true, transcript_uris: source_transcript_uris) : nil)
          end

          def restore_job(job)
            @pending_digests.push(job) if job[:target]
          end

          def confirm(inst_id, job)
            @distillers[inst_id.to_s] = job
          end

          def dirty?
            @lock.synchronize { @compile_footprint.nil? || @compile_footprint != footprint }
          end

          # Kalıcı içerik ayak izi: sabit id + içerik hash'i + durum.
          # Annal'ın turn satırları ve tavan kesme işareti ayıklanır; diğer
          # not değişiklikleri ve kart/sayfa güncellemeleri kirletir.
          def footprint
            ["memory", "wiki", "note"].flat_map do |type|
              @store.list(type: type).sort_by(&:id).map do |summary|
                record = @store.get(type: type, id: summary.id)
                next [type, summary.id, nil] unless record

                hash = record["hash"]
                if type == "note" && (Vocabulary::ANNAL_TAGS - Array(record["tags"])).empty?
                  body = record["body"].to_s.lines.grep_v(/\A- \[\d+\] turn .*\(event=turn\.\d+\.[^)]*\)\s*\z/).reject { |l| l.strip == AnnalWriter::TRIM_MARKER }.join.rstrip
                  hash = Digest::SHA256.hexdigest([record["title"], body, record["tags"], record["links"]].to_json)
                end
                [type, summary.id, hash, record["status"]]
              end
            end
          end

          # Kaynak disiplini (v2 §4-V4): yalnız status=completed transcript
          # satırları; kronikçinin kendi etiketlileri hariç — özyinelemeli
          # kaynak kirliliği. En yeni N satır (updated_at, sonra row) —
          # deterministik sıra.
          def source_transcript_uris
            summaries = @store.list(type: "transcript").reject do |s|
              s.status != Vocabulary::TRANSCRIPT_COMPLETED || Array(s.tags).include?(Vocabulary::BASE_TAG)
            end
            summaries.sort_by { |s| [s.updated_at.to_s, s.row.to_i] }
                     .last(Harness::SOURCE_TRANSCRIPT_LIMIT)
                     .map { |s| @store.uri_for("transcript", s.id) }
          end
        end
      end
    end
  end
end
