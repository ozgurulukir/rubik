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

          branch_manager = Rubik::Buffer::Manager.new(
            root_dir: @buffer_manager.root_dir,
            additional_roots: @buffer_manager.additional_roots,
            allowed_external_dirs: @buffer_manager.allowed_external_dirs,
            allow_external_writes: @buffer_manager.allow_external_writes,
            guard: @buffer_manager.guard,
            config: @buffer_manager.config
          )
          # A branch manager is built fresh per spawn, so its crash-durability
          # artifacts are scoped per instance id.
          branch_manager.snapshot_store = scoped_branch_snapshot_store(instance_id)
          branch_manager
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
