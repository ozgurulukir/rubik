# frozen_string_literal: true

require_relative "../config/provider_key"

module Rubik
  module LLM
    # Compatibility alias: implementation lives in Rubik::Config::ProviderKey (issue #1187).
    ProviderKey = Rubik::Config::ProviderKey
  end
end
