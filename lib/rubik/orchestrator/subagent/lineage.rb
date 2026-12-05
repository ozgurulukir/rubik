# frozen_string_literal: true

require_relative "conversation_id"

module Rubik
  module Orchestrator
    module Subagent
      # Lineage + depth-admission plane (issue #751): ONE home for the bounded
      # id => parent_id memory and the recursion-depth walk. The lineage map
      # is recorded at tombstone eviction (ReaperSupervisor) so depth, cascade
      # and orphan logic consult a lineage that outlives tombstone retention;
      # a forgotten ancestor fails depth CLOSED, so forgetting only ever
      # tightens admission.
      module LineageSupervisor
        # Bounded lineage memory (issue #751): id => parent_id recorded when
        # tombstone retention evicts a finished run, so depth and orphan logic
        # keep the lineage independently of tombstone retention. A disposed
        # parent stays dead for reparenting (#729) — only retention is allowed
        # to forget without severing lineage. Oldest entries drop first
        # (insertion order).
        LINEAGE_MAP_LIMIT = 512

        def record_lineage!(id, parent_id)
          @lineage[id.to_s] = parent_id.to_s
          @lineage.shift while @lineage.size > LINEAGE_MAP_LIMIT
        end

        private

        def validate_depth!(parent_id)
          depth = calculate_depth(parent_id)
          return unless depth >= @max_depth

          raise DepthExceededError,
                "Subagent recursion depth limit exceeded (current depth: #{depth}, max: #{@max_depth}). Nested subagent creation is restricted."
        end

        def calculate_depth(parent_id)
          depth = 0
          curr = parent_id.to_s
          while curr != ConversationId::ROOT_ID && !curr.empty?
            # Finished instances live in the tombstone map; an evicted
            # tombstone still carries its lineage (#751). A parent in NEITHER
            # map has no provable lineage — fail closed instead of treating it
            # as root, which would let a stale parent id bypass the recursion
            # limit after the parent was reaped.
            parent_inst = @instances[curr] || @finished[curr]
            if parent_inst
              depth += 1
              curr = parent_inst.parent_id
            elsif (lineage_parent = @lineage[curr])
              depth += 1
              curr = lineage_parent
            else
              return @max_depth
            end
          end
          depth
        end
      end
    end
  end
end
