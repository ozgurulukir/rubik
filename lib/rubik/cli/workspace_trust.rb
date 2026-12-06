# frozen_string_literal: true

require "fileutils"
require "tty-prompt"
require_relative "../security/workspace_trust_store"

module Rubik
  module CLI
    class WorkspaceTrust
      TRUSTED_WORKSPACES_KEY = Rubik::Security::WorkspaceTrustStore::TRUSTED_WORKSPACES_KEY
      TRUST_OPTION = "Trust and continue"
      EXIT_OPTION = "Exit"

      class << self
        def authorize!(workspace:, input: $stdin, output: $stdout, store_path: default_store_path)
          return true unless UI::Capability.interactive?(input: input, output: output)

          workspace_path = File.realpath(workspace)
          return true if trusted?(workspace_path, store_path: store_path)

          output.puts <<~NOTICE
            Workspace trust is required before Rubik loads this workspace:
            #{workspace_path}

            Rubik can read and modify workspace files and run foreground and background commands.
            Some commands may run without a separate approval. OS sandboxing is disabled by default.

            MCP stdio servers spawned here inherit this environment (minus bundler/Ruby runtime
            variables), including credential-shaped variables, unless a server configures
            `inherit_env: false`. Treat each server's env block as a credential-flow decision.

            `buffer.model_can_apply: false` only restricts applying staged buffer changes; it does
            not restrict shell commands.
          NOTICE

          choice = TTY::Prompt.new(input: input, output: output).select(
            "Choose an option:",
            [TRUST_OPTION, EXIT_OPTION],
            default: EXIT_OPTION,
            filter: false,
            per_page: 2
          )
          return false unless choice == TRUST_OPTION

          trust!(workspace_path, store_path: store_path)
          true
        rescue StandardError => e
          output.puts "[Rubik] Workspace trust could not be established: #{e.message}. Exiting."
          false
        end

        # Read side lives in Rubik::Security::WorkspaceTrustStore (issue #772):
        # core code must be able to answer "is this workspace trusted?" without
        # loading this interactive CLI module, and the two must not drift.
        def trusted?(workspace, store_path: Rubik::Security::WorkspaceTrustStore.default_store_path)
          Rubik::Security::WorkspaceTrustStore.trusted?(workspace, store_path: store_path)
        end

        # Issue #807: the write itself is delegated to
        # Rubik::Security::WorkspaceTrustStore.add_trusted_workspace, which
        # merges the path and lands the document through
        # Platform.atomic_write — YAML::Store's in-place truncating save left
        # a crash window that tore the store and silently reset trust. The
        # store is pre-created at 0600 below and atomic_write preserves the
        # existing mode onto its temp file, so the trailing chmod only
        # re-asserts the discipline.
        def trust!(workspace, store_path: default_store_path)
          FileUtils.mkdir_p(File.dirname(store_path), mode: 0o700)
          workspace_path = File.realpath(workspace)
          ensure_owner_only_store!(store_path)
          Rubik::Security::WorkspaceTrustStore.add_trusted_workspace(workspace_path, store_path: store_path)
          File.chmod(0o600, store_path)
        end

        private

        # The trust store must be owner-only from the first byte on disk;
        # pre-creating at 0600 pins the mode before the atomic write captures
        # it (atomic_write copies the target's existing mode onto its temp
        # file before the rename). Failure keeps the legacy best-effort chmod
        # behavior.
        def ensure_owner_only_store!(path)
          FileUtils.touch(path) unless File.exist?(path)
          File.chmod(0o600, path)
        rescue SystemCallError
          nil
        end

        def default_store_path
          Rubik::Security::WorkspaceTrustStore.default_store_path
        end
      end
    end
  end
end
