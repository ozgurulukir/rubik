# frozen_string_literal: true

require "json"
require_relative "verify_spec"

module Rubik
  module SubagentContract
    module GoalLedger
      # Tri-state FS doğrulaması (goal-ledger planı B). SAF değerlendirme:
      # ledger'ın Monitor'lu SNAPSHOT'ı üzerinde çalışır, tüm FS IO kilit
      # DIŞINDADır; flip kararı Drift/apply_internal_drift!'e aittir.
      #
      # Tri-state sözleşmesi (exhaustive honesty): ok = containment kanıtlı
      # + predicate doğru; failed = containment kanıtlı + predicate yanlış
      # (task → stale, env note → annotate); unknown = KANITLANAMAZ
      # (workspace dışı, EACCES/EPERM, kesilmiş okumada needle yokluğu,
      # malformed spec) — status flip YAPMAZ, yalnızca raporlanır.
      module Verifier
        module_function

        # -> nil (knob off / boş) | {rev:, flipped:, unknowns:, note:}
        # Giriş çözümü çağıranındır (loop.rb verify_goal_ledger!): Verifier
        # yalnız değerlerle konuşur (ledger, root_dir, config) — Loop'un iç
        # yüzünü tanımaz. goal_mode? guard'ı da çağıran taraftadır.
        def verify!(ledger, trigger:, root_dir:, config: nil)
          return nil unless Ledger.verify_enabled?(config)

          snap = ledger.snapshot_doc
          flips, unknowns = evaluate(snap, root_dir)
          # Unknown reporting dedupes per (rev, item fingerprint) (issue
          # #749): an unprovable read must not warn on every step.
          unknowns = ledger.filter_fresh_unknowns(snap["rev"], unknowns)
          return nil if flips.empty? && unknowns.empty?

          outcome = flips.empty? ? nil : ledger.apply_internal_drift!(flips)
          ledger.remember_unknowns(snap["rev"], unknowns)
          Drift.emit(trigger: trigger, ledger: ledger, flips: flips, unknowns: unknowns, rev: outcome&.dig(:rev))
          { rev: outcome&.dig(:rev), flipped: flips.size, unknowns: unknowns,
            note: flips.empty? ? nil : DriftNote.render(snap: ledger.snapshot_doc) }
        end

        # Kilit dışı: snapshot frozen Hash'lerdir; yalnız disk okunur. The
        # read cache memoises per step (one evaluation pass): several items
        # pinned to the same file read it once (issue #749).
        def evaluate(snap, root_dir, read_cache = {})
          flips = []
          unknowns = []
          collect(snap, "tasks", root_dir, flips, unknowns, read_cache)
          collect(snap, "environment_notes", root_dir, flips, unknowns, read_cache)
          [flips, unknowns]
        end

        def collect(snap, collection, root_dir, flips, unknowns, read_cache)
          items = snap[collection]
          return unless items.is_a?(Array)

          if items.size > VerifySpec::MAX_SPECS_PER_COLLECTION * 4
            # Flood guardı artık sessiz değil (review 2026-10-10): atlanan
            # inceleme toplu unknown olarak görünür — asla sessiz spec düşme.
            unknowns << { collection: collection, index: nil, id: "",
                          reason: "collection exceeds #{VerifySpec::MAX_SPECS_PER_COLLECTION * 4} items — re-verification skipped" }
            return
          end

          items.each_with_index do |item, idx|
            spec = item.is_a?(Hash) ? item["verify"] : nil
            next if spec.nil?

            verdict, detail = run_spec(spec, root_dir, read_cache)
            if verdict == :ok
              # ok hiçbir şey yapmaz (sessiz) — stale temizliği yalnızca
              # modelin normal ΔΣ patch'idir; harness asla iyileştirmez.
            elsif verdict == :failed
              # A failed check is sticky until the spec itself changes:
              # re-emitting it every step churns rev, events and store rows
              # without reporting a real transition (issue #679).
              next if already_failed?(item, spec)

              flips << entry(collection, idx, item, "failed", detail, spec_fingerprint(spec))
            else
              unknowns << { collection: collection, index: idx, id: item_id(item), reason: detail }
            end
          end
        end

        # -> [:ok|:failed|:unknown, reason]
        def run_spec(raw, root_dir, read_cache = {})
          verdict, spec_or_reason = VerifySpec.normalize(raw)
          return [:unknown, spec_or_reason] unless verdict == :ok

          expanded = File.expand_path(spec_or_reason[:path], root_dir)
          return [:unknown, "path escapes the workspace (containment failed closed)"] unless Rubik::Platform.resolved_path_under?(expanded, root_dir)

          if spec_or_reason[:type] == "file_exists"
            File.exist?(expanded) ? [:ok, "file_exists"] : [:failed, "file_exists #{spec_or_reason[:path]}: missing"]
          else
            needle_read(spec_or_reason, expanded, read_cache)
          end
        rescue Errno::EACCES, Errno::EPERM => e
          [:unknown, "#{e.class.name.delete_prefix('Errno::')}: not readable"]
        rescue StandardError => e
          [:unknown, "#{e.class}: #{e.message}"]
        end

        # Kesilmiş okumada needle yokluğu KANITLANAMAZ → unknown (tri-state
        # dürüstlüğünün kalbi); tam okumada yokluk gerçek yokluktur → failed.
        def needle_read(spec, expanded, read_cache)
          # Missing path is a proven false (same contract as file_exists) — never
          # let Errno::ENOENT fall through to the generic :unknown rescue.
          return [:failed, "file_contains #{spec[:path]}: missing"] unless File.exist?(expanded)
          return [:failed, "file_contains #{spec[:path]}: path is a directory"] if File.directory?(expanded)
          # A FIFO/socket/device reports File.size == 0 and File.open would block
          # forever waiting for a writer (the verify path is model-authored).
          # Reject non-regular files up front so they report :unknown, never hang.
          return [:unknown, "file_contains #{spec[:path]}: not a regular file"] unless File.file?(expanded)

          size, body = read_cache[expanded] ||= begin
            byte_size = File.size(expanded)
            content = File.open(expanded, "rb") { |f| f.read(VerifySpec::READ_CAP_BYTES) }.to_s
            [byte_size, Rubik::Platform.safe_utf8(content)]
          end
          return [:ok, "file_contains"] if body.include?(spec[:needle])
          return [:unknown, "read truncated at #{VerifySpec::READ_CAP_BYTES} bytes — absence unprovable"] if size > body.bytesize

          [:failed, "file_contains #{spec[:path]}: needle absent"]
        end

        def already_failed?(item, spec)
          verify = item.is_a?(Hash) ? item["verify"] : nil
          last = verify.is_a?(Hash) ? verify["last_check"] : nil
          # Suppress only while the status the flip installed is still the
          # current one. A model patch that resets a stale task to done must
          # be re-checked; otherwise the same broken spec stays silently
          # "done" for the rest of the run.
          last.is_a?(Hash) && last["state"] == "failed" && last["spec"] == spec_fingerprint(spec) &&
            last["to"].to_s == item["status"].to_s
        end

        # Canonical identity of the predicate being checked. A model patch
        # that changes type/path/needle starts a fresh check; an unchanged
        # spec that stays broken does not re-flip on every step.
        def spec_fingerprint(raw)
          verdict, spec = VerifySpec.normalize(raw)
          return raw.to_s unless verdict == :ok

          JSON.generate([spec[:type], spec[:path], spec[:needle]])
        end

        def entry(collection, idx, item, state, reason, spec = nil)
          row = { collection: collection, index: idx, id: item_id(item), state: state, reason: reason,
                  from: item["status"], at: Time.now.utc.iso8601 }
          row[:spec] = spec if spec
          row
        end

        def item_id(item)
          item.is_a?(Hash) ? item["id"].to_s : ""
        end
      end
    end
  end
end
