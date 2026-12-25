# frozen_string_literal: true

module Rubik
  module SubagentContract
    module GoalLedger
      # Harness-owned annotations on model-supplied verify values (issue
      # #749). verify.last_check is the verifier's sticky-failed record: a
      # model patch that copies it (status back to done + a matching
      # last_check) would suppress re-verification of a failing spec forever.
      # The validator strips it from EVERY model-supplied verify object
      # before applying the op — both the /tasks/N/verify field-write value
      # itself and a whole item's "verify" member. The verifier re-installs
      # the annotation through its own internal drift path.
      module VerifyAnnotations
        VERIFY_FIELD = "verify"
        LAST_CHECK_KEY = "last_check"

        module_function

        def strip!(op)
          value = op[:value]
          return unless value.is_a?(Hash)

          target = op[:tokens].is_a?(Array) && op[:tokens].last == VERIFY_FIELD ? value : value[VERIFY_FIELD]
          target.delete(LAST_CHECK_KEY) if target.is_a?(Hash)
        end
      end
    end
  end
end
