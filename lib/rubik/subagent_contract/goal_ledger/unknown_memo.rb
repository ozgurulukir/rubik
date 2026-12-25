# frozen_string_literal: true

module Rubik
  module SubagentContract
    module GoalLedger
      # Per-(rev, item fingerprint) dedup memory for unknown verification
      # results (issue #749): an unprovable read reports once per rev, not on
      # every step. The Ledger owns the monitor; this page is plain state.
      class UnknownMemo
        def initialize
          @rev = nil
          @keys = Set.new
        end

        def fresh(rev, unknowns)
          reset_at(rev)
          unknowns.reject { |unknown| @keys.include?(key(unknown)) }
        end

        def remember(rev, unknowns)
          reset_at(rev)
          @keys.merge(unknowns.map { |unknown| key(unknown) })
          nil
        end

        private

        def reset_at(rev)
          return if rev == @rev

          @rev = rev
          @keys = Set.new
        end

        def key(unknown)
          "#{unknown[:collection]}/#{unknown[:index]}/#{unknown[:id]}: #{unknown[:reason]}"
        end
      end
    end
  end
end
