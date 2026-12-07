# frozen_string_literal: true

require "digest"

require_relative "../../log"

module Rubik
  module Orchestrator
    module Subagent
      # Issue #821: conflict-aware branch merge. The old merge was blind
      # last-writer-wins — it wrote every branch-dirty file into the manager
      # with no conflict check, so two subagents touching one path silently
      # lost one side's work. This compares each dirty file against the common
      # ancestor (the branch's original hash) and the manager's current disk
      # content, and REFUSES the overwrite when both sides moved:
      #
      #   branch-only moved            -> write (today's happy path)
      #   manager-only moved           -> keep manager content (branch superseded)
      #   both moved, same content     -> write (converged)
      #   both moved, different        -> conflict (no write, reported)
      #   neither moved                -> skip
      #
      # The merge stays non-transactional (the #146 partial-progress contract):
      # conflicts are reported per-file and the rest of the branch still merges.
      #
      # Issue #826: a conflict must not discard the losing branch content. The
      # completion choreography (CompletionSupervisor#merge_branch_buffer)
      # retains BOTH sides of each conflict as crash-durable sidecar files
      # under ~/.rubik/conflicts/<project-slug>/<instance-id>/ (written via
      # Rubik::Platform.atomic_write) and the completion notice carries the
      # absolute sidecar ref per conflict, so the model can read the losing
      # branch content back and re-apply the intended edit manually.
      module BranchMerge
        Conflict = Struct.new(:path, :branch_digest, :manager_digest, keyword_init: true)
        Result = Struct.new(:written, :conflicts, :superseded, keyword_init: true)

        module_function

        # `scope:` (incident 2026-12-06) is the owner the merged paths are
        # attributed to in the DESTINATION manager. Without it the write would
        # inherit the manager's incidental `staging_scope` (nil on the root
        # manager) and a scoped completion flush would classify its own merged
        # work as foreign and never commit it.
        def merge(branch_buffer, manager_buffer, scope: nil)
          result = Result.new(written: [], conflicts: [], superseded: [])
          return result unless branch_buffer && manager_buffer && branch_buffer != manager_buffer

          branch_buffer.dirty_files.each_key do |path|
            branch_base = base_hash(branch_buffer, path)
            branch_new = Digest::SHA256.hexdigest(branch_buffer.read(path).to_s)
            manager_current = current_hash(manager_buffer, path)

            if branch_new == branch_base
              # The branch did not change this file; if the manager moved it,
              # the branch's (empty) edit is superseded by the manager's content.
              result.superseded << path if manager_current != branch_base
              next
            end

            if manager_current == branch_base || manager_current == branch_new
              # Only the branch moved, or both sides converged on the same bytes.
              write_merged(manager_buffer, path, branch_buffer.read(path), scope)
              result.written << path
            else
              # Both moved differently — refuse the silent overwrite.
              result.conflicts << Conflict.new(path: path, branch_digest: branch_new,
                                               manager_digest: manager_current)
            end
          end
          result
        end

        # Attribution seam: managers expose write_for_scope; anything else
        # (older embedder, test double) keeps the historical plain write.
        def write_merged(manager_buffer, path, content, scope)
          return manager_buffer.write(path, content) unless scope && manager_buffer.respond_to?(:write_for_scope)

          manager_buffer.write_for_scope(path, content, scope)
        end

        def base_hash(buffer, path)
          buffer.respond_to?(:original_hash) ? buffer.original_hash(path) : nil
        end

        def current_hash(buffer, path)
          buffer.respond_to?(:current_hash) ? buffer.current_hash(path) : buffer.disk_hash(path)
        end

        # Merge and surface each conflict on the event bus (structured, per
        # file) so the maestro never sees a silent last-writer-wins overwrite.
        def merge_and_report(branch_buffer, manager_buffer, event_bus:, id:, scope: nil)
          result = merge(branch_buffer, manager_buffer, scope: scope)
          result.conflicts.each do |conflict|
            Rubik::Log.warn(:orchestrator,
                            "branch merge conflict for #{id}: #{conflict.path} " \
                            "(branch=#{conflict.branch_digest[0, 12]} manager=#{conflict.manager_digest.to_s[0, 12]}); " \
                            "the branch edit was NOT applied")
            event_bus&.emit(:branch_merge_conflict, id: id, path: conflict.path,
                                                    branch_digest: conflict.branch_digest, manager_digest: conflict.manager_digest)
          end
          result
        end
      end
    end
  end
end
