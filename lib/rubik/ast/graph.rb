# frozen_string_literal: true

require_relative "symbol"
require_relative "extractor"
require_relative "cache_store"
require_relative "lookup_index"

module Rubik
  module AST
    class SymbolMap < Hash
      attr_reader :qualified_symbols

      def initialize(plain = {}, qualified = {})
        super()
        @qualified_symbols = qualified
        replace(plain)
      end

      def [](key)
        super || @qualified_symbols[key]
      end

      # Checks whether a symbol key exists in either the plain or qualified symbol maps.
      #
      # @param key [String] the symbol name or qualified key to look up
      # @return [Boolean] true if the key is present in either map
      def key?(key)
        super || @qualified_symbols.key?(key)
      end

      # deprecated: use #key?; kept for callers using the legacy Hash#has_key? spelling.
      alias has_key? key?
    end

    class Graph
      def initialize
        @symbols = {}
        @qualified_symbols = {}
        @file_symbols = Hash.new { |h, k| h[k] = [] }
        @extraction_status = {}
        @extraction_source = {}
        @extraction_digest = {}
        @file_versions = Hash.new(0)
        @empty_outlines = {}
        @lookup_index = LookupIndex.new
        @mutex = Mutex.new
        @warmup_generation = 0
        @warmup_status = { state: :ready, indexed: 0, total: nil, generation: 0 }
      end

      # Last extraction status recorded for a file (issue #147): :ok,
      # :partial, :failed, or :unavailable. Lets callers tell "no symbols"
      # apart from "extraction failed" without re-running the extractor.
      def extraction_status(file_path)
        @mutex.synchronize { _get_extraction_status_unlocked(file_path) }
      end

      def symbols
        @mutex.synchronize do
          SymbolMap.new(@symbols.dup, @qualified_symbols.dup)
        end
      end

      def file_symbols
        @mutex.synchronize do
          @file_symbols.each_with_object(Hash.new { |hash, path| hash[path] = [] }) do |(file_path, symbols), snapshot|
            snapshot[file_path] = symbols.dup
          end
        end
      end

      # Cheap membership check for callers that only need to know whether a
      # file is indexed; avoids building a full snapshot via #file_symbols.
      def indexed?(file_path)
        @mutex.synchronize do
          next true if @file_symbols.key?(file_path)

          key = @lookup_index.key_for_path(file_path)
          !key.nil? && @file_symbols.key?(key)
        end
      end

      # Path-key snapshot without duplicating every symbol array.
      def indexed_paths
        @mutex.synchronize { @file_symbols.keys }
      end

      def clear
        @mutex.synchronize do
          @symbols.clear
          @qualified_symbols.clear
          @file_symbols.clear
          @extraction_status.clear
          @extraction_source.clear
          @extraction_digest.clear
          @file_versions.clear
          @empty_outlines.clear
          @lookup_index.clear
          @warmup_generation += 1
          @warmup_status = { state: :ready, indexed: 0, total: nil, generation: @warmup_generation }
        end
      end

      def index_file(file_path, content = nil)
        # Parse outside the lock (issue #696); a version check then guards the
        # merge against a fresher concurrent entry (issue #1005).
        version = @mutex.synchronize { @file_versions[_file_key_unlocked(file_path)] }
        result = Extractor.extract_result(file_path, content)
        @mutex.synchronize do
          return result if @file_versions[_file_key_unlocked(file_path)] != version

          merged = _merge_extraction_result_unlocked(file_path, result)
          @file_versions[_file_key_unlocked(file_path)] = version + 1
          merged
        end
      end

      def remove_file(file_path)
        @mutex.synchronize do
          _remove_file_unlocked(file_path, clear_status: true)
          @file_versions.delete(_file_key_unlocked(file_path))
          @empty_outlines.delete(_file_key_unlocked(file_path))
        end
      end

      def load_from_cache(cache_store)
        return 0 unless cache_store

        loaded_files, statuses, sources = cache_store.load_with_statuses
        return 0 if loaded_files.nil? || loaded_files.empty?

        # Re-extract degraded fallback entries outside the lock (#696/#1005).
        refreshed = {}
        loaded_files.each_key do |file_path|
          next unless sources && sources[file_path] == :fallback

          refreshed[file_path] = Extractor.extract_result(file_path, nil)
        end

        @mutex.synchronize do
          # Evict files absent from the cache snapshot (#1005).
          @file_symbols.each_key do |stale|
            _remove_file_unlocked(stale, clear_status: true)
            @file_versions.delete(stale)
            @empty_outlines.delete(stale)
          end

          total_symbols = 0
          loaded_files.each do |file_path, syms|
            stored_key = @lookup_index.canonical_or_self(file_path)
            ext = File.extname(stored_key).downcase
            lang = CacheStore::LANGUAGE_MAP[ext] || "code"

            result = refreshed[file_path]
            if result
              syms = result.symbols
              statuses[file_path] = result.status
              sources[file_path] = result.source
              # Stale-pin guard: save must not pin symbols under newer content.
              @extraction_digest[stored_key] = result.content_digest if result.content_digest
            end

            @file_symbols[stored_key] = syms.dup
            @extraction_status[stored_key] = statuses[file_path] || :ok
            @extraction_source[stored_key] = sources ? sources[file_path] : :unknown
            @lookup_index.register_path(stored_key, stored_key)
            @file_versions[stored_key] = (@file_versions[stored_key] || 0) + 1
            syms.each do |sym|
              @symbols[sym.name] = sym
              q_key = "#{lang}:#{stored_key}##{sym.name}"
              @qualified_symbols[q_key] = sym
              @lookup_index.register_symbol(q_key, sym)
              total_symbols += 1
            end
          end
          @lookup_index.invalidate_sorted_entries
          total_symbols
        end
      end

      def smart_context_for(symbol_name)
        target, dependencies = @mutex.synchronize do
          candidates = _symbol_candidate_pairs_unlocked(symbol_name)
          next nil unless candidates.length == 1

          target = candidates.first.last
          target_scope = _symbol_scope(target.name)
          deps = []
          target.calls.each do |called_name|
            dep_candidates = _symbol_candidate_pairs_unlocked(called_name).map(&:last)
            matching = dep_candidates.find { |s| s.file && target.file && Rubik::Platform.path_equal?(s.file, target.file) && _symbol_scope(s.name) == target_scope } ||
                       dep_candidates.find { |s| s.file && target.file && Rubik::Platform.path_equal?(s.file, target.file) } ||
                       (dep_candidates.first if dep_candidates.length == 1)
            deps << matching if matching
          end
          [target, deps]
        end
        return "" unless target

        # Symbol#body can fall back to File.readlines; keep that disk I/O
        # outside the graph lock so it cannot serialize concurrent readers.
        body = target.body
        context_blocks = []
        context_blocks << "# Target symbol: #{target.name} (#{target.file}:#{target.line_start}-#{target.line_end})"
        context_blocks << body if body

        dependencies.each do |matching|
          context_blocks << "# Dependency signature: #{matching.name}"
          context_blocks << matching.signature
        end

        context_blocks.join("\n\n")
      end

      def outline_for(file_path)
        # Snapshot under the lock; parse outside it (disk I/O, issue #696).
        syms = @mutex.synchronize { _get_file_symbols_unlocked(file_path).dup }
        if syms.empty?
          return "No symbols found in '#{file_path}'." unless File.exist?(file_path)

          key = @mutex.synchronize { _file_key_unlocked(file_path) }
          # Clean empty results are memoized (#1005); failed/partial statuses
          # stay visible to GetOutlineTool by invalidating the memo.
          status = @mutex.synchronize { _get_extraction_status_unlocked(file_path) }
          if @mutex.synchronize { @empty_outlines.key?(key) }
            return "No symbols found in '#{file_path}'." unless [:failed, :partial].include?(status)

            @mutex.synchronize { @empty_outlines.delete(key) }
          end

          result = Extractor.extract_result(file_path, nil)
          # Merge below so failed statuses remain visible to GetOutlineTool.
          syms = @mutex.synchronize do
            merged = _merge_extraction_result_unlocked(file_path, result)
            @empty_outlines[key] = true if merged.empty? && result.status == :ok
            merged.dup
          end
        end

        return "No symbols found in '#{file_path}'." if syms.empty?

        lines = ["=== Outline for #{file_path} (#{syms.size} symbols) ==="]
        syms.sort_by(&:line_start).each do |sym|
          indent = [:class, :struct, :module, :interface, :type].include?(sym.kind) ? "" : "  "
          lines << "#{indent}• [#{sym.kind.to_s.upcase}] #{sym.name} (lines #{sym.line_start}-#{sym.line_end}) -> #{sym.signature}"
        end
        lines.join("\n")
      end

      private

      def _remove_file_unlocked(file_path, clear_status: false)
        stored_key = @lookup_index.key_for_path(file_path) || file_path

        if clear_status
          @extraction_status.delete(stored_key)
          @extraction_source.delete(stored_key)
          @extraction_digest.delete(stored_key)
        end

        existing = @file_symbols.delete(stored_key) || []
        @lookup_index.unregister_path(stored_key)
        return if existing.empty?

        ext = File.extname(stored_key).downcase
        lang = CacheStore::LANGUAGE_MAP[ext] || "code"

        existing.each do |sym|
          q_key = "#{lang}:#{stored_key}##{sym.name}"
          @qualified_symbols.delete(q_key)
          @lookup_index.unregister_symbols(q_key, [sym])
          next unless sym.file

          alt_key = "#{lang}:#{sym.file}##{sym.name}"
          @qualified_symbols.delete(alt_key)
          @lookup_index.unregister_symbols(alt_key, [sym])
        end

        removed = {}.compare_by_identity
        existing.each { |sym| removed[sym] = true }
        existing.map(&:name).uniq.each do |name|
          next unless removed.key?(@symbols[name])

          replacement = _find_remaining_symbol_unlocked(name)
          replacement ? @symbols[name] = replacement : @symbols.delete(name)
        end
        @lookup_index.invalidate_sorted_entries
      end

      # The plain map keeps the most recently indexed definition of a name, so
      # fall back to the most recently indexed file that still defines it.
      def _find_remaining_symbol_unlocked(name)
        @file_symbols.reverse_each do |_file_path, syms|
          syms.reverse_each do |sym|
            return sym if sym.name == name
          end
        end
        nil
      end

      def _get_file_symbols_unlocked(file_path)
        key = @lookup_index.key_for_path(file_path)
        stored = key && @file_symbols.fetch(key, nil)
        return stored if stored

        # Directly-populated maps (tests, migrations) may predate the index.
        @file_symbols.fetch(file_path, nil) || []
      end

      def _get_extraction_status_unlocked(file_path)
        return @extraction_status[file_path] if @extraction_status.key?(file_path)

        key = @lookup_index.key_for_path(file_path)
        key ? @extraction_status[key] : nil
      end

      def _file_key_unlocked(file_path)
        @lookup_index.canonical_or_self(file_path)
      end
    end
  end
end

require_relative "graph_extensions"
