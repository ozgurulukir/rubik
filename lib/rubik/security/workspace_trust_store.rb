# frozen_string_literal: true

require "yaml"
require "yaml/store"
require_relative "../platform"

module Rubik
  module Security
    # Read side of the workspace trust store (issue #772). One home for
    # "is this workspace trusted?" that core code (Config's untrusted-project
    # config filter) can consult without loading the interactive CLI module —
    # previously the filter was gated on `defined?(Rubik::CLI::WorkspaceTrust)`,
    # so a plain `require "rubik"` booted unfiltered and a repo-declared MCP
    # server could auto-start in an untrusted workspace. Rubik::CLI::WorkspaceTrust
    # owns the prompt and the write side and delegates its read here, so the
    # two cannot drift.
    module WorkspaceTrustStore
      TRUSTED_WORKSPACES_KEY = "trusted_workspaces"

      module_function

      def default_store_path
        File.join(Rubik::Platform.home_dir, ".rubik", "trusted_workspaces.yml")
      end

      def trusted?(workspace, store_path: default_store_path)
        return true if ENV["RUBIK_TRUST_WORKSPACE"] == "1" && store_path == default_store_path
        return false unless File.file?(store_path)

        store = YAML::Store.new(store_path, true)
        store.transaction(true) do
          Array(store[TRUSTED_WORKSPACES_KEY]).include?(File.realpath(workspace))
        end
      rescue Psych::Exception, SystemCallError
        false
      end
    end
  end
end
