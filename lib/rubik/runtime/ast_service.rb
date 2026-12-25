# frozen_string_literal: true

require_relative "../log"
require_relative "../ast"
require_relative "../coeffects"
require_relative "../service_registration"

require_relative "../platform"

module Rubik
  module Runtime
    module ASTService
      module_function

      def register(context_or_manager, ast_graph, cache_store: nil)
        Rubik::ServiceRegistration.call(context_or_manager) do |ctx|
          next ast_graph unless ctx

          ctx.provide(Rubik::Coeffects::AST_GRAPH, ast_graph)

          ctx.on_dispose do
            begin
              ast_graph.save_to_cache(cache_store) if cache_store && ast_graph.respond_to?(:save_to_cache)
            rescue StandardError => e
              # Report but keep draining: a failed cache save must not abort
              # the LIFO unwind, and silence here would leak a stale symbol
              # cache with no trace.
              Rubik::Log.warn(:ast, "[ASTService] cache save failed: #{e.class}: #{e.message}")
            end
            ast_graph.clear if ast_graph.respond_to?(:clear)
          end

          ast_graph
        end
      end

      # Drop graph entries for files inside the project root that the context
      # scanner no longer reports — e.g. subtrees that became covered by an
      # ignore rule (the scanner's whole-subtree pruning is stronger than the
      # legacy one-level fnmatch filter). Without this, symbols loaded from a
      # pre-upgrade cache would linger in the graph and be re-saved forever.
      # Guarded on a non-empty scan so a failed scan can never wipe the graph.
      # Files outside the primary root (additional roots, external dirs) are
      # untouched: the context index may not cover them.
      # Returns the number of purged entries.
      def purge_stale_entries!(ast_graph, context_index, root_dir)
        files = context_index.files
        return 0 if files.empty?

        is_win = Rubik::Platform.windows?
        norm_root = Rubik::Platform.normalize_path_raw(root_dir).chomp("/")
        root_prefix = "#{norm_root}/"
        root_prefix_cmp = is_win ? root_prefix.downcase : root_prefix

        known_keys = if is_win
                       files.keys.to_h { |k| [k.downcase, true] }
                     else
                       files.keys.to_h { |k| [k, true] }
                     end

        supported = Rubik::AST::Extractor.supported_extensions
        stale = []

        ast_graph.indexed_paths.each do |path|
          norm = Rubik::Platform.normalize_path_raw(path)
          norm_cmp = is_win ? norm.downcase : norm
          next unless norm_cmp.start_with?(root_prefix_cmp)

          rel = norm[root_prefix.length..]
          rel_key = is_win ? rel.downcase : rel
          stale << path if supported.include?(File.extname(rel).downcase) && !known_keys.key?(rel_key)
        end

        stale.each { |path| ast_graph.remove_file(path) }
        stale.size
      end
    end
  end
end
