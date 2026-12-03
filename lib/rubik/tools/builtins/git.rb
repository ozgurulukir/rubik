# frozen_string_literal: true

require "json"
require_relative "../base"
require_relative "../output"
require_relative "../../context/git_info"

module Rubik
  module Tools
    # First-class merge-readiness surface (issue #724): branch/dirty state,
    # ahead/behind counts, a local merge-tree conflict probe, and remote PR
    # mergeability in one call. The UNKNOWN mergeability retry lives in
    # Context::GitInfo, not in prompt guidance.
    class GitStatusTool < BaseTool
      DECLARATION = Declaration.new(
        name: "git_status", aliases: ["git_info", "merge_readiness"],
        description: "Report git merge readiness in ONE call: branch, dirty state, ahead/behind vs upstream, " \
                     "a local `git merge-tree` conflict probe against a base, and the remote PR's mergeability " \
                     "(bounded retry while GitHub reports UNKNOWN). Degrades honestly when gh or a base ref is " \
                     "unavailable.",
        risk: :read, archetypes: [:research, :coder],
        params_schema: {
          type: "object",
          properties: {
            base: { type: "string",
                    description: "Base ref for the local merge-tree probe (default: origin/HEAD, origin/main, main, master)" },
            remote: { type: "boolean", description: "Include remote PR mergeability via gh (default: true)" },
            retries: { type: "integer", maximum: 8,
                       description: "Re-check count while mergeable is UNKNOWN (default: 4, max: 8)" }
          }
        }
      )

      def initialize(root_dir: Dir.pwd, git_info: nil)
        super(DECLARATION)
        @root_dir = File.expand_path(root_dir)
        @git_info = git_info
      end

      def execute(args = {})
        info = @git_info || Rubik::Context::GitInfo.new(root_dir: @root_dir)
        raw_remote = args.key?("remote") ? args["remote"] : args[:remote]
        include_remote = raw_remote.nil? || ![false, "false", "0"].include?(raw_remote)
        retries = (args["retries"] || args[:retries] || 4).to_i

        data = info.merge_readiness(
          base_ref: args["base"] || args[:base],
          include_remote: include_remote,
          remote_retries: [retries, 0].max
        )
        JSON.pretty_generate(data)
      rescue StandardError => e
        ToolOutput.error("git_status failed: #{e.class}: #{e.message}")
      end
    end
  end
end
