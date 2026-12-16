# frozen_string_literal: true

require_relative "../errors"
require_relative "../log"

module Rubik
  module AST
    class SymbolMap < Hash
      FETCH_DEFAULT = Object.new.freeze

      def values
        qualified_values = @qualified_symbols.sort_by { |key, _symbol| key }.map(&:last)
        qualified_ids = {}.compare_by_identity
        qualified_values.each { |symbol| qualified_ids[symbol] = true }
        super.reject { |symbol| qualified_ids.key?(symbol) } + qualified_values
      end

      def size
        values.length
      end
      alias length size

      def empty?
        super && @qualified_symbols.empty?
      end

      def fetch(key, default = FETCH_DEFAULT)
        if key?(key)
          self[key]
        elsif block_given?
          yield(key)
        elsif !default.equal?(FETCH_DEFAULT)
          default
        else
          raise KeyError, "key not found: #{key.inspect}"
        end
      end

      def include?(key)
        key?(key)
      end
      alias member? include?

      def keys
        (super + @qualified_symbols.keys).uniq
      end

      def each(&)
        return enum_for(:each) unless block_given?

        combined = (Hash.instance_method(:to_a).bind_call(self) + @qualified_symbols.to_a).uniq(&:first)
        combined.each(&)
        self
      end
      alias each_pair each

      def each_key(&)
        return enum_for(:each_key) unless block_given?

        keys.each(&)
        self
      end

      def each_value(&)
        return enum_for(:each_value) unless block_given?

        values.each(&)
        self
      end

      def assoc(key)
        return nil unless key?(key)

        [key, self[key]]
      end

      def to_h(&)
        h = Hash.instance_method(:to_h).bind_call(self)
        @qualified_symbols.each { |k, v| h[k] ||= v }
        if block_given?
          h.each_with_object({}) do |(k, v), acc|
            nk, nv = yield(k, v)
            acc[nk] = nv
          end
        else
          h
        end
      end

      def dig(key, *rest)
        val = self[key]
        return val if rest.empty? || val.nil?
        return val.dig(*rest) if val.respond_to?(:dig)

        raise TypeError, "#{val.class} does not have #dig method"
      end

      def slice(*keys_to_slice)
        plain = {}
        qual = {}
        plain_key_check = Hash.instance_method(:key?).bind(self)
        plain_fetch = Hash.instance_method(:[]).bind(self)
        keys_to_slice.each do |k|
          if plain_key_check.call(k)
            plain[k] = plain_fetch.call(k)
          elsif @qualified_symbols.key?(k)
            qual[k] = @qualified_symbols[k]
          end
        end
        SymbolMap.new(plain, qual)
      end
    end

    class Graph
      class AmbiguousSymbolError < Rubik::Error
        attr_reader :query, :candidates

        def initialize(query, candidates)
          @query = query
          @candidates = candidates
          super("Ambiguous symbol '#{query}'. Use a qualified key. Candidates:\n- #{candidates.join("\n- ")}")
        end
      end

      def begin_warmup(total: nil)
        @mutex.synchronize do
          @warmup_generation += 1
          @warmup_status = { state: :warming, indexed: 0, total: total, generation: @warmup_generation }
          @warmup_generation
        end
      end

      def update_warmup(generation, indexed: nil, total: nil)
        @mutex.synchronize do
          return false unless generation == @warmup_status[:generation] && @warmup_status[:state] == :warming

          @warmup_status[:indexed] = [indexed, 0].max unless indexed.nil?
          @warmup_status[:total] = [total, 0].max unless total.nil?
          true
        end
      end

      def finish_warmup(generation, state: :ready)
        @mutex.synchronize do
          return false unless generation == @warmup_status[:generation]

          @warmup_status[:state] = state
          true
        end
      end

      def warmup_status
        @mutex.synchronize { @warmup_status.dup }
      end

      # Search each qualified definition once and return deterministic relevance order.
      def search_symbols(query)
        q = query.to_s.downcase
        return [] if q.empty?

        @mutex.synchronize do
          entries = @lookup_index.sorted_entries(@qualified_symbols, @symbols)
          entries.select { |_key, _sym, folded| folded.include?(q) }
                 .sort_by { |key, _sym, folded| [_search_rank(folded, q), key] }
                 .map { |_key, sym, _folded| sym }
        end
      end

      def symbol_candidates(symbol_name)
        @mutex.synchronize { _symbol_candidate_pairs_unlocked(symbol_name).map(&:first) }
      end

      # A bare query with multiple definitions is ambiguous; unresolved receiver
      # dispatches remain in the call list without being assigned to a symbol.
      def callers_of(symbol_name)
        @mutex.synchronize do
          candidates = _symbol_candidate_pairs_unlocked(symbol_name)
          return [] if candidates.empty?
          raise AmbiguousSymbolError.new(symbol_name, candidates.map(&:first)) if candidates.length > 1

          target_key, target = candidates.first
          target_names = caller_targets(symbol_name)
          target_name_count = _symbol_candidate_pairs_unlocked(_symbol_leaf(target.name)).length
          target_scoped_count = _symbol_candidate_pairs_unlocked(target.name).length
          known_symbols = @qualified_symbols.values.uniq
          known_symbols = @symbols.values.uniq if known_symbols.empty?
          known_symbols.select do |caller|
            caller.calls.any? do |call|
              _call_matches_symbol?(call, caller, target, target_key, target_names, target_name_count, target_scoped_count)
            end
          end
        end
      end

      # Persists the in-memory graph. Failed-extraction files are excluded:
      # their in-memory symbols are protected stale data or untrustworthy
      # best-effort fallback, and pinning them under a fresh stat would make
      # the staleness permanent. Each surviving entry carries the digest of
      # the source it was extracted from, so CacheStore can drop a file that
      # changed while warm-up was still running.
      def save_to_cache(cache_store)
        return false unless cache_store

        snapshot = nil
        statuses = nil
        sources = nil
        digests = nil
        skipped_failed = 0
        @mutex.synchronize do
          snapshot = @file_symbols.each_with_object({}) do |(file_path, symbols), copy|
            if _get_extraction_status_unlocked(file_path) == :failed
              skipped_failed += 1
              next
            end

            copy[file_path] = symbols.dup
          end
          statuses = {}
          sources = {}
          digests = {}
          snapshot.each_key do |file_path|
            statuses[file_path] = _get_extraction_status_unlocked(file_path) || :ok
            sources[file_path] = @extraction_source[file_path] || :unknown
            digests[file_path] = @extraction_digest[file_path]
          end
        end
        skipped = "cache snapshot excluded #{skipped_failed} file(s) with failed extractions; they re-extract on next boot"
        Rubik::Log.warn(:ast, skipped) if skipped_failed.positive?

        CacheStore.save_via(cache_store, snapshot, statuses, sources, digests)
      end

      def symbol_definition(symbol_name)
        target = @mutex.synchronize do
          candidates = _symbol_candidate_pairs_unlocked(symbol_name)
          next nil unless candidates.length == 1

          candidates.first.last
        end
        return nil unless target

        # Symbol#body can fall back to File.readlines; read it outside the
        # graph lock so it cannot serialize concurrent readers (issue #560).
        {
          name: target.name,
          kind: target.kind,
          file: target.file,
          line_start: target.line_start,
          line_end: target.line_end,
          signature: target.signature,
          body: target.body,
          docstring: target.docstring,
          calls: target.calls
        }
      end

      private

      # Source identity is size plus mtime; a changed file invalidates results
      # parsed before the change (issue #1005).
      def _source_stamp(file_path)
        stat = File.stat(file_path)
        [stat.mtime, stat.size]
      rescue SystemCallError, TypeError
        nil
      end

      # Caller holds @mutex. Discard a result whose source changed while it was
      # parsed; only a current result may merge and update freshness bookkeeping.
      def _merge_with_freshness(file_path, result, observed_stamp:, content_authoritative:)
        key = _file_key_unlocked(file_path)
        current_stamp = _source_stamp(file_path)
        unless content_authoritative || observed_stamp.nil? || observed_stamp == current_stamp
          Rubik::Log.debug(:ast, "discarded stale extraction for #{key}; source changed during parse")
          return _get_file_symbols_unlocked(key).dup
        end

        clean_empty = result.status == :ok && result.symbols.empty?
        @empty_outlines.delete(key) unless clean_empty
        merged = _merge_extraction_result_unlocked(file_path, result)
        @file_versions[key] += 1
        @empty_outlines[key] = current_stamp if clean_empty && merged.empty?
        merged
      end

      # Caller holds @mutex. A memo is valid only for a clean empty extraction
      # of the current source; failed or partial results stay visible.
      def _empty_outline_memo_stale?(file_path)
        key = _file_key_unlocked(file_path)
        return true unless @empty_outlines.key?(key)

        status = _get_extraction_status_unlocked(file_path)
        if [:failed, :partial].include?(status)
          @empty_outlines.delete(key)
          return true
        end

        @empty_outlines[key] != _source_stamp(file_path)
      end

      # Caller must hold @mutex. Extraction itself runs outside the lock.
      def _merge_extraction_result_unlocked(file_path, result)
        # The canonical key keeps a file's identity stable across path spellings.
        stored_key = _file_key_unlocked(file_path)
        @extraction_status[stored_key] = result.status
        @extraction_source[stored_key] = result.source

        # A failed extraction must not silently DELETE the file's previously
        # indexed symbols (issue #147): stale-but-known beats unknown, and
        # the log line makes the downgrade visible. The best-effort symbols
        # are only indexed when there is nothing to protect.
        if result.status == :failed
          existing = _get_file_symbols_unlocked(stored_key)
          unless existing.empty?
            Rubik::Log.warn(:ast, "extraction failed for #{stored_key} (#{result.detail}); keeping previously indexed symbols")
            return existing
          end
        end

        _remove_file_unlocked(stored_key)
        @extraction_digest.delete(stored_key)
        @extraction_digest[stored_key] = result.content_digest if result.content_digest

        ext = File.extname(stored_key).downcase
        lang = CacheStore::LANGUAGE_MAP[ext] || "code"

        extracted = result.symbols
        if result.status == :failed
          # Truthful accounting: the fallback symbols ARE indexed when
          # nothing pre-existing needed protection — even when there are
          # none, the log must not claim otherwise.
          Rubik::Log.warn(:ast, "extraction failed for #{stored_key} (#{result.detail}); indexing #{extracted.length} best-effort fallback symbols")
        end
        @lookup_index.register_path(stored_key, stored_key)
        extracted.each do |sym|
          @symbols[sym.name] = sym
          q_key = "#{lang}:#{stored_key}##{sym.name}"
          @qualified_symbols[q_key] = sym
          @file_symbols[stored_key] << sym
          @lookup_index.register_symbol(q_key, sym)
        end
        extracted
      end

      def _search_rank(name, query)
        return 0 if name == query
        return 1 if name.start_with?(query)

        2
      end

      def caller_targets(symbol_name)
        candidates = _symbol_candidate_pairs_unlocked(symbol_name)
        return [] unless candidates.length == 1

        key, symbol = candidates.first
        [key, symbol.name].uniq
      end

      def _symbol_candidate_pairs_unlocked(symbol_name)
        query = symbol_name.to_s
        return [] if query.empty?

        exact = @qualified_symbols[query]
        return [[query, exact]] if exact

        # The leaf bucket is exactly the former full-scan candidate set;
        # the @symbols fallback only covers the defensive empty-qualified case.
        return @lookup_index.leaf_candidates(query) unless @qualified_symbols.empty?

        pairs = @symbols.map { |name, sym| ["#{sym.file}##{name}", sym] }
        @lookup_index.filter_candidates(pairs, query)
      end

      def _symbol_leaf(name)
        name.to_s.split(/[#.:]/).last.to_s
      end

      def _symbol_scope(name)
        value = name.to_s
        separator = [value.rindex("#"), value.rindex("."), value.rindex("::")].compact.max
        separator ? value[0...separator] : nil
      end

      def _normalized_call_name(name)
        name.to_s.gsub("::", "#").gsub(".", "#").sub(/!\z/, "")
      end

      def _call_matches_symbol?(call, caller, target, target_key, target_names, target_name_count, target_scoped_count = target_name_count)
        value = call.to_s.strip.sub(/!\z/, "")
        normalized = _normalized_call_name(value)
        target_name = _normalized_call_name(target.name)
        same_file = caller.file && target.file && Rubik::Platform.path_equal?(caller.file, target.file)
        return true if value == target_key
        return true if normalized == target_name && (target_scoped_count == 1 || same_file)

        leaf = _symbol_leaf(value)
        return false unless leaf == _symbol_leaf(target.name)
        return true if target_name_count == 1 && !value.match?(/[.#:]|->/)

        call_scope = _symbol_scope(value)
        target_scope = _symbol_scope(target.name)
        caller_scope = _symbol_scope(caller.name)
        return true if call_scope == target_scope && call_scope && same_file

        caller_recv = caller_scope && caller_scope[/\A\(\s*([A-Za-z_]\w*)\b/, 1]
        self_scopes = ["self", "this", caller_recv].compact
        return true if self_scopes.include?(call_scope) && caller_scope == target_scope && same_file

        # Bare calls are local to one lexical scope; unknown receiver calls stay unresolved.
        lexical_scope_matches = target_scope ? caller_scope == target_scope : caller_scope.nil?
        !value.match?(/[.#:]|->/) && target_names.include?(target.name) && same_file && lexical_scope_matches
      end
    end
  end
end
