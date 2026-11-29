# frozen_string_literal: true

require_relative "../platform"

module Rubik
  module AST
    # Path and leaf-name indexes backing Graph lookups (issue #717).
    #
    # Every method runs while Graph holds its @mutex: the index is mutated in
    # the same critical section as the hashes it mirrors, so readers never see
    # a path registered without its symbols. Do not call it lock-free.
    #
    # Path keys are canonicalised once at insertion, so a lookup only expands
    # and (on a lexical miss) realpaths the queried spelling instead of every
    # stored key. The leaf index buckets symbols by the last `#`/`.`/`::`
    # segment so candidate queries do not scan the whole qualified-key space.
    class LookupIndex
      def initialize
        clear
      end

      def clear
        @lexical_keys = {}
        @resolved_keys = {}
        @key_norms = {}
        @leaf_index = {}
        @key_leaves = {}
        @sorted_entries = nil
      end

      # O(1) canonical-key lookup for one path spelling.
      def key_for_path(file_path)
        lexical = Rubik::Platform.normalize_path(File.expand_path(file_path))
        return @lexical_keys[lexical] if @lexical_keys.key?(lexical)

        resolved = resolved_norm(file_path)
        resolved ? @resolved_keys[resolved] : nil
      end

      # The stored key for an already-known file, or the given spelling when
      # the file is new. Keeps a file's canonical key stable across re-indexes
      # done through a different path spelling.
      def canonical_or_self(file_path)
        key_for_path(file_path) || file_path
      end

      def register_path(file_path, stored_key)
        lexical = Rubik::Platform.normalize_path(File.expand_path(file_path))
        resolved = resolved_norm(file_path)
        detach_path(stored_key)
        @lexical_keys[lexical] = stored_key
        @resolved_keys[resolved] = stored_key if resolved
        @key_norms[stored_key] = [lexical, resolved].compact
      end

      def unregister_path(stored_key)
        detach_path(stored_key)
      end

      def register_symbol(qualified_key, symbol)
        detach_symbol(qualified_key)
        leaf = leaf_of(symbol.name).downcase
        (@leaf_index[leaf] ||= []) << [qualified_key, symbol]
        @key_leaves[qualified_key] = leaf
        invalidate_sorted_entries
      end

      # `_symbols` mirrors the removed array for callers that already have it;
      # qualified keys are unique so detaching by key is sufficient.
      def unregister_symbols(qualified_key, _symbols)
        detach_symbol(qualified_key)
        invalidate_sorted_entries
      end

      # Candidate pairs in the same order the former full scan produced.
      def leaf_candidates(query)
        bucket = @leaf_index[leaf_of(query).downcase]
        return [] unless bucket

        filter_candidates(bucket, query)
      end

      # Shared predicate for the leaf index and the defensive @symbols fallback.
      def filter_candidates(pairs, query)
        folded = query.downcase
        pairs.select do |_key, symbol|
          name = symbol.name.to_s
          name.downcase == folded || leaf_of(name).downcase == folded ||
            name.downcase.end_with?("##{folded}", ".#{folded}", "::#{folded}")
        end.sort_by(&:first).uniq(&:first)
      end

      # [key, symbol, downcased name] triples: the sort and the per-symbol
      # downcase are done once and reused by repeated searches.
      def sorted_entries(qualified_symbols, plain_symbols)
        @sorted_entries ||= begin
          entries = qualified_symbols.sort_by { |key, _symbol| key }
          entries = plain_symbols.map { |name, sym| ["#{sym.file}##{name}", sym] }.sort_by(&:first) if entries.empty?
          entries.map { |key, sym| [key, sym, sym.name.to_s.downcase] }
        end
      end

      def invalidate_sorted_entries
        @sorted_entries = nil
      end

      private

      def leaf_of(name)
        name.to_s.split(/[#.:]/).last.to_s
      end

      def resolved_norm(file_path)
        resolved = Rubik::Platform.resolved_path_best_effort(file_path)
        resolved && Rubik::Platform.normalize_path(resolved)
      end

      def detach_path(stored_key)
        norms = @key_norms.delete(stored_key)
        return unless norms

        norms.each do |norm|
          @lexical_keys.delete(norm) if @lexical_keys[norm] == stored_key
          @resolved_keys.delete(norm) if @resolved_keys[norm] == stored_key
        end
      end

      def detach_symbol(qualified_key)
        leaf = @key_leaves.delete(qualified_key)
        return unless leaf

        bucket = @leaf_index[leaf]
        return unless bucket

        bucket.reject! { |key, _symbol| key == qualified_key }
        @leaf_index.delete(leaf) if bucket.empty?
      end
    end
  end
end
