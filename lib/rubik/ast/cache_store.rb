# frozen_string_literal: true

require "json"
require "fileutils"
require "digest"
require_relative "symbol"
require_relative "extraction_result"
require_relative "treesitter_extractor"
require_relative "../platform"

module Rubik
  module AST
    class CacheStore
      SCHEMA_VERSION = 2

      # Invalidates cache entries when the extractor that produced them may
      # have changed: a rubik upgrade, tree-sitter becoming (un)available, or
      # a different grammar pack. A cache written under a different
      # fingerprint is discarded wholesale instead of serving stale symbols.
      # When `include_tree_sitter: false`, skip probing TreeSitterExtractor so
      # Ruby-only caches do not lazy-load the native grammar pack (#1305).
      def self.extractor_fingerprint(include_tree_sitter: true)
        version = defined?(Rubik::VERSION) ? Rubik::VERSION : "unknown"
        return "#{version}|no-ts|skipped" unless include_tree_sitter

        ts = defined?(Rubik::AST::TreeSitterExtractor) && Rubik::AST::TreeSitterExtractor.available?
        grammar = if ts && defined?(TreeSitterLanguagePack)
                    if defined?(TreeSitterLanguagePack::VERSION)
                      TreeSitterLanguagePack::VERSION.to_s
                    elsif TreeSitterLanguagePack.respond_to?(:version)
                      TreeSitterLanguagePack.version.to_s
                    else
                      "unknown"
                    end
                  else
                    "none"
                  end
        "#{version}|#{ts ? 'ts' : 'no-ts'}|#{grammar}"
      end

      def self.entries_use_tree_sitter?(files)
        return false unless files.is_a?(Hash)

        files.any? { |rel_path, entry| entry_uses_tree_sitter?(rel_path, entry) }
      end

      def self.entry_uses_tree_sitter?(rel_path, entry)
        path_str = rel_path.to_s
        # Confined-path validation runs after fingerprint checks; reject
        # NUL-byte keys here so corrupt JSON cannot raise ArgumentError or
        # falsely trigger a tree-sitter load.
        return false if path_str.b.include?("\0")

        if entry.is_a?(Hash)
          return true if entry["source"] == "tree_sitter"

          lang = entry["language"]
          return true if lang.is_a?(String) && !lang.empty? && lang != "ruby" && lang != "unknown"
        end

        ext = File.extname(path_str).downcase
        !!(defined?(Rubik::AST::TreeSitterExtractor) && Rubik::AST::TreeSitterExtractor.supports?(ext))
      end

      def self.fingerprint_matches?(cached_fingerprint, expected_fingerprint, include_tree_sitter: true)
        return true unless cached_fingerprint
        return false unless cached_fingerprint.is_a?(String) && expected_fingerprint.is_a?(String)
        return cached_fingerprint == expected_fingerprint if include_tree_sitter

        cached_fingerprint.split("|", 2).first == expected_fingerprint.split("|", 2).first
      end

      LANGUAGE_MAP = {
        ".rb" => "ruby",
        ".py" => "python",
        ".go" => "go",
        ".rs" => "rust",
        ".zig" => "zig",
        ".c" => "c",
        ".h" => "c",
        ".cpp" => "cpp",
        ".hpp" => "cpp",
        ".cc" => "cpp",
        ".cxx" => "cpp",
        ".hxx" => "cpp",
        ".mjs" => "javascript",
        ".mts" => "typescript",
        ".pyi" => "python",
        ".ts" => "typescript",
        ".tsx" => "typescript",
        ".js" => "javascript",
        ".jsx" => "javascript"
      }.freeze

      attr_reader :root_dir, :home_dir

      def initialize(root_dir: Dir.pwd, home_dir: nil)
        @root_dir = File.expand_path(root_dir)
        @home_dir = home_dir ? File.expand_path(home_dir) : Rubik::Platform.home_dir
      end

      def cache_path
        rubik_dir = File.join(@root_dir, ".rubik")
        primary = File.join(rubik_dir, "cache", "ast_index.json")
        return primary if writable_primary_cache?(rubik_dir, primary)

        project_hash = Digest::SHA256.hexdigest(@root_dir)[0..11]
        File.join(@home_dir, ".rubik", "cache", project_hash, "ast_index.json")
      end

      def writable_primary_cache?(rubik_dir, primary)
        File.directory?(rubik_dir) && (File.writable?(rubik_dir) || (File.exist?(primary) && File.writable?(primary)))
      rescue SystemCallError
        false
      end

      def save(file_symbols_hash, statuses: {}, sources: {}, digests: {})
        return false unless file_symbols_hash.is_a?(Hash)

        statuses = {} unless statuses.is_a?(Hash)
        sources = {} unless sources.is_a?(Hash)
        digests = {} unless digests.is_a?(Hash)
        previous = previous_entries

        files = {}
        norm_root_prefix = "#{Rubik::Platform.normalize_path_raw(@root_dir)}/"

        file_symbols_hash.each do |file_path, syms|
          next if syms.nil? || syms.empty?

          full_path = File.expand_path(file_path, @root_dir)

          stat = begin
            File.stat(full_path)
          rescue SystemCallError
            nil
          end
          next unless stat&.file?

          norm_full = Rubik::Platform.normalize_path_raw(full_path)
          rel_path = if norm_full.start_with?(norm_root_prefix)
                       norm_full.delete_prefix(norm_root_prefix)
                     else
                       file_path.to_s.tr("\\", "/")
                     end

          ext = File.extname(full_path).downcase
          lang = LANGUAGE_MAP[ext] || "unknown"

          # Unchanged files keep the digest computed at index/load time;
          # re-hashing every file on each watcher batch dominated save cost.
          prior = previous[rel_path]
          prior_digest = (prior["digest"] if prior && self.class.entry_matches_stat?(prior, stat))
          expected_digest = digests[file_path]
          digest = if expected_digest
                     prior_digest == expected_digest ? expected_digest : hash_file(full_path)
                   else
                     prior_digest || hash_file(full_path)
                   end
          # The file changed after these symbols were extracted: persisting
          # them would pin old symbols under the new content's digest, so drop
          # this entry and let the next scan re-extract it.
          next if digest.nil? || (expected_digest && digest != expected_digest)

          # Bodies are intentionally NOT persisted: they dominate the cache
          # size and are re-extracted lazily from source via Symbol#body.
          # `status` carries the issue-#147 extraction status so the
          # loaded graph can keep telling "parsed clean" from "partial" —
          # entries predating the field read as :ok, the only status they
          # could ever have been saved under.
          files[rel_path] = {
            "language" => lang,
            "mtime" => stat.mtime.to_i,
            "mtime_f" => stat.mtime.to_f,
            "size" => stat.size,
            "digest" => digest,
            "status" => (statuses[file_path] || :ok).to_s,
            "source" => (sources[file_path] || :unknown).to_s,
            "symbols" => syms.map { |sym| sym.to_h(include_body: false) }
          }
        end

        needs_ts = self.class.entries_use_tree_sitter?(files)
        data = {
          "version" => SCHEMA_VERSION,
          "fingerprint" => self.class.extractor_fingerprint(include_tree_sitter: needs_ts),
          "last_scan" => Time.now.to_i,
          "files" => files
        }

        target_path = cache_path
        Rubik::Platform.atomic_write(target_path, JSON.generate(data))
        true
      rescue StandardError => e
        Rubik::Log.warn(:ast, "cache save failed (#{e.class}: #{e.message}); next index rebuild starts from scratch")
        false
      end

      # Dispatch a cache save across duck-typed stores. The canonical #save
      # contract is (hash, statuses: {}) with a FULL statuses map (every
      # snapshot file present, :ok or not), but gem consumers may hand the
      # graph a narrower store. The signature is probed instead of rescuing
      # ArgumentError around the call — a genuine ArgumentError raised inside
      # a store's save must surface, and a failing save must never be
      # silently retried single-arg (double side effects).
      #
      # Classification: a `statuses:` keyword (or **kwargs) means the kwarg
      # call; otherwise the store is treated as 1-arity and non-ok statuses
      # are dropped with a warn (such entries reload as :ok). When the
      # signature cannot be read at all — save resolves through
      # method_missing, or the object has no save — the canonical kwarg call
      # is kept: the call itself surfaces any problem, exactly as the
      # pre-probe code did. respond_to_missing?-backed proxies report
      # [[:rest]] and are therefore treated as 1-arity: behavioral probing
      # would risk double invocation.
      def self.entry_matches_stat?(entry, stat)
        return false unless entry.is_a?(Hash)
        return false unless entry["size"].to_i == stat.size

        cached_mtime_f = entry["mtime_f"]&.to_f
        if cached_mtime_f
          (stat.mtime.to_f - cached_mtime_f).abs < 0.0001
        else
          stat.mtime.to_i == entry["mtime"].to_i
        end
      end

      def previous_entries
        target = cache_path
        return {} unless File.exist?(target)

        data = JSON.parse(File.read(target))
        data.is_a?(Hash) && data["files"].is_a?(Hash) ? data["files"] : {}
      rescue JSON::ParserError, SystemCallError
        {}
      end

      # Hash the same text-mode view of the file the extractor parsed. On
      # Windows File.read translates CRLF to LF, so hashing the raw bytes
      # (Digest::SHA256.file) would disagree with the digest Extractor
      # recorded for the exact source it extracted, and every entry would be
      # dropped as "changed after extraction" (issue #768 regression).
      def hash_file(path)
        Digest::SHA256.hexdigest(File.read(path))
      rescue SystemCallError
        nil
      end

      def self.save_via(store, snapshot, statuses, sources = {}, digests = {})
        params = begin
          store.method(:save).parameters
        rescue NameError
          nil
        end
        accepts_statuses = params.nil? || params.any? do |kind, name|
          kind == :keyrest || ([:key, :keyreq].include?(kind) && name == :statuses)
        end
        if accepts_statuses
          accepts_sources = params.nil? || params.any? do |kind, name|
            kind == :keyrest || ([:key, :keyreq].include?(kind) && name == :sources)
          end
          accepts_digests = params.nil? || params.any? do |kind, name|
            kind == :keyrest || ([:key, :keyreq].include?(kind) && name == :digests)
          end
          if accepts_sources
            return store.save(snapshot, statuses: statuses, sources: sources, digests: digests) if accepts_digests

            return store.save(snapshot, statuses: statuses, sources: sources)
          end
          return store.save(snapshot, statuses: statuses, digests: digests) if accepts_digests

          return store.save(snapshot, statuses: statuses)
        end

        non_ok = statuses.count { |_, status| status != :ok }
        Rubik::Log.warn(:ast, "#{store.class}#save cannot carry extraction statuses; #{non_ok} file(s) will reload as :ok") if non_ok.positive?
        store.save(snapshot)
      end

      def load
        load_with_statuses[0]
      end

      # Same entries as #load, paired with the persisted per-file extraction
      # status keyed by the same expanded paths (issue #147 across the cache
      # boundary: a cache-loaded file must not report "never attempted").
      # A rel_path read back from cache JSON is untrusted: confine it under
      # @root_dir so a tampered ".." or absolute entry cannot make the loader
      # stat/hash (and key symbols by) a file outside the project root.
      # Confinement resolves both sides: symlinked roots stay usable,
      # symlinked escapes fail closed (issue #1005).
      # `resolved_root` lets a bulk caller resolve @root_dir once instead of
      # paying a realpath walk per entry (see #resolve_root).
      def confined_path(rel_path, resolved_root = resolve_root)
        full = File.expand_path(rel_path, @root_dir)
        prefix = @root_dir.end_with?(File::SEPARATOR) ? @root_dir : "#{@root_dir}#{File::SEPARATOR}"
        return nil unless full == @root_dir || full.start_with?(prefix)
        return nil unless resolved_root

        # Same both-sides resolution as Platform.resolved_path_under?, with
        # the parent side supplied by the caller.
        resolved = Rubik::Platform.resolved_path(full, strict: true)
        resolved && Rubik::Platform.path_under?(resolved, resolved_root) ? full : nil
      rescue ArgumentError, TypeError
        nil
      end

      # nil when the root cannot be resolved; every entry then fails closed.
      def resolve_root
        Rubik::Platform.resolved_path(@root_dir, strict: true)
      end

      def load_with_statuses
        target_path = cache_path
        return [{}, {}, {}, {}] unless File.exist?(target_path)

        content = File.read(target_path)
        data = JSON.parse(content)
        return [{}, {}, {}, {}] unless data.is_a?(Hash) && data["version"] == SCHEMA_VERSION && data["files"].is_a?(Hash)

        # A cache written by a different extractor configuration must not be
        # trusted. Legacy entries have no fingerprint and stay loadable.
        fingerprint = data["fingerprint"]
        if fingerprint
          needs_ts = self.class.entries_use_tree_sitter?(data["files"])
          expected = self.class.extractor_fingerprint(include_tree_sitter: needs_ts)
          return [{}, {}, {}, {}] unless self.class.fingerprint_matches?(fingerprint, expected, include_tree_sitter: needs_ts)
        end

        result = {}
        statuses = {}
        sources = {}
        digests = {}
        rejected = 0
        resolved_root = resolve_root
        data["files"].each do |rel_path, cached_info|
          full_path = confined_path(rel_path, resolved_root)
          unless full_path
            rejected += 1
            next
          end
          next unless source_matches_entry?(full_path, cached_info)

          symbols_raw = cached_info["symbols"] || []
          symbols = symbols_raw.map do |s|
            line_start = s["line_start"] || (s["line_range"] && s["line_range"][0]) || 1
            line_end = s["line_end"] || (s["line_range"] && s["line_range"][1]) || line_start
            Symbol.new(
              name: s["name"],
              kind: (s["kind"] || :function).to_sym,
              file: full_path,
              line_start: line_start,
              line_end: line_end,
              signature: s["signature"],
              calls: s["calls"] || [],
              body: s["body"],
              docstring: s["docstring"]
            )
          end
          result[full_path] = symbols
          raw_status = cached_info["status"]
          # Entries predating the field had exactly one possible status;
          # anything else unreadable is corrupt data, not a status — warn
          # and fall back instead of materializing an arbitrary symbol that
          # the symbols tool would report and save_to_cache would honor.
          statuses[full_path] = if raw_status.nil?
                                  :ok
                                else
                                  status = raw_status.is_a?(String) ? raw_status.to_sym : nil
                                  unless ExtractionResult::STATUSES.include?(status)
                                    Rubik::Log.warn(:ast, "unknown cached extraction status #{raw_status.inspect} for #{rel_path}; treating as ok")
                                    status = :ok
                                  end
                                  status
                                end
          raw_source = cached_info["source"]
          sources[full_path] = raw_source.is_a?(String) ? raw_source.to_sym : :unknown
          raw_digest = cached_info["digest"] || cached_info[:digest]
          digests[full_path] = raw_digest if raw_digest
        end
        Rubik::Log.warn(:ast, "cache load rejected #{rejected} path-confinement violation(s)") if rejected.positive?

        [result, statuses, sources, digests]
      rescue JSON::ParserError, SystemCallError, TypeError, NoMethodError
        # Corrupt-but-valid JSON shapes raise TypeError/NoMethodError inside
        # the entry loop; SystemCallError covers an unreadable or anomalous
        # cache path. All mean "cache unusable" → rebuild from scratch.
        [{}, {}, {}, {}]
      end

      def valid_entry?(file_path, cached_info)
        return false unless cached_info.is_a?(Hash)

        full_path = confined_path(file_path)
        return false unless full_path

        source_matches_entry?(full_path, cached_info)
      end
      alias valid_cache_entry? valid_entry?

      # Freshness of an already-confined path: size, mtime, and digest must
      # still match the cached entry.
      def source_matches_entry?(full_path, cached_info)
        return false unless cached_info.is_a?(Hash)
        return false unless File.exist?(full_path) && File.file?(full_path)

        stat = File.stat(full_path)
        cached_size = (cached_info["size"] || cached_info[:size]).to_i
        return false unless stat.size == cached_size

        cached_mtime_f = cached_info["mtime_f"]&.to_f
        cached_mtime = (cached_info["mtime"] || cached_info[:mtime]).to_i

        mtime_matches = if cached_mtime_f
                          (stat.mtime.to_f - cached_mtime_f).abs < 0.0001
                        else
                          stat.mtime.to_i == cached_mtime
                        end

        return false unless mtime_matches

        cached_digest = cached_info["digest"] || cached_info[:digest]
        return false unless cached_digest

        # Same text-mode view the writer hashed (see hash_file): hashing raw
        # bytes here would invalidate every entry under Windows newline
        # translation.
        current_digest = hash_file(full_path)
        return false unless current_digest == cached_digest

        true
      rescue SystemCallError, NoMethodError, ArgumentError
        # ArgumentError: a NUL-byte rel_path from a corrupt cache entry is
        # one invalid entry, not a reason to rebuild the whole cache.
        false
      end

      def clear!
        target_path = cache_path
        FileUtils.rm_f(target_path)
        true
      rescue SystemCallError
        false
      end
    end
  end
end
