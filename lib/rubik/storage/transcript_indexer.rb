# frozen_string_literal: true

require "json"
require_relative "../log"
require_relative "../security/redactor"
require_relative "../tools/truncator"
require_relative "../uris"
require_relative "../llm/content_blocks"

module Rubik
  module Storage
    # Subagent tamamlanınca transcript'ı depoya indeksler (supervisor
    # handle_subagent_completion'dan tek satır çağrılır). Gövde task +
    # final result merkezli deterministik kompozisyondur (2026-10-10
    # transcript sağlık paketi): system-prompt metni arama korpusuna HİÇ
    # girmez; sonuç metni aranabilir olur ("hangi subagent kırmızı
    # bildirdi?" sorusu görevle değil sonuçla bulunur). Tam kopya zaten
    # rubik://subagent/<storage-id>/transcript üzerinden okunur.
    # Başarısızlık asla subagent akışını bozmaz — uyarı basılır (AGENTS.md
    # §5: sessiz yutma yok, yarım durum birikmez).
    module TranscriptIndexer
      module_function

      # Gövde parçası başına üst sınır (~1-2KB): task ve result kendi
      # içinde kırpılır, fazlalık işaretlenir.
      PART_LIMIT = 1200

      def index(store, inst)
        return unless store && inst

        file = inst.transcript_uri.to_s
        result_ref = inst.respond_to?(:result_ref) ? inst.result_ref : nil
        # Gerçek upsert: alias üzerinden varsa mevcut id güncellenir — resume
        # sonrası ikinci tamamlanma yinelenen transcript varlığı yaratmaz.
        ref = Rubik::Uris.transcript_ref(inst.storage_id)
        existing = store.get(type: "transcript", id: ref)
        links = {
          "subagent_id" => inst.storage_id.to_s,
          # The raw path is forensics-only (read_file denies it): the
          # canonical read route rides in the entity itself so recall
          # consumers land on show_file in one hop (issue #97 finding 5).
          "canonical" => Rubik::Uris.subagent_transcript(inst.storage_id),
          "transcript" => file
        }
        # Issue #122: the searchable summary also points at the paginated
        # retained-result route. Availability is session-scoped (archive TTL),
        # so this is a pointer with explicit expiration semantics, not a
        # promise of unbounded retention.
        links["result"] = result_ref if result_ref
        store.put(
          type: "transcript",
          title: "[#{inst.type_name}] #{inst.role} (#{inst.id}) — #{inst.state}",
          body: entity_body(inst, file, result_ref: result_ref),
          tags: [inst.type_name.to_s, inst.state.to_s].uniq,
          links: links,
          status: inst.state.to_s,
          id: existing&.[]("id"),
          ref: ref
        )
      rescue StandardError => e
        label = inst.respond_to?(:id) ? inst.id : inst.class
        Rubik::Log.warn(:storage, "[Storage] transcript index failed for #{label}: #{e.class}: #{e.message}")
      end

      # Task: transcript dosyasındaki İLK user satırı (seed'deki brif);
      # dosya yoksa inst.prompt'a düşer ve dürüst marker taşır. Result:
      # terminalde nil kalabilir (failed) — gövde yine kurulur, state
      # satırı düşer. System satırı bu kompozisyona asla girmez. Dosyadan
      # gelmeyen her metin (prompt fallback, inst.result) HAM memory'den
      # gelir — kalıcı+aranabilir gövdeye girmeden Redactor'dan geçer
      # (dosya tarafının maskeleme paritesi; review bulgusu).
      def entity_body(inst, file, result_ref: nil)
        task = first_user_task(file)
        task_part = if task
                      "[task] #{clip(task)}"
                    elsif inst.respond_to?(:prompt)
                      "[task] #{clip(redact(inst.prompt.to_s))} (transcript file unavailable)"
                    else
                      "[task] (transcript file unavailable)"
                    end

        result = inst.respond_to?(:result) ? redact(inst.result.to_s) : ""
        result_part = result.empty? ? "[state] #{inst.state} — no result recorded" : "[result] #{clip(result)}"
        body = "#{task_part}\n#{result_part}"
        return body unless result_ref && inst.respond_to?(:state) && inst.state.to_s == "completed"

        "#{body}\n[retrieve] #{result_ref} — full retained result, paginated (manage_subagents action 'result')"
      end

      def redact(text)
        Rubik::Security::Redactor.redact(text)
      end

      # foreach: task için tüm dosyayı belleğe almak yok; ilk user satırında
      # durur. UTF-8 kilitli okuma: transcript dosyaları UTF-8 yazılır;
      # işlem dış kodlaması (Windows TR yereli) başlık alıntısını bozmasın
      # (store.rb load_records ile aynı disiplin). Okuma/parse arızası
      # sessiz yutulmaz: uyarı basılır, inst.prompt fallback'i döner.
      def first_user_task(file)
        return nil unless File.exist?(file)

        File.foreach(file, encoding: "UTF-8") do |line|
          row = parse_row(line, file: file)
          next unless row.is_a?(Hash) && row["role"] == "user"

          content = Rubik::LLM::ContentBlocks.text_of(row["content"])
          return content unless content.empty?
        end
        nil
      rescue StandardError => e
        Rubik::Log.warn(:storage, "[Storage] transcript task read failed for #{file}: #{e.class}: #{e.message}")
        nil
      end

      # Malformed JSONL rows are skipped (parse → nil), not fatal: a torn or
      # hand-edited transcript must not break task extraction. The failure
      # still surfaces at debug level with file context, so a recurring
      # corruption pattern is diagnosable without pinning tests to private
      # internals.
      def parse_row(line, file: nil)
        JSON.parse(line)
      rescue StandardError => e
        redacted = redact(e.message.to_s)
        Rubik::Log.debug(:storage, "[Storage] transcript row parse failed in #{file || 'unknown file'}: #{e.class}: #{redacted.chars.first(120).join}")
        nil
      end

      def clip(text)
        text = text.to_s.scrub
        Rubik::Tools::Truncator.clip(text, PART_LIMIT, separator: "\n")
      end
    end
  end
end
