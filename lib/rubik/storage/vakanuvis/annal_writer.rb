# frozen_string_literal: true

require "digest"

module Rubik
  module Storage
    module Vakanuvis
      # Vakayiname: ham annal yazarı (Düzlem 1, deterministik). Olay
      # özeti SATIRLARI üretir ve ref-bazlı upsert ile note tipine ekler.
      # Gövdede duvar saati YOK — aynı olay dizisi aynı gövdeyi üretir
      # (content hash sabit kalır, replay'de put atlanır). Her satırın
      # sonundaki `(event=<anahtar>)` hem okunabilir hem yeniden teslim
      # tekilleştirme (dedup) anahtarıdır.
      module AnnalWriter
        # Long-session bound (issue #767): append rewrites the note in full on
        # every event, so an uncapped body makes each append O(n) and the
        # flush-tick footprint re-read quadratic (2000 appends ≈ 130 KB).
        MAX_BODY_LINES = 400
        # Stable text — no counters — so a trim cannot churn the content hash;
        # the gate's annal footprint excludes this line explicitly. It carries
        # no "(event=...)" key so it can never poison the dedup scan.
        TRIM_MARKER = "- earlier annal lines trimmed to keep this note bounded"

        module_function

        def session_title(slug) = "Vakanüvis session annal — #{slug}"

        def goal_title(ordinal, goal_text) = "Goal ##{ordinal} — #{one_line(goal_text, 60)}"

        # Subagent tamamlanma satırı. storage_id yoksa (eski yayıncılar /
        # test ikizleri) konuşma id'sine düşer — transcript ref'i o anlık
        # çözümlenemez, olay yine de kaydedilir.
        def subagent_line(seq, payload)
          sid = payload[:storage_id].to_s
          sid = payload[:id].to_s if sid.empty?
          role = one_line(payload[:role], 40)
          state = payload[:state].to_s
          "- [#{seq}] subagent #{sid} role=#{role} state=#{state} (event=subagent.#{sid}.#{state})"
        end

        # Goal bitiş satırı (+ annal başlık satırı olarak goal metni).
        def goal_lines(seq, payload)
          state = payload[:status].to_s
          head = "- [#{seq}] goal status=#{state} steps=#{payload[:steps]}/#{payload[:max_steps]}"
          head += " error=#{one_line(payload[:last_error], 80)}" unless payload[:last_error].to_s.empty?
          [["goal.#{payload[:goal_ordinal]}.#{state}", "#{head} (event=goal.#{payload[:goal_ordinal]}.#{state})"]]
        end

        # Askı satırı (issue #350): anahtar PEEK sırası DEĞİL hedef
        # kimliğidir. Askı peek'lediği sıraya ait görünür; araya başka bir
        # goal bitişi girerse peek yanlış kayda bağlanır, iki askı aynı
        # peek'i paylaşınca dedup ikinci satırı yutar. Kimlik = ledger_id
        # (goal.ledger açıkken post_lifecycle'nin damgası), yoksa goal
        # metninin slug'ı; steps + hata özeti anahtara işlenir — gerçek
        # yeniden teslim düşer, içerik değişen askı kalır. Satır goal=
        # tek-satırını da taşır: sıra bağlantısı kalkınca metnin kendisi
        # dürüst bağdır (goal kaydı askıda henüz mint edilmez).
        def suspend_line(seq, payload)
          ledger = payload[:ledger_id].to_s
          identity = ledger.empty? ? Vocabulary.slug(payload[:goal]) : ledger
          head = "- [#{seq}] goal status=suspended steps=#{payload[:steps]}/#{payload[:max_steps]}"
          head += " error=#{one_line(payload[:last_error], 80)}" unless payload[:last_error].to_s.empty?
          head += " ledger=#{one_line(ledger, 40)}" unless ledger.empty?
          head += " goal=#{one_line(payload[:goal], 60)}"
          error = payload[:last_error].to_s
          err_part = error.empty? ? "ok" : Digest::SHA256.hexdigest(error)[0, 8]
          key = "goal.suspend.#{identity}.#{payload[:steps]}.#{err_part}"
          [[key, "#{head} (event=#{key})"]]
        end

        # Olay-kimliği eki (issue #351 F7): handle_event'in kurtarma
        # günlüğü tek başına kind ile askı satırını bitiş satırından
        # ayırt edemez — düşen kronik satırının kimliği status + goal
        # tek-satırıdır (bitiş ayrıca maintain(goal_end: true)'i atlar).
        # Üretilemezse boş dizgi; günlük satırı asla patlamaz.
        def event_context(kind, payload)
          return "" unless payload.is_a?(Hash)

          case kind
          when :goal then " status=#{payload[:status]} goal=#{one_line(payload[:goal], 40)}"
          when :subagent then " id=#{payload[:storage_id] || payload[:id]} state=#{payload[:state]}"
          when :turn then " kind=#{payload[:kind]} prompt=#{one_line(payload[:prompt], 40)}"
          else ""
          end
        end

        # Kök-turn satırı (root-turn planı 2026-10-04): REPL turn'ünün
        # deterministik özeti. Boş alan (tools/tokens) satırda görünmez;
        # ordinal harness-lokal sayaçtan gelir, anahtar turn.<n>.<kind>.
        # Dönüş [anahtar, satır] çifti (goal_lines disiplini) — anahtar
        # tek yerde kurulur, dedup ile çelişemez.
        def turn_line(seq, ordinal, payload)
          head = "- [#{seq}] turn #{ordinal} kind=#{payload[:kind]} prompt=#{one_line(payload[:prompt], 80)}"
          head += " tools=#{one_line(payload[:tools], 60)}" unless payload[:tools].to_s.empty?
          # Derinlemesine savunma: üretici (TurnRecorder) Hash'i skalerlese
          # de turn_line kendi başına Hash token sayacına (Loop'ün
          # {input:, output:}) dayanıklı olmalı — satır asla düşmez.
          # Numeric olmayan üye sessizce elenir (üretici göndermez; kural).
          raw_tokens = payload[:tokens]
          tokens = if raw_tokens.is_a?(Hash)
                     raw_tokens.values.filter_map { |v| v.to_i if v.respond_to?(:to_i) }.sum
                   else
                     raw_tokens.to_i
                   end
          head += " tokens=#{tokens}" if tokens.positive?
          head += " outcome=#{one_line(payload[:outcome], 120)}"
          key = "turn.#{ordinal}.#{payload[:kind]}"
          [key, "#{head} (event=#{key})"]
        end

        def goal_header_line(goal_text)
          text = one_line(goal_text, 200)
          "goal: #{text}"
        end

        # Satır ekleme + tekilleştirme: body'de SATIR SONU (event=anahtar)
        # taşıyan satır bir daha yazılmaz (olay yeniden teslimi — resume
        # sonrası ikinci tamamlanma gibi — yinelenen satır açmaz). Bağ
        # (end_with?) zorunludur: serbest metin alanları (goal=, error=,
        # prompt= …) bir "(event=X)" dizgisi TAŞIYABİLİR; gövde-geniş
        # include taraması o dizgiyi sahte anahtar sayıp gelecekteki
        # gerçek X satırını sessizce yutardı (review #353: zehirlenmiş
        # dedup). Anahtar daima satırı bitirdiğinden bağ tarama hem dürüst
        # hem ucuzdur.
        def append(store, ref:, title:, tags: Vocabulary::ANNAL_TAGS, links: {}, lines: [])
          existing = store.get(type: "note", id: ref)
          body = existing ? existing["body"].to_s : ""
          settled_keys = dedup_keys(body)
          fresh = lines.reject { |key, _line| settled_keys.include?(key.to_s) }
          return existing if existing && fresh.empty?

          merged = ([body] + fresh.map { |_key, line| line }).reject { |l| l.to_s.strip.empty? }.join("\n")
          Vakanuvis.upsert(store, type: "note", ref: ref, title: title, body: capped_body(merged),
                                  tags: tags, links: links, status: Vocabulary::STATUS_ACTIVE)
        end

        # One O(n) pass over the loaded body yields an O(1)-membership key set.
        # Rebuilt from the freshly read body on every append, so an external
        # edit or a cap trim invalidates it naturally — no stale cache. The
        # suffix scan mirrors end_with?("(event=KEY)") exactly: free-text
        # fields may carry the marker earlier, only the trailing one counts.
        def dedup_keys(body)
          marker = "(event="
          body.lines.each_with_object(Set.new) do |line, keys|
            stripped = line.rstrip
            next unless stripped.end_with?(")")

            start = stripped.rindex(marker)
            keys << stripped[(start + marker.length)...-1] if start
          end
        end

        # Keep the LAST lines under MAX_BODY_LINES; the marker heads the note.
        # Redelivered events whose dedup lines were trimmed may re-append —
        # the cap then rolls the oldest out again, so growth stays bounded.
        def capped_body(merged)
          lines = merged.lines.map(&:rstrip)
          return merged if lines.size <= MAX_BODY_LINES

          ([TRIM_MARKER] + lines.last(MAX_BODY_LINES - 1)).join("\n")
        end

        # Çok satırlı/borulu metni tek satıra indirger (annal satırları
        # asla satır kırmasın — dedup anahtarı satır sonunda taşınır).
        def one_line(text, limit)
          clean = text.to_s.tr("\r\n", " ").tr("|", "/").strip
          return "(none)" if clean.empty?

          clean.size <= limit ? clean : "#{clean[0, limit]}…"
        end
      end
    end
  end
end
