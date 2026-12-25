# frozen_string_literal: true

require "json"
require_relative "../base"
require_relative "../output"
require_relative "../../coeffects"
require_relative "../../subagent_contract/goal_ledger"

module Rubik
  module Tools
    # Talep düzlemi (goal-ledger planı A): !goal döngüsünün yapılandırılmış
    # ΔΣ defterinin masası. Pruner/vakanüvis emsali REQUIRES-görünürlük:
    # araç HER ZAMAN kayıtlıdır, model yüzünde yalnız GOAL_LEDGER coeffect'i
    # (çalışan !goal + knob ON) tatmininde görünür; Registry#get yolu ise
    # her zaman açık olduğundan kapalıyken dürüst hata verir. Ret
    # geri bildirimi C Validator'ın message+hint çiftinin birebir
    # yankısıdır — bounded-retry protokolünün model-bakan ucu.
    class UpdateGoalLedgerTool < BaseTool
      REQUIRES = [Rubik::Coeffects::GOAL_LEDGER].freeze

      # Model-yüzü öğretim (SSOT türetme): item-grammar sözlüğü yüklenme
      # anında Ledger::PRODUCTION_SCHEMA'dan türetilir — elle yazılan
      # enum/required kopyası YOKTUR; şema değişirse description da değişir.
      # Tükenme feedback'i de aynı sabiti paylaşır (schema_vocabulary).
      GRAMMAR = Rubik::SubagentContract::GoalLedger::Ledger.schema_vocabulary

      DECLARATION = Declaration.new(
        name: "update_goal_ledger", aliases: ["ledger"],
        description: "Update the structured goal ledger of the RUNNING !goal loop with an RFC 6902 " \
                     "JSON patch ({\"rev\": N, \"ops\": [{\"op\": \"add\"|\"replace\"|\"remove\", \"path\": \"/tasks/0/status\", \"value\": ...}]}). " \
                     "Read current state via read_file(path: 'rubik://goal/ledger') (or 'rubik://goal/ledger.json') and issue " \
                     "the patch against the rev it reports. Items carry 0-based indices (/tasks/0); append via /tasks/-. " \
                     "Item grammar: #{GRAMMAR}. " \
                     "Tasks and environment notes may carry declarative verify specs: {\"type\": \"file_exists\", \"path\": ...}, " \
                     "{\"type\": \"file_contains\", \"path\": ..., \"pattern\": ...}, or {\"type\": \"marker\", \"path\": ..., \"marker\": ...}. " \
                     "Rejections carry per-op fix hints; after the retry budget the ledger stays unchanged. A task status of " \
                     "`stale` means the harness re-checked that entry's verify predicate against the filesystem and it FAILED " \
                     "(the world drifted): re-inspect reality, then update the entry with a normal patch against the bumped rev.",
        risk: :write, archetypes: [], write_grant: false, root_only: true,
        maestro_blocked: false, # vakanüvis/pruner emsali: kök düzlem aracı
        params_schema: {
          type: "object",
          properties: {
            patch: {
              type: "string",
              description: "JSON patch text ({\"rev\": N, \"ops\": [...]}) — rev must match the ledger's current rev."
            }
          },
          required: ["patch"]
        }
      )

      def initialize(runtime_context: nil)
        super(DECLARATION)
        @runtime_context = runtime_context
      end

      def execute(args = {})
        patch_text = args["patch"] || args[:patch]
        unless patch_text.is_a?(String) && !patch_text.strip.empty?
          return ToolOutput.error("update_goal_ledger: the 'patch' parameter is required — a JSON string " \
                                  "{\"rev\": N, \"ops\": [...]}.")
        end

        ledger = service(:goal_ledger)
        unless ledger
          return ToolOutput.error("Goal ledger is not available: no running !goal loop (or goal.ledger.enabled=false). " \
                                  "The ledger exists only while a goal loop runs; update it after each meaningful step.")
        end

        render_result(ledger.update(patch_text))
      rescue StandardError => e
        ToolOutput.error("update_goal_ledger failed: #{e.class}: #{e.message} — the ledger is unchanged; " \
                         "read rubik://goal/ledger and retry.")
      end

      private

      def render_result(result)
        case result.status
        when :applied
          row = %(<goal_ledger_applied rev="#{result.rev}" uri="#{result.uri}" />)
          ToolOutput.ok(result.uri ? row : %(<goal_ledger_applied rev="#{result.rev}" storage="unavailable (memory-only)" />))
        when :exhausted
          # Durum-bağımsız gramer hatırlatması (GRAMMAR): tükenme anında
          # öğretmen susmasın — ama cache'lenmiş ret reason'ları DEĞİL
          # (bayat teşhis bilgi zehridir; iyileşme yolu re-read'tir).
          ToolOutput.error("patch budget exhausted (consecutive rejections); the ledger is unchanged at rev " \
                           "#{result.rev}. #{GRAMMAR} Goal work may continue — read rubik://goal/ledger when you next " \
                           "update state, and issue a valid patch against that rev.")
        when :partial
          # Valid ops landed; the skipped ones are reported without throwing
          # the applied work away (issue #723).
          ToolOutput.ok("ledger patch partially applied (rev #{result.rev}); " \
                        "#{result.reasons.size} op(s) skipped:\n#{reason_lines(result.reasons).join("\n")}\n" \
                        "Re-read rubik://goal/ledger before re-emitting skipped ops — the valid ops already changed the document.")
        else
          lines = reason_lines(result.reasons)
          conflict = result.reasons.find { |reason| reason[:class] == :conflict && reason[:current_doc] }
          if conflict
            lines << ""
            lines << "Current ledger (rev #{result.rev}) — re-emit a valid patch against this document:"
            lines << Rubik::Platform.safe_json_generate(conflict[:current_doc])
          end
          ToolOutput.error("ledger patch rejected (rev still #{result.rev}):\n#{lines.join("\n")}")
        end
      end

      def reason_lines(reasons)
        reasons.map do |reason|
          at = reason[:op_index].nil? ? "" : " (op #{reason[:op_index]})"
          "[#{reason[:class]}]#{at} #{reason[:path]}: #{reason[:message]} — #{reason[:hint]}"
        end
      end
    end
  end
end
