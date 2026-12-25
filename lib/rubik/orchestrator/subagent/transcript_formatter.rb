# frozen_string_literal: true

require "fileutils"
require "json"
require "digest"
require_relative "../../log"
require_relative "../../security/redactor"
require_relative "../../storage/layout"
require_relative "../../text/truncator"
require_relative "../../llm/message_shapes"
require_relative "../../text/content_blocks"

module Rubik
  module Orchestrator
    module Subagent
      # Formats and persists human-readable and JSONL subagent transcripts (Plan 94).
      module TranscriptFormatter
        # Yazma tarafı kararı: storage (absorb) verilmişse transcript proje
        # storage köküne mint edilir — worktree .rubik/'sü temiz kalır.
        # storage nil ise klasik konum (transcript_path_for) korunur.
        def self.mint_path(root_dir, id, storage: nil)
          return transcript_path_for(root_dir, id) unless storage

          Rubik::Storage::Layout.absorbed_transcript_path(storage.root, storage.project, id)
        end

        # Okuma tarafı kararı: absorbe yolu varsa o, yoksa klasik konum —
        # eski transcriptlar okunmaya devam eder. Storage yoksa klasik.
        def self.resolve(root_dir, id, storage: nil)
          return transcript_path_for(root_dir, id) unless storage

          absorbed = Rubik::Storage::Layout.absorbed_transcript_path(storage.root, storage.project, id)
          return absorbed if File.exist?(absorbed)

          # Pre-digest (issue #715) absorbed transcripts stay readable.
          legacy = storage.respond_to?(:legacy_project) ? storage.legacy_project : nil
          if legacy
            legacy_absorbed = Rubik::Storage::Layout.absorbed_transcript_path(storage.root, legacy, id)
            if File.exist?(legacy_absorbed)
              Rubik::Log.warn_once([:transcript_legacy, legacy_absorbed], :subagent,
                                   "reading legacy subagent transcript #{legacy_absorbed} (canonical #{absorbed} missing)")
              return legacy_absorbed
            end
          end

          transcript_path_for(root_dir, id)
        end

        # Kalıcı serileştirme sözleşmesi (2026-10-10 transcript sağlığı
        # paketi): history'nin 1. satırı runtime'da kurulmuş (assembled)
        # system prompt'tur. KURULABİLİR prompt (builtin archetype'tan
        # türeyen) defaults'tan yeniden kurulabildiği için dosyaya meta
        # stub yazar: "[assembled system prompt omitted]
        # prompt_sha256=<16 hex>" (hash orijinal tam metinden). Custom tip
        # (define_custom) veya çağıranın verdiği system_prompt başka hiçbir
        # yerde kayıtlı olmadığından bire bir kopyalanır. Karar daima
        # çağıranındır (Instance#save_transcript!); save! jenerik kalır,
        # kwarg yoksa korumacı davranıp ham kopya yazar. Tüm satırlar ayrıca
        # dosyaya yazarken Redactor maskesinden geçer (root Session::Recorder
        # paritesi — hafızada ham kalır, wire sadakati korunur). In-memory
        # @history ASLA değişmez — yalnız dosyaya giden kopya dönüşür
        # (compaction ve canlı format görünümü dokunulmaz).
        def self.save!(file_path, history, monitor, prompt_reconstructible: false)
          dir = File.dirname(file_path)
          FileUtils.mkdir_p(dir)
          entries = monitor.synchronize { history.dup }
          # Dönüşüm truncate penceresinin DIŞINDA: metin File.open'dan önce
          # kurulur — dönüşüm raise ederse önceki iyi transcript boş dosyaya
          # inmez (review bulgusu). serialize aynı zamanda canlı okumanın
          # (TranscriptReader) kaynağıdır: hafıza ve disk baytları tek yerde.
          text = serialize(entries, prompt_reconstructible: prompt_reconstructible)
          # Temp + atomic rename (fsync included in Platform.atomic_write): a
          # crash or a failed write can never leave a truncated transcript
          # where the previous good history used to be (#680).
          Rubik::Platform.atomic_write(file_path, text)
          file_path
        rescue StandardError => e
          Rubik::Log.warn(:orchestrator, "[Subagent transcript] Failed to save #{file_path}: #{e.class}: #{e.message}")
          nil
        end

        # Kalıcı transcript metninin TEK serileştirmesi: save!'in dosyaya
        # yazdığı baytların aynısını üretir (durable_entries → redaksiyon +
        # prompt stub'ı, satır başına JSON). Canlı okuma da buradan geçtiği
        # için hafıza-disk maskeleme paritesi yapısaldır (issue #123).
        def self.serialize(entries, prompt_reconstructible: false)
          durable_entries(entries, prompt_reconstructible: prompt_reconstructible)
            .map { |item| "#{Rubik::Platform.safe_json_generate(item)}\n" }.join
        end

        # Satır-rolü sözleşmesi korunur: 1. satır role:"system" olarak kalır,
        # yalnız content meta stub'a iner. Diğer satırlar Redactor maskesinden
        # geçerek yeni yapı olarak akar (girdi asla mutlenmez).
        def self.durable_entries(entries, prompt_reconstructible:)
          entries.each_with_index.map do |entry, index|
            if prompt_reconstructible && index.zero? && system_row?(entry)
              { role: "system", content: system_prompt_stub(entry) }
            else
              Rubik::Security::Redactor.mask_value(entry)
            end
          end
        end

        def self.system_row?(entry)
          (entry[:role] || entry["role"]) == "system"
        end

        def self.system_prompt_stub(entry)
          content = entry[:content] || entry["content"]
          digest = Digest::SHA256.hexdigest(Rubik::Text::ContentBlocks.text_of(content))
          "[assembled system prompt omitted] prompt_sha256=#{digest[0, 16]}"
        end

        # THE single decision for where a subagent transcript lives: Instance
        # mints the path once at construction (storage id from StorageId.mint,
        # joined under its injected root_dir) and the rubik:// read handler
        # passes the URL's storage dir segment verbatim into this join. The
        # join itself cannot drift; the ROOT must simply be shared — the
        # composition root feeds the supervisor and the reader's buffer
        # manager from the same root_dir (pinned by the round-trip test's
        # root-alignment construction).
        def self.transcript_path_for(root_dir, id)
          File.join(root_dir, ".rubik", "subagents", id, "transcript.jsonl")
        end

        def self.format(instance, history, monitor)
          lines = []
          monitor.synchronize do
            lines = [
              "=== Subagent Transcript: [#{instance.id}] '#{instance.role}' (#{instance.type_name}) ===",
              "State: #{instance.state} | Steps: #{instance.current_step}/#{instance.max_steps} | Uptime: #{instance.uptime.round(2)}s",
              "Started: #{instance.started_at&.iso8601} | Ended: #{instance.ended_at&.iso8601}",
              "Model: #{instance.model || 'default'} | Workspace: #{instance.workspace}",
              "---"
            ]
            history.each { |entry| lines << format_entry(entry) }
            lines.compact!
            lines << "[No in-memory history — durable transcript: #{instance.transcript_uri}]" if history.empty?
            lines << "[LAST ERROR]\n#{instance.last_error}\n---" if instance.last_error
            lines << "[FINAL RESULT]\n#{instance.result || '(no result recorded)'}"
          end
          lines.join("\n")
        end

        def self.format_entry(entry)
          role = entry[:role] || entry["role"]
          content = Rubik::Text::ContentBlocks.text_of(entry[:content] || entry["content"])
          case role
          when "system" then "[SYSTEM PROMPT]\n#{content}\n---"
          when "user" then "[USER PROMPT]\n#{content}\n---"
          when "assistant"
            tcs = Rubik::LLM::MessageShapes.history_tool_calls(entry[:tool_calls] || entry["tool_calls"])
            # Issue #969: probe tool+name like the pruner brief (name-only
            # entries render their name instead of an empty bullet), and
            # render bullets only for named entries — id-only shells keep
            # the row tool-bearing for logic sites without printing "• ()".
            bullets = tcs.filter_map do |tc|
              name = tc["tool"] || tc[:tool] || tc["name"] || tc[:name]
              next if name.nil? || name.to_s.empty?

              "  • #{name}(#{tc['args'] || tc[:args]})"
            end
            tc_desc = bullets.join("\n") unless bullets.empty?
            out = []
            out << "[ASSISTANT]\n#{content}" unless content.empty?
            out << "[TOOL CALLS]\n#{tc_desc}" if tc_desc
            out << "---"
            out.join("\n")
          when "tool"
            t_name = entry[:tool_name] || entry["tool_name"]
            truncated = Rubik::Text::Truncator.clip(content, 2000, separator: "\n")
            "[TOOL RESULT: #{t_name}]\n#{truncated}\n---"
          end
        end
      end
    end
  end
end
