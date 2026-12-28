# frozen_string_literal: true

require_relative "platform"

module Rubik
  # UI-agnostic post-apply shell sync contract (issue #1276).
  #
  # Non-TTY embedders pass a shell facade to Orchestrator::Loop and
  # AutoApply.apply_and_sync. Only #sync_context_and_ast(files) is required;
  # a host without context/AST/LSP services may omit it entirely (the call
  # becomes a no-op) or implement it as a no-op. Hosts that do have the
  # services can delegate to .sync! without pulling in REPL::Shell.
  #
  # Contract: arity 1, `files` is an Array of staged **relative** paths
  # (relative to the buffer root_dir); nil/empty is a no-op; the return
  # value is the callback's value (nil on a no-op). An implemented callback
  # that raises still surfaces as AutoApply::SyncFailedError.
  module ShellSync
    REQUIRED_CALLBACKS = [:sync_context_and_ast].freeze
    OPTIONAL_SERVICES = [:context_index, :ast_graph, :lsp_manager, :cache_store].freeze

    module_function

    def supported?(shell)
      shell.respond_to?(:sync_context_and_ast)
    end

    # Invoke the shell's sync callback when the host provides one. A nil shell,
    # nil/empty files, or an unsupported shell is a no-op (nil).
    def call(shell, files)
      return if shell.nil? || files.nil? || files.empty? || !supported?(shell)

      shell.sync_context_and_ast(files)
    end

    # Canonical implementation shared with REPL::Shell#sync_context_and_ast
    # (one home for the effect). `context_index` is core; `ast_graph`,
    # `lsp_manager`, and `cache_store` are optional so embedders can wire
    # only the services they have.
    def sync!(files, root_dir:, context_index:, ast_graph: nil, lsp_manager: nil, cache_store: nil)
      return if files.nil? || files.empty?

      root_d = root_dir || Dir.pwd
      files.each do |rel_file|
        context_index.update_file(rel_file)
        full_path = File.join(root_d, rel_file)
        if File.exist?(full_path)
          ast_graph&.index_file(full_path)
          if lsp_manager&.enabled?
            content = Rubik::Platform.read_text(full_path)
            lsp_manager.sync_buffer_file(rel_file, content)
            lsp_manager.did_save_file(rel_file, content)
          end
        else
          ast_graph&.remove_file(full_path)
          lsp_manager&.did_close_file(rel_file) if lsp_manager&.enabled?
        end
      end
      ast_graph&.save_to_cache(cache_store) if cache_store
    end
  end
end
