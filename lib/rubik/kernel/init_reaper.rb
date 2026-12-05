# frozen_string_literal: true

module Rubik
  module Kernel
    # Zombie-reaping policy for Kernel::Init (issue #763 extraction). Mixed
    # into Init; the mixin reads the init's own @monitor / @units / @dmesg
    # state.
    #
    #   owns   : the reaping sequence — dead-unit sync under the monitor,
    #            per-unit scope disposal and the :reaped transition outside
    #            it, eviction of the reaped units from @units/@order, and the
    #            dmesg telemetry
    #   leaves : registration/kill/resume bookkeeping owned by Init
    module InitReaper
      def reap_dead_units!
        units_to_reap = @monitor.synchronize do
          reaped = []
          @units.each_value do |unit|
            unit.sync_state! if unit.respond_to?(:sync_state!)
            next unless unit.dead? && unit.state != :reaped

            reaped << unit
          end
          reaped
        end

        units_to_reap.each do |unit|
          safely_dispose_context(unit)
          unit.transition_to!(:reaped, reason: "reaped")
        end
        evict_reaped_units(units_to_reap)

        @dmesg&.log(:kernel, :info, "reaped #{units_to_reap.size} dead units", facility_id: "init") unless units_to_reap.empty?
        units_to_reap
      end

      private

      def safely_dispose_context(unit)
        unit.context&.dispose if unit.context.respond_to?(:dispose)
      rescue StandardError => e
        @dmesg&.log(:kernel, :warn, "error disposing context for unit:#{unit.id}: #{e.message}", facility_id: "init")
      end

      # Issue #763: a reaped unit must not linger in @units/@order — the
      # registry would grow without bound (one dead unit, context and task
      # handle per background unit) and defeat TaskRetention's cap on the
      # TaskManager path. Identity-checked like unregister, so a newer
      # same-id registration is never erased by an older reap.
      def evict_reaped_units(units)
        return if units.empty?

        @monitor.synchronize do
          # Issue #785: compute the still-registered id set once, then
          # evict from @order with a single reject! instead of an O(n)
          # delete per reaped unit (O(k·n) on a large reap).
          reaped_ids = units.each_with_object(Set.new) do |unit, ids|
            ids << unit.id.to_s if @units[unit.id.to_s].equal?(unit)
          end
          reaped_ids.each { |id| @units.delete(id) }
          @order.reject! { |id| reaped_ids.include?(id) }
        end
      end
    end
  end
end
