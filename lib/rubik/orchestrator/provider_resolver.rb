# frozen_string_literal: true

require_relative "../llm/provider_resolver"

module Rubik
  module Orchestrator
    # Compatibility alias: implementation lives in Rubik::LLM::ProviderResolver (issue #1207).
    ProviderResolver = Rubik::LLM::ProviderResolver
  end
end
