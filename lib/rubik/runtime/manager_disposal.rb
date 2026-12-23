# frozen_string_literal: true

module Rubik
  module Runtime
    # Complete-drain disposal policy for Runtime::Manager (G4 extraction,
    # issue #756). Mixed into Manager; the mixin reads the manager's own
    # @monitor / @fibers / @retry_gate / @context / @disposed state.
    #
    #   owns   : the teardown sequence — fiber drain in reverse registration
    #            order, per-fiber detachment as each is disposed, deferred
    #            Interrupt/SystemExit handling, root-context disposal, and
    #            the @disposed seal that only lands AFTER the drain completed
    #   leaves : registry/reconcile/retry state owned by Manager, and the
    #            pinned per-signal semantics owned by Context#drain_inverses
    module ManagerDisposal
      # Complete-drain policy (issue #756, mirrors Context#drain_inverses):
      # an Interrupt/SystemExit raised by a fiber's teardown is deferred, the
      # remaining fibers and the root context STILL drain, and the FIRST
      # signal re-raises after @disposed seals. @disposed therefore stays
      # false until the drain completes — a manager is never left sealed
      # with half its registry (or an undisposed root context) behind it.
      def dispose!
        @monitor.synchronize do
          # A concurrent or re-entrant dispose returns at once; the first
          # caller owns the drain (@disposing gate).
          return if @disposed || @disposing

          @disposing = true
          @retry_gate.clear_all # fresh-eye R2: no bookkeeping outlives the manager
        end

        deferred_signal = nil
        begin
          # Execute fiber teardown and context disposal OUTSIDE the monitor lock
          # so arbitrary user teardown inverses never serialize manager operations (Finding F4).
          fibers_to_dispose = @monitor.synchronize { @fibers.values.reverse }
          deferred_signal = dispose_fibers(fibers_to_dispose)

          begin
            @context.dispose
          rescue Interrupt, SystemExit => e
            deferred_signal ||= e
          end
        ensure
          # Seal even when a non-signal error escapes the drain: the root
          # context has already been disposed, so the manager must not
          # accept new registration afterwards.
          @monitor.synchronize do
            @disposed = true
            @disposing = false
          end
        end
        raise deferred_signal if deferred_signal
      end

      private

      # Tear down each fiber and detach it as it is disposed (issue #756): a
      # deferred signal mid-drain still leaves the remaining fibers in the
      # registry, and each disposed fiber is removed under the monitor (never
      # a wholesale clear before teardown). StandardError failures are logged;
      # Interrupt/SystemExit are deferred to the caller, which finishes the
      # drain and re-raises the first one.
      def dispose_fibers(fibers_to_dispose)
        deferred = nil
        fibers_to_dispose.each do |fiber|
          fiber.dispose!
        rescue StandardError => e
          Rubik::Log.warn(:runtime, "fiber '#{fiber.name}' dispose failed: #{e.class}: #{e.message}")
        rescue Interrupt, SystemExit => e
          deferred ||= e
          Rubik::Log.warn(:runtime, "fiber '#{fiber.name}' dispose raised #{e.class} (deferred until drain completes): #{e.message}")
        ensure
          @monitor.synchronize { @fibers.delete(fiber.name) if @fibers[fiber.name].equal?(fiber) }
        end
        deferred
      end

      # Dispose a replaced fiber outside the monitor, deferring Interrupt/SystemExit
      # so the replacement still reconciles before the signal propagates.
      def dispose_replaced_fiber(previous, fiber)
        return nil unless previous && !previous.equal?(fiber)

        previous.dispose!
        nil
      rescue StandardError => e
        Rubik::Log.warn(:runtime, "replaced fiber '#{previous.name}' dispose failed: #{e.class}: #{e.message}")
        nil
      rescue Interrupt, SystemExit => e
        Rubik::Log.warn(:runtime, "replaced fiber '#{previous.name}' dispose raised #{e.class} (deferred until replacement reconciles): #{e.message}")
        e
      end

      # Mark every cycled fiber failed, deferring Interrupt/SystemExit so peer
      # fibers in the cycle are never stranded.
      def mark_cycled_fibers_failed(cycle_fibers, err)
        deferred = nil
        @monitor.synchronize do
          cycle_fibers.each do |cf|
            next unless cf.respond_to?(:mark_failed!)

            begin
              cf.mark_failed!(err)
            rescue StandardError => e
              Rubik::Log.warn(:runtime, "cycled fiber '#{cf.respond_to?(:name) ? cf.name : cf}' mark_failed! failed: #{e.class}: #{e.message}")
            rescue Interrupt, SystemExit => e
              deferred ||= e
              Rubik::Log.warn(:runtime, "cycled fiber '#{cf.respond_to?(:name) ? cf.name : cf}' mark_failed! raised #{e.class} (deferred until cycle handled): #{e.message}")
            end
          end
        end
        deferred
      end
    end
  end
end
