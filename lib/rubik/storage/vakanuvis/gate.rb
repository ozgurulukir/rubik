# frozen_string_literal: true

module Rubik
  module Storage
    module Vakanuvis
      # Düzlem 2'nin durumlu yarısı: digest kuyruğu, doğum sicili, kirli işaret.
      # ctx servisi DEĞİLDİR, kendi thread'i YOKTUR; ömrü sahibi Harness'indir.
      # Tek kilit (@lock) kuyruk + sicil + kirli işareti sahiplenir; sıra tekyönlüdür
      # (@lock altında yalnız store/supervisor; Harness @monitor'u ASLA alınmaz).
      module DistillGate
        # Kurucu enjeksiyonuyla çalışır: store/supervisor/event_bus dışarıdan verilir — Harness'e geri dokunmaz.
        class Gate
          DEFAULT_MAX_DIGEST_JOBS = 100
          MAX_DISTILLER_ATTEMPTS = 3 # uncompilable targets must not respawn forever (#694)
          DEFAULT_LEASE_TTL = 300 # lost completion must not pin a capacity slot (#1033)
          attr_reader :store, :supervisor, :dmesg, :session_slug, :max_steps, :model

          def initialize(store:, max_steps:, session_slug:, supervisor: nil, dmesg: nil,
                         event_bus: nil, enabled: true, model: nil, max_digest_jobs: DEFAULT_MAX_DIGEST_JOBS,
                         clock: nil, lease_ttl: nil)
            raise ArgumentError, "max_digest_jobs must be a positive integer" unless max_digest_jobs.is_a?(Integer) && max_digest_jobs.positive?

            @max_digest_jobs = max_digest_jobs
            @digest_targets = {}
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
            @lease_deadlines = {}
            @dropped = 0 # jobs retired after the attempt cap / lease expiry
            @dropped_events = 0 # harness-side event losses reported for metrics
            @clock = clock || -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }
            @lease_ttl = (lease_ttl || DEFAULT_LEASE_TTL).to_f
            @lock = Mutex.new
            # v2 §4-V5: kalıcı içerik değişmediyse toplu damıtıcı doğmaz; turn satırları ayak izini değiştirmez.
            @compile_footprint = nil
            @retry_pending = false # a requeued digest awaits a tick even when clean (#767)
          end

          # ---- Seam 1: maestro tool thread'i (Harness#digest delege eder) --

          # Dedupe + itme TEK @lock bölümünde, doğum AYRI pencerede (iki fazlı —
          # tek büyük kritik bölüm İÇİNE ALMA); doğum başarısızsa iş kuyrukta kalır.
          # Makbuz bayt-bayt eski Harness#digest çıktısıdır; status ikilisi otomatik
          # damıtım red'ini makbuzdan ayırt eder (review #346). goal_ordinal brif'e goal kaydını ekler.
          def submit_with_status(query, spawn: true, goal_ordinal: nil)
            target = Vocabulary.wiki_ref(query)
            # wiki.home rebuilt from compiled pages; a targeted digest promises an overwritten page (#694).
            return [DistillGate.reserved_receipt(target), :reserved] if target == Vocabulary::HOME_REF

            # In-flight/queued target dedupes to 'already queued' — no double spawn.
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
            failed_spawn = spawn && spawned.nil? && spawn_allowed? # patlak doğum "disabled" alibi'sine yalanlanmasın (F2)
            [DistillGate.receipt(query: query, target: target, spawned: !spawned.nil?, spawn_failed: failed_spawn), admission]
          end

          def submit(query, spawn: true) = submit_with_status(query, spawn: spawn)[0]

          # ---- Seam 2: worker thread'i (Harness#handle_subagent çağırır) ---

          # Sicilden @lock altında silinir, KİLİT BIRAKILIR, sonra supervisor.get +
          # hasat TEK kurtarma bölgesinde koşar: get/harvest raise ederse iş kaybolmaz —
          # hedefli iş geri kuyruğa, toplu iş dürüstçe düşer. Dönen: :compiled|:incomplete|:crashed|:rejected|nil.
          def completion_event(payload)
            job = @lock.synchronize do
              id = payload[:id].to_s
              @lease_deadlines.delete(id)
              @distillers.delete(id)
            end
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
              # Beklenmedik outcome — yanlış "schema ret" etiketi yerine gerçek değeri yaz.
              Vakanuvis.log_via(@dmesg, :warn, "distiller ended with unexpected outcome=#{outcome.inspect} — dropped, store untouched")
            end
            @lock.synchronize { @digest_targets.delete(job[:target]) } unless [:incomplete, :crashed].include?(outcome)
            outcome
          end

          # ---- Seam 3: worker thread'inin flush noktası (Harness#maintain) --

          # Toplu doğum kirli işarete bağlıdır (v2 §4-V5); requeue'lu hedefli işler temizken de doğar (#767).
          def flush_tick
            expire_stale_leases!
            retry_pending = @lock.synchronize { @retry_pending }
            spawned = spawn_job!(batch: true) if dirty? || retry_pending
            @lock.synchronize { @retry_pending = @pending_digests.any?(&:target) } if retry_pending
            spawned
          end

          # Salt-okunur test/kurcalama peek'i — tüketmez; üretim görünürlüğü job_targets'tır.
          def peek_job(batch: false)
            @lock.synchronize { @pending_digests.first || (batch ? Job.new(batch: true) : nil) }
          end

          # İş defteri: kuyruktaki + uçuştaki hedefler. @lock altında YALNIZ kuyruk/sicil okunur — store'a dokunulmaz.
          def job_targets
            @lock.synchronize do
              result = { queued: @pending_digests.map { |j| j[:target] || "batch compile" },
                         in_flight: @distillers.values.map { |j| j[:target] || "batch compile" } }
              # Opsiyonel anahtarlar sessiz (kayıpsız) şekli bayt-stabil tutar; sayaçlar yalnız kayıp varsa görünür.
              result[:dropped] = @dropped if @dropped.positive?
              result[:dropped_events] = @dropped_events if @dropped_events.positive?
              result
            end
          end

          # Harness-side event losses may have swallowed a completion — feed the count for metrics; lease is the recovery.
          def note_dropped_events(count = 1)
            @lock.synchronize { @dropped_events += count.to_i }
          end

          # Başarılı derlemede ayak izi snapshot'lanır; sonraki flush ancak YENİ kalıcı içerikte doğar.
          # Snapshot patlarsa sayfa yazılmıştır: gate kirli kalır (ekonomi kaybı, doğruluk değil).
          def mark_compiled!
            @lock.synchronize { @compile_footprint = footprint }
          end

          # Oturum annal URI'si (brif kaynak listesi); annal yoksa nil.
          def session_annal_uri
            rec = @store.get(type: "note", id: Vocabulary.session_ref(@session_slug))
            rec && @store.uri_for("note", rec["id"])
          end

          private

          # Claim→spawn→confirm TEK @lock kapısından: maestro submit ile worker flush çift doğum yarışamaz;
          # doğum başarısızsa iş kuyruğa geri konur, sonraki flush'ta yeniden denenir.
          def spawn_job!(batch:)
            return unless spawn_allowed?

            @lock.synchronize do
              job = claim_job(batch: batch)
              next unless job

              begin
                inst = @supervisor.spawn(
                  role: DISTILLER_ROLE, prompt: DistillGate.brief(self, job), type_name: TYPE_NAME,
                  # parent_id omitted — root plane is spawn's default; storage stays plane-blind.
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

          # Requeue while attempts remain; after the cap release the slot and leave a durable trace (#694).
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
              # Retired job's key reconciled with the capacity ledger; drop counted for job_targets.
              @lock.synchronize do
                @digest_targets.delete(job[:target])
                @dropped += 1
              end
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

          # Bus yoksa hasat da olamaz: doğum kapısı kapalı, makbuz dürüst.
          def spawn_allowed?
            @enabled && @event_bus.respond_to?(:subscribe) &&
              @supervisor.respond_to?(:spawn) &&
              @supervisor.respond_to?(:type_registry) && @supervisor.type_registry.get(TYPE_NAME)
          end
          # Harness, hiç derlenemeyen topic'leri dürüstçe bildirmek için doğum kapısını sorar.
          public :spawn_allowed?

          # YALNIZ @lock altından çağrılır (submit / spawn_job! / completion_event) — kendi kilidi almaz.
          def claim_job(batch: false)
            @pending_digests.shift || (batch ? Job.new(batch: true, transcript_uris: source_transcript_uris) : nil)
          end

          def restore_job(job)
            @pending_digests.push(job) if job[:target]
          end

          def confirm(inst_id, job)
            key = inst_id.to_s
            @distillers[key] = job
            @lease_deadlines[key] = @clock.call + @lease_ttl
          end

          # Lost-completion watchdog (#1033): expire confirmed leases on a later flush.
          # Gather under @lock, then retry_or_drop outside it (no re-entrancy); batch has no target to reclaim.
          def expire_stale_leases!
            now = @clock.call
            expired = @lock.synchronize do
              @distillers.keys.filter_map do |id|
                next if (@lease_deadlines[id] || Float::INFINITY) > now

                job = @distillers.delete(id)
                @lease_deadlines.delete(id)
                job
              end
            end
            return if expired.empty?

            expired.each do |job|
              if job[:target]
                retry_or_drop(job, "digest lease expired before completion")
              else
                Vakanuvis.log_via(@dmesg, :warn, "batch digest lease expired before completion — compile dropped")
              end
            end
          end

          def dirty?
            @lock.synchronize { @compile_footprint.nil? || @compile_footprint != footprint }
          end

          # Kalıcı içerik ayak izi: sabit id + hash + durum; annal turn satırları ve kesme işareti ayıklanır.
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

          # Kaynak disiplini (v2 §4-V4): yalnız status=completed transcript'ler, kronikçi etiketlileri hariç.
          # En yeni N satır (updated_at, row) — deterministik sıra.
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
