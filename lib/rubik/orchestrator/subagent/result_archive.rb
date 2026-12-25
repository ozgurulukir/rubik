# frozen_string_literal: true

require_relative "../../transcript/result_archive"

module Rubik
  module Orchestrator
    module Subagent
      ResultArchive = Rubik::Transcript::ResultArchive unless const_defined?(:ResultArchive, false)
    end
  end
end
