# frozen_string_literal: true

require_relative "../config/workspace_trust_store"

module Rubik
  module Security
    # Compatibility alias: implementation lives in Rubik::Config::WorkspaceTrustStore (issue #1187).
    WorkspaceTrustStore = Rubik::Config::WorkspaceTrustStore
  end
end
