# frozen_string_literal: true

require "digest"

require_relative "branch_merge"

module Rubik
  module Orchestrator
    module Subagent
      # Issue #826: a refused branch-merge overwrite must not silently drop
      # the losing branch content (merge_and_report reported digests only).
      # The one merge door for completion: run the conflict-aware merge and
      # retain BOTH sides of each conflict as crash-durable sidecar files
      # (Rubik::Platform.atomic_write) under
      # ~/.rubik/conflicts/<project-slug>/<instance-id>/<rel-path>.branch|.manager,
      # returning the serializable notice entries with the absolute sidecar
      # ref per conflict. Retention runs BEFORE emit_completion_notice (the
      # ensure), so refs ride the completion notice. A failure degrades to a
      # warning + nil ref per conflict — the digests still ride the notice
      # and the completion choreography never stalls (guard_completion_step
      # spirit).
      class ConflictSidecars
        def self.merge_and_retain(branch_buffer, manager_buffer, config, instance_id, event_bus:, scope: nil)
          result = BranchMerge.merge_and_report(branch_buffer, manager_buffer, event_bus: event_bus, id: instance_id, scope: scope)
          return [] if result.conflicts.empty?

          new(branch_buffer, manager_buffer, config, instance_id).entries_for(result.conflicts)
        end

        def initialize(branch_buffer, manager_buffer, config, instance_id)
          @branch_buffer = branch_buffer
          @manager_buffer = manager_buffer
          @config = config
          @instance_id = instance_id
        end

        def entries_for(conflicts)
          conflicts.map { |conflict| entry_for(conflict) }
        end

        private

        # One conflict → its serializable notice entry, writing both sides as
        # sidecar files (`.branch` = losing branch content, `.manager` = the
        # current manager/disk content, useful when the disk file moves before
        # reconciliation).
        def entry_for(conflict)
          base_dir = dir
          branch_ref = write(base_dir, conflict.path, "branch", @branch_buffer.read(conflict.path))
          write(base_dir, conflict.path, "manager", @manager_buffer.read(conflict.path))
          { "path" => conflict.path, "branch_digest" => conflict.branch_digest,
            "manager_digest" => conflict.manager_digest, "ref" => branch_ref }
        rescue StandardError => e
          Rubik::Log.warn(:orchestrator,
                          "conflict sidecar retention failed for #{@instance_id}: #{conflict.path}: #{e.class}: #{e.message}")
          { "path" => conflict.path, "branch_digest" => conflict.branch_digest,
            "manager_digest" => conflict.manager_digest, "ref" => nil }
        end

        def dir
          slug = Rubik::Storage::Layout.project_slug(@manager_buffer.root_dir, @config)
          File.join(Rubik::Platform.home_dir, ".rubik", "conflicts", slug, @instance_id)
        end

        def write(base_dir, path, side, content)
          target = File.join(base_dir, "#{rel(path)}.#{side}")
          Rubik::Platform.atomic_write(target, content.to_s)
          target
        end

        # Sidecar names stay inside the conflicts dir even for paths anchored
        # to an external root: under-root keys keep their relative shape,
        # anything else flattens to a digest name so no traversal-shaped
        # conflict path can ever escape the sidecar dir.
        def rel(path)
          root = File.expand_path(@manager_buffer.root_dir)
          expanded = File.expand_path(path.to_s, root)
          prefix = "#{root}#{File::SEPARATOR}"
          return expanded.delete_prefix(prefix) if expanded.start_with?(prefix)

          "#{Digest::SHA256.hexdigest(path.to_s)[0, 16]}_#{File.basename(path.to_s)}"
        end
      end
    end
  end
end
