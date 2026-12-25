# frozen_string_literal: true

require_relative "../../transcript/transcript_reader"

module Rubik
  module Orchestrator
    module Subagent
      TranscriptReader = Rubik::Transcript::TranscriptReader unless const_defined?(:TranscriptReader, false)
    end
  end
end
