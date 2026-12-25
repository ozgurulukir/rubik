# frozen_string_literal: true

require_relative "../../transcript/transcript_formatter"

module Rubik
  module Orchestrator
    module Subagent
      TranscriptFormatter = Rubik::Transcript::TranscriptFormatter unless const_defined?(:TranscriptFormatter, false)
    end
  end
end
