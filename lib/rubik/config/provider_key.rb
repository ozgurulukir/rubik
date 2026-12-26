# frozen_string_literal: true

require_relative "../provider_key"

module Rubik
  class Config
    # Compatibility alias: implementation lives in Rubik::ProviderKey (issue #1202).
    ProviderKey = Rubik::ProviderKey
  end
end
