# frozen_string_literal: true

require_relative "../provider_key"

module Rubik
  module LLM
    # Compatibility alias: implementation lives in Rubik::ProviderKey (issue #1202).
    ProviderKey = Rubik::ProviderKey
  end
end
