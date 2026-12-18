# frozen_string_literal: true

require "digest"

module Rubik
  module Storage
    # Vakanüvis — arka plan kronikçisi (plan 2026-10-04, kararlar K1-K9).
    # Saray kronikcisi metaforu: maestro'nun (padişah) turn'ünü ASLA
    # uyarmaz (re-uyandırma kümesinin tamamen dışında; yalnız dmesg/stderr),
    # olay sınırlarında deterministik annal yazar (Düzlem 1, LLM'siz),
    # gerektiğinde sınırlı otonomlu damıtıcı subagent doğurur (Düzlem 2,
    # LLM'li — öneri üretir, yazmayı daima Düzlem 1 yapar).
    #
    #   ref grammar : annal.session.<slug> / annal.goal.<n>  (note tipi)
    #                mem.<topic-slug>                        (memory tipi)
    #                wiki.home / wiki.<slug>                 (wiki tipi)
    #   konfig     : subagents.vakanuvis.* (operatör-only; K1 defaults ON)
    #
    # Determinizm garantileri (§4.2): kararlarda duvar saati YOK (sadece
    # olay sırası), sabit ref grammar, her yazım ref-bazlı gerçek upsert
    # (içerik hash'i değişmediyse put atlanır — version sabit), tek worker
    # + FIFO kuyruk, taşmada drop-oldest + warn.
    #
    # Ref gramerinin, etiket dağarcığının ve status sözlüğünün TEK evi
    # Vocabulary'dir (vakanuvis/vocabulary.rb).
    module Vakanuvis
      module_function

      # Ref-bazlı GERÇEK upsert (Store'da ref ile ikinci put yeni satır
      # açtığı için — store.rb §2.3 bulgusu): ref üzerinden mevcut kaydı
      # bulur; içerik değişmediyse DOKUNMAZ (version/updated_at sabit —
      # replay idempotent), değiştiyse AYNI id ile günceller (refs/linkler
      # kopmaz). Dönen kayda "skipped" tanıklığı eklenir.
      def upsert(store, type:, ref:, title:, body: "", tags: [], links: {}, status: Vocabulary::STATUS_ACTIVE, allow_title_change: false)
        existing = store.get(type: type, id: ref)
        # Issue #1037: different topics can canonicalize to the same ref
        # ("alpha beta" and "alpha-beta"). A card at that ref with a DIFFERENT
        # title is a different record — never overwrite it silently. Move the
        # new record to a deterministic sibling ref derived from its title;
        # replaying the same events lands on the same sibling (same title ⇒
        # same hash), and a same-title rewrite still updates in place.
        # The guard applies only when the caller derived ref from the title
        # (MemorySteward.record). A digest compile pins the ref from the job
        # target and derives the title independently from the page H1, so it
        # passes allow_title_change: true to update the canonical ref in place.
        collidable = ["memory", "wiki"].include?(type.to_s) && ref.to_s != Vocabulary::HOME_REF
        guard_collision = !allow_title_change && collidable && existing && existing["title"].to_s != title.to_s
        ref, existing = collision_sibling(store, type, ref, title) if guard_collision
        return existing.merge("skipped" => true) if existing && content_unchanged?(existing, title, body, tags, links, status)

        store.put(type: type, title: title, body: body, tags: tags, links: links,
                  status: status, id: existing&.[]("id"), ref: ref)
             .merge("skipped" => false)
      end

      # Deterministic sibling ref for a slug collision. The hash comes only
      # from the title, so the same topic always resolves to the same sibling;
      # a numeric tail breaks the (astronomically unlikely) hash collision.
      def collision_sibling(store, type, ref, title)
        suffix = Digest::SHA256.hexdigest(title.to_s)[0, 6]
        candidate = "#{ref}-#{suffix}"
        attempt = 0
        occupant = store.get(type: type, id: candidate)
        while occupant && occupant["title"].to_s != title.to_s
          attempt += 1
          candidate = "#{ref}-#{suffix}-#{attempt}"
          occupant = store.get(type: type, id: candidate)
        end
        [candidate, occupant]
      end

      # K2 supersede: iz bırak — status "superseded" + superseded_by
      # link'i (halefi kim: yeni kayıt id'si ya da "forget").
      def supersede_record(store, record, by:)
        links = record["links"].to_h.merge("superseded_by" => by.to_s)
        store.put(type: record["type"], title: record["title"], body: record["body"],
                  tags: record["tags"], links: links, status: Vocabulary::STATUS_SUPERSEDED, id: record["id"])
      end

      # Vakanüvis'in kendi dmesg etiketi (K6): sessizlik sözleşmesi
      # gereği notice YOK — sadece dmesg/stderr düzlemi.
      SUBSYSTEM = :storage

      # Konu-adlı uyarıların SON İZİ buradır: iki havuz da patlarsa bile
      # mesaj stderr'e düşer — kayıp iz yok (review #346 F2).
      def log_via(dmesg, level, message)
        dmesg.respond_to?(:log) ? dmesg.log(SUBSYSTEM, level, message) : Rubik::Log.send(level, SUBSYSTEM, message)
      rescue StandardError
        begin
          Rubik::Log.warn(SUBSYSTEM, message)
        rescue StandardError
          Rubik::Log.warn(:vakanuvis, message.to_s)
        end
      end

      def content_unchanged?(existing, title, body, tags, links, status)
        existing["title"] == title.to_s &&
          existing["body"] == body.to_s &&
          existing["tags"] == Array(tags).map(&:to_s).reject { |t| t.strip.empty? }.uniq.sort &&
          existing["links"] == links.to_h { |k, v| [k.to_s, v.to_s] }.sort.to_h &&
          existing["status"] == status.to_s
      end

      # Mükerrer otomatik-damıtım kabulü (issue #351 F9): "already queued"
      # sessiz başarı sayılmaz — mevcut iş değişmez, bu goal kaydına
      # bağlanmaz; iz satırı düşer. Dönen true çağrı yerindeki kısa-devre
      # koşuluna hizmet eder (mükerrer stranded DEĞİLDİR, yeniden kuyruğa
      # girmez — var olan iş hedefi zaten derliyor).
      def log_duplicate_digest(dmesg, topic, goal_ordinal)
        note = goal_ordinal ? "goal record ##{goal_ordinal} not attached; " : ""
        log_via(dmesg, :warn, "auto-digest duplicate for '#{topic}' — #{note}existing job keeps its own context")
        true
      end
    end
  end
end

require_relative "../log"
require_relative "vakanuvis/vocabulary"
require_relative "vakanuvis/annal_writer"
require_relative "vakanuvis/memory_steward"
require_relative "vakanuvis/wiki_skeleton"
require_relative "vakanuvis/distill_gate"
require_relative "vakanuvis/footprint"
require_relative "vakanuvis/recall"
require_relative "vakanuvis/job"
require_relative "vakanuvis/gate"
require_relative "vakanuvis/harness"
require_relative "vakanuvis/orientation"
require_relative "vakanuvis/service"
