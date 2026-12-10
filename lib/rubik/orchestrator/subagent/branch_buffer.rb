# frozen_string_literal: true

require_relative "../../buffer/manager"
require_relative "../../buffer/snapshot"
require_relative "../../log"
require_relative "../../platform"
require_relative "../../storage/layout"

module Rubik
  module Orchestrator
    module Subagent
      # Issue #828: branch-workspace buffer wiring for the root Supervisor.
      # A "branch" spawn gets a fresh Buffer::Manager whose crash-durable
      # apply! artifacts (forced pre-apply snapshot + ApplyIntentLog, issues
      # #811/#825) live under a per-instance directory of the project's
      # snapshot root — the same contract ServiceCatalog wires for the
      # REPL/embedded-shell root manager.
      module BranchBufferSupervisor
        private

        def branch_or_inherit_buffer(workspace, instance_id:)
          return @buffer_manager unless workspace == "branch" && @buffer_manager

          # derive carries the parent's full workspace policy — including the
          # runtime `--rw` grants, which a field-by-field constructor copy
          # silently dropped (a branch write to a granted root then failed
          # with InvalidPathError). The branch still starts clean: no dirty
          # state, no staging scope, and its own per-instance crash-durable
          # store (issue #828).
          @buffer_manager.derive(snapshot_store: scoped_branch_snapshot_store(instance_id))
        end

        # Store construction is best-effort: a failure logs and leaves the
        # store nil, so apply! degrades to plain atomic per-file writes (the
        # same tolerance apply! already has for a nil store). apply! forces
        # snapshots, so min_interval only shapes the debounced write-time
        # persist, never the pre-apply one.
        def scoped_branch_snapshot_store(instance_id)
          slug = Rubik::Storage::Layout.project_slug(@root_dir, @config)
          storage_dir = File.join(Rubik::Platform.home_dir, ".rubik", "snapshots", slug, "branches", instance_id.to_s)
          Rubik::Buffer::SnapshotStore.new(storage_dir: storage_dir,
                                           min_interval: 0, max_snapshots: 50).tap(&:load_snapshots)
        rescue StandardError => e
          Rubik::Log.warn(:buffer, "branch snapshot store unavailable (#{e.class}: #{e.message}); apply! degrades to plain atomic writes")
          nil
        end
      end
    end
  end
end
