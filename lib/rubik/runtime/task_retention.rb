# frozen_string_literal: true

module Rubik
  module Runtime
    # Bounded retention for terminal TaskManager entries (issue #690). Ids are
    # monotonic and never reused, so eviction makes get/kill exact no-ops.
    module TaskRetention
      LIMIT = 100

      module_function

      def prune!(tasks)
        terminal = tasks.reject { |_id, task| task.running? }
        excess = terminal.size - LIMIT
        return if excess <= 0

        victims = terminal.sort_by { |_id, task| task.ended_at || task.started_at }.first(excess).to_h
        victims.each_key { |id| tasks.delete(id) }
      end
    end
  end
end
