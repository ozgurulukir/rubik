# frozen_string_literal: true

module Rubik
  module Orchestrator
    module Subagent
      module Notices
        # Issue #826 conflict vocabulary: everything a branch-merge conflict
        # adds to a notice, in one place so notices.rb keeps its line cap.
        # Conflicted edits were NOT applied (the merge refused the overwrite);
        # the losing branch content is retained as sidecars under
        # ~/.rubik/conflicts/ and the absolute sidecar ref rides the notice.
        module Conflicts
          module_function

          # Completion supplies hashes (with the sidecar ref attached); raw
          # Conflict structs (legacy bus emitters) degrade to a nil ref rather
          # than leaking object shape.
          def hash_conflicts(conflicts)
            Array(conflicts).map { |conflict| hash_for(conflict) }
          end

          def hash_for(conflict)
            return conflict if conflict.is_a?(Hash)

            {
              "path" => conflict.path.to_s,
              "branch_digest" => conflict.branch_digest.to_s,
              "manager_digest" => conflict.manager_digest.to_s,
              "ref" => nil
            }
          end

          # User-channel clause: names the conflicted files and points at the
          # retained losing-branch content — without it the conflict was only
          # visible as a dmesg line and the branch side silently discarded.
          def clause(notice)
            conflicts = Array(notice[:conflicts])
            return "" if conflicts.empty?

            paths = conflicts.map { |conflict| conflict["path"] }.join(", ")
            clause = " - #{conflicts.size} file(s) had branch-merge conflicts (not applied): #{paths}"
            refs = conflicts.map { |conflict| conflict["ref"] }.compact.uniq
            refs.any? ? "#{clause}; the losing branch content is preserved at #{refs.join(', ')}" : clause
          end

          # Deterministic compact encoding for the model channel:
          # "path:branch12:manager12(:ref)" joined by "|" — the whole value is
          # XML-escaped downstream like every other attribute.
          def attr_value(conflicts)
            Array(conflicts).map do |conflict|
              path = conflict["path"]
              branch = conflict["branch_digest"].to_s[0, 12]
              manager = conflict["manager_digest"].to_s[0, 12]
              piece = "#{path}:#{branch}:#{manager}"
              ref = conflict["ref"]
              ref ? "#{piece}:#{ref}" : piece
            end.join("|")
          end

          def guidance(notice)
            conflicts = Array(notice[:conflicts])
            refs = conflicts.map { |conflict| conflict["ref"] }.compact.uniq
            preserved = refs.any? ? " The losing branch content is preserved at #{refs.join(', ')}." : ""
            "Branch-merge conflicts: #{conflicts.size} file(s) were NOT applied during the merge.#{preserved} " \
              "Read the preserved content and re-apply the intended edit manually if still needed."
          end

          # Completed-state guidance composition: conflicted runs prepend the
          # NOT-applied verdict (and where the losing side is preserved) to
          # the standard result-retrieval hint.
          def completed_guidance(notice)
            result_hint = "Retrieve the full result with " \
                          "#{notice[:result_ref].to_s.empty? ? Notices.wait_hint(notice[:id]) : "read_file(path: '#{notice[:result_ref]}')"}."
            Array(notice[:conflicts]).any? ? "#{guidance(notice)} #{result_hint}" : result_hint
          end
        end
      end
    end
  end
end
