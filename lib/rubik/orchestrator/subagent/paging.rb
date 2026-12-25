# frozen_string_literal: true

require_relative "../../transcript/paging"

module Rubik
  module Orchestrator
    module Subagent
      Paging = Rubik::Transcript::Paging unless const_defined?(:Paging, false)
    end
  end
end
