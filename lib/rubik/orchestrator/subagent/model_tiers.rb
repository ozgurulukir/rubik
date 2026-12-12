# frozen_string_literal: true

module Rubik
  module Orchestrator
    module Subagent
      # Tier-alias vocabulary for router role selection — the single source
      # for the supervisor role mapping, custom-model detection (anything
      # not listed here, and not "inherit"/empty, is a custom model), and
      # the invoke_subagent schema enum (issue #869). Deliberately a leaf:
      # the tools plane (catalog → builtins → subagent.rb) loads BEFORE the
      # supervisor in lib/rubik.rb, so referencing Supervisor:: from the
      # schema would either close the catalog load cycle or lag the
      # vocabulary behind hand-written enum literals.
      module ModelTiers
        ROLE_ALIASES = {
          "flash" => :fast,
          "flash_lite" => :fast,
          "fast" => :fast,
          "pro" => :advanced,
          "advanced" => :advanced
        }.freeze
      end
    end
  end
end
