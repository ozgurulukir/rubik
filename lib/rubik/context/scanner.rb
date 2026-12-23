# frozen_string_literal: true

require "digest"
require "pathname"
require_relative "../platform"
require_relative "git_lister"
require_relative "ignore_rules"

module Rubik
  module Context
    class Scanner
      # Index language tags. Deliberately diverges from
      # LSP::Manager::EXTENSION_MAP (which maps to LSP server ids, e.g.
      # .cpp -> "c"); the two tables serve different consumers — keep
      # them separate.
      EXTENSION_MAP = {
        ".rb" => "ruby",
        ".py" => "python",
        ".go" => "go",
        ".rs" => "rust",
        ".c" => "c",
        ".h" => "c",
        ".cpp" => "cpp",
        ".hpp" => "cpp",
        ".cc" => "cpp",
        ".zig" => "zig",
        ".js" => "javascript",
        ".jsx" => "javascript",
        ".ts" => "typescript",
        ".tsx" => "typescript",
        ".html" => "html",
        ".htm" => "html",
        ".css" => "css",
        ".json" => "json",
        ".yaml" => "yaml",
        ".yml" => "yaml",
        ".md" => "markdown",
        ".sh" => "shell",
        ".java" => "java",
        ".kt" => "kotlin",
        ".swift" => "swift"
      }.freeze

      BUILD_SIGNATURES = {
        "Gemfile" => "ruby",
        "pyproject.toml" => "python",
        "go.mod" => "go",
        "Cargo.toml" => "rust",
        "Makefile" => "c",
        "build.zig" => "zig",
        "package.json" => "javascript"
      }.freeze
      BUILD_SIGNATURES_DOWNCASE = BUILD_SIGNATURES.transform_keys(&:downcase).freeze

      # The "is this path in scope?" dialect (default ignores, prunable
      # subtree patterns, hard-prune roots, glob->regex translation, the
      # include dialect and the reserved-root predicate) lives in
      # IgnoreRules; the Scanner is only a consumer of its predicates.
      # Legacy aliases: external consumers (native_search's rg flags, tests)
      # still read the tables off the Scanner.
      DEFAULT_IGNORES = IgnoreRules::DEFAULT_IGNORES
      HARD_PRUNE_ROOTS = IgnoreRules::HARD_PRUNE_ROOTS

      # Outcome of the most recent scan. A partial index served as ground
      # truth is worse than an honest flag: every rescue boundary that drops
      # data marks the report so Index can surface the truncation.
      ScanReport = Struct.new(:aborted, :reasons, keyword_init: true)

      attr_reader :root_dir, :additional_roots, :last_scan_report
      attr_accessor :custom_includes, :custom_excludes

      def initialize(root_dir: Dir.pwd, additional_roots: [], includes: [], excludes: [], native: nil)
        @root_dir = File.expand_path(root_dir)
        @additional_roots = (additional_roots || []).map { |r| File.expand_path(r.to_s, @root_dir) }.uniq
        @custom_includes = includes || []
        @custom_excludes = excludes || []
        @native = native
      end

      def additional_roots=(roots)
        @additional_roots = (roots || []).map { |r| File.expand_path(r.to_s, @root_dir) }.uniq
      end

      # Builds the file info index. Two listing strategies per root:
      # - `git ls-files` fast path (when enabled and git answers): C-speed
      #   walk + gitignore handling; entries still pass the Ruby ignore
      #   filters (DEFAULT_IGNORES may cover paths absent from the target
      #   repo's .gitignore) and are ordered exactly like the walker.
      # - the pruned recursive walker as fallback.
      # Pass a previous scan result (rel_path => info hash) to enable the
      # stat-dirty model: stat-clean entries reuse the previous hash (which
      # may itself be nil — content never hashed), only stat-changed files
      # are read and re-hashed. Cold entries start hash-less.
      def scan(previous = {})
        @last_scan_report = ScanReport.new(aborted: false, reasons: [])
        files = {}

        # 1. Scan primary root
        files.merge!(scan_root(@root_dir, ".", previous))

        # 2. Scan additional roots
        @additional_roots.each do |extra_root|
          next unless File.directory?(extra_root)

          files.merge!(scan_root(extra_root, relative_prefix(extra_root), previous))
        end

        files
      rescue StandardError => e
        Rubik::Log.warn(:context, "context scan aborted partway (#{e.class}: #{e.message}); returning partial index")
        mark_scan_aborted!("scan aborted partway: #{e.class}: #{e.message}")
        files || {}
      end

      def detect_languages(files_hash)
        languages = Set.new

        files_hash.each_value do |info|
          languages << info[:language] if info[:language]
        end

        BUILD_SIGNATURES.each do |build_file, lang|
          languages << lang if File.exist?(File.join(@root_dir, build_file))
          @additional_roots.each do |extra_root|
            languages << lang if File.exist?(File.join(extra_root, build_file))
          end
        end

        languages.to_a.sort
      end

      # Public single-file probe. Delegates to entry_for so the persisted
      # info (notably the microsecond mtime) stays unit-identical with scan
      # results — mixed units would make incremental_scan flag every
      # update_file-touched entry as modified. The probe always computes a
      # real content hash: its caller (Index#update_file) compares hashes to
      # decide reindexing, and a lazy nil would mask every change.
      def inspect_file(rel_path, full_path)
        entry_for(rel_path, full_path, {}, force_hash: true)
      end

      # Single-file probe used by Index#update_file. Callers may pass a path
      # relative to @root_dir OR an absolute path/key under an additional root
      # (e.g. `!context add /tmp/extra/foo.rb`). Resolve it against the scan
      # roots before applying ignore rules, so a primary-root pattern like
      # "tmp/**" never prunes a legitimate external-root file.
      def ignored_path?(rel_path)
        expanded = Rubik::Platform.expand_path(rel_path.to_s.tr("\\", "/"), @root_dir)
        # Most specific containing root wins, matching scan_root's per-root
        # rules (an additional root nested under @root_dir is scanned with its
        # own .gitignore, and its entries overwrite the primary walk).
        root = [@root_dir, *@additional_roots].select do |candidate|
          Rubik::Platform.path_under?(expanded, candidate)
        end.max_by(&:length)
        # Paths outside every scan root (e.g. allowed_external_dirs added via
        # `!context add`) are governed by the caller's containment check, not
        # by the primary root's ignore table.
        return false unless root

        rel = Pathname.new(expanded).relative_path_from(Pathname.new(root)).to_s.tr("\\", "/")
        rules = rules_for(root)
        parts = rel.split("/")
        dir_parts = parts[0...-1]
        return true if !dir_parts.empty? && ancestor_pruned?(dir_parts, rules)

        rules.ignore_file?(rel) || !rules.include_file?(rel)
      end

      private

      # Records one dropped-data event. The first few reasons suffice for
      # display; the log keeps the full detail.
      def mark_scan_aborted!(reason)
        @last_scan_report ||= ScanReport.new(aborted: false, reasons: [])
        @last_scan_report.aborted = true
        return if @last_scan_report.reasons.length >= 5

        @last_scan_report.reasons << reason.to_s[0, 160]
      end

      # Stat-dirty model (à la git): a previous entry whose size and mtime
      # (microsecond precision) both match is NEVER read from disk — its
      # content hash is reused verbatim, including when it is nil (content
      # never hashed). Only a stat change triggers a read + SHA-256, and a
      # cold entry (no previous) starts hash-less. force_hash: true computes
      # a real hash regardless (single-file probes that must detect content
      # changes). Residual race — a same-size, same-microsecond-mtime rewrite
      # between scans — is the deliberate tradeoff the git model makes.
      def entry_for(rel_path, full_path, previous, stat: nil, force_hash: false)
        stat ||= File.stat(full_path)
        ext = File.extname(full_path).downcase
        lang = EXTENSION_MAP[ext] || BUILD_SIGNATURES_DOWNCASE[File.basename(full_path).downcase]
        mtime_us = mtime_micros(stat)

        prev = previous.is_a?(Hash) ? previous[rel_path] : nil
        # Cold entry (no previous): content unknown — defer the read until a
        # future scan observes a stat change (git's stat-dirty model), so the
        # implicit else is nil.
        hash =
          if !force_hash && prev.is_a?(Hash) &&
             prev[:size] == stat.size && prev[:mtime] == mtime_us
            # Stat-clean: reuse verbatim — including a nil (never hashed).
            prev[:hash]
          elsif force_hash || prev.is_a?(Hash)
            # Stat-dirty (or a probe that must see content): hash eagerly.
            content = begin
              Rubik::Platform.read_text(full_path)
            rescue Errno::ENOENT, Errno::EACCES
              ""
            end
            Digest::SHA256.hexdigest(content)
          end

        entry = {
          size: stat.size,
          mtime: mtime_us,
          hash: hash,
          language: lang
        }
        # The walker lists symlinked FILES on purpose (see walk_dir); the
        # flag lets the grep native path know when its rg universe would
        # omit an indexed file and must fall back to the Ruby scan.
        entry[:symlink] = true if File.symlink?(full_path)
        entry
      end

      # PERF: integer math avoids Rational allocation from Time#to_r (~5x faster, zero allocation)
      def mtime_micros(stat)
        (stat.mtime.tv_sec * 1_000_000) + stat.mtime.tv_usec
      end

      def walk_dir(base_dir, rel_prefix, key_prefix, rules, previous)
        current = rel_prefix.empty? ? base_dir : "#{base_dir}/#{rel_prefix}"
        out = {}

        # Sorted like the historical recursive Dir.glob walk so that index
        # insertion order (and anything downstream relying on it, e.g.
        # workspace_xml entry_points listing) stays deterministic.
        entries = begin
          Dir.foreach(current).sort - [".", ".."]
        rescue SystemCallError => e
          Rubik::Log.warn(:context, "directory unreadable: #{current} (#{e.class}: #{e.message})")
          mark_scan_aborted!("directory unreadable: #{current}")
          []
        end

        entries.each do |entry|
          entry = entry.tr("\\", "/")
          rel = rel_prefix.empty? ? entry : "#{rel_prefix}/#{entry}"

          begin
            lst = File.lstat("#{base_dir}/#{rel}")
          rescue Errno::ENOENT
            next
          end

          if lst.directory? && !lst.symlink?
            next if prune_dir?(rel, rules)

            out.merge!(walk_dir(base_dir, rel, key_prefix, rules, previous))
          else
            # Symlinked FILES are still listed (File.stat follows the link),
            # matching the old Dir.glob behavior; only directory descent is
            # withheld — glob never followed dir symlinks either, and doing
            # so would allow root escapes and cyclic recursion.
            st = begin
              File.stat("#{base_dir}/#{rel}")
            rescue Errno::ENOENT, Errno::EACCES
              nil
            end
            next unless st&.file?
            next if rules.ignore_file?(rel)
            next unless rules.include_file?(rel)

            rel_key = key_prefix == "." ? rel : "#{key_prefix}/#{rel}"
            out[rel_key] = entry_for(rel_key, "#{base_dir}/#{rel}", previous, stat: st)
          end
        end

        out
      rescue StandardError => e
        Rubik::Log.warn(:context, "directory walk failed under #{base_dir} (#{e.class}: #{e.message}); keeping partial results")
        mark_scan_aborted!("directory walk failed under #{base_dir}: #{e.class}: #{e.message}")
        out
      end

      # The one directory-prune entry point the walker uses; split lives on
      # the Scanner side so IgnoreRules#prune_dir? takes plain components.
      def prune_dir?(rel, rules)
        rules.prune_dir?(rel.split("/"))
      end

      def ancestor_pruned?(dir_parts, rules)
        (1..dir_parts.length).any? { |len| rules.prune_dir?(dir_parts[0, len]) }
      end

      # One IgnoreRules value object per scan root: the root's .gitignore is
      # merged into the default/exclude tables and everything is compiled
      # once, up front.
      def rules_for(dir)
        IgnoreRules.build(dir: dir, custom_excludes: @custom_excludes, custom_includes: @custom_includes)
      end

      # Key prefix for files found under an additional root, mirroring the
      # historical layout: subtree roots get their path relative to the main
      # root; unrelated roots fall back to their absolute path.
      def relative_prefix(dir)
        Pathname.new(dir).relative_path_from(Pathname.new(@root_dir)).to_s.gsub("\\", "/")
      rescue ArgumentError
        dir.gsub("\\", "/")
      end

      # One recursive directory walk with EARLY SUBTREE PRUNING: instead of
      # enumerating ignored trees (.git/, node_modules/, vendor/ – thousands
      # of entries on real projects) only to reject each file afterwards,
      # descent into a matching subtree never happens (rules.prune_dir?).
      # `ignored?` semantics survive as rules.ignore_file? filtering every
      # file that IS visited. `prefix` is the key namespace for this root
      # ("." for the primary project root).
      def scan_root(base_dir, prefix, previous)
        rules = rules_for(base_dir)
        if git_listing? && @custom_includes.empty? && (listed = GitLister.files(base_dir))
          return index_listed(base_dir, prefix, listed, rules, previous)
        end

        walk_dir(base_dir, "", prefix, rules, previous)
      rescue StandardError => e
        Rubik::Log.warn(:context, "root scan failed for #{base_dir} (#{e.class}: #{e.message}); root omitted from index")
        mark_scan_aborted!("root scan failed for #{base_dir}: #{e.class}: #{e.message}")
        {}
      end

      # Fast path over a `git ls-files` listing. The listing is stat-filled,
      # re-filtered through the Ruby-side ignore rules (ls-files only knows
      # the repo's own gitignore: DEFAULT_IGNORES subtrees may be missing
      # from it, and tracked files ignore gitignore entirely), ordered
      # identically to walk_dir's depth-first-per-directory sort, and
      # ancestor-pruned with the same whole-subtree semantics as the walker
      # (rules.prune_dir?, memoized per ancestor directory below).
      # Residual drift the OTHER way: gitignore features the walker's crude
      # fnmatch translation lacks (negations, anchored patterns) can make the
      # fast path list fewer files.
      def index_listed(base_dir, key_prefix, rel_paths, rules, previous)
        out = {}
        # Verdict per ancestor directory, computed on first sight: walker
        # order keeps siblings adjacent, so each distinct directory's prune
        # status is evaluated once per scan instead of once per file per
        # depth. rules.prune_dir? is a pure function of the directory's
        # components, so the memo is exact.
        dir_verdicts = Hash.new { |h, dir| h[dir] = rules.prune_dir?(dir.split("/")) }

        order_like_walker(rel_paths).each do |rel|
          # PERF: zero-allocation ancestor check using string slicing instead of Array#split and Array#join
          ignored_dir = false
          idx = 0
          while (idx = rel.index("/", idx))
            if dir_verdicts[rel[0, idx]]
              ignored_dir = true
              break
            end
            idx += 1
          end
          next if ignored_dir
          next if rules.listed_file_ignored?(rel)
          next unless rules.include_file?(rel)

          full = "#{base_dir}/#{rel}"
          st = begin
            File.stat(full)
          rescue Errno::ENOENT, Errno::EACCES
            nil
          end
          next unless st&.file?

          rel_key = key_prefix == "." ? rel : "#{key_prefix}/#{rel}"
          out[rel_key] = entry_for(rel_key, full, previous, stat: st)
        end
        out
      rescue StandardError => e
        Rubik::Log.warn(:context, "git ls-files fast path failed for #{base_dir} (#{e.class}: #{e.message}); keeping partial index")
        mark_scan_aborted!("git ls-files fast path failed for #{base_dir}: #{e.class}: #{e.message}")
        out
      end

      def git_listing?
        GitLister.enabled?(@native)
      end

      # Sorts flat relative paths into the exact emission order of walk_dir:
      # every level name-sorts its entries and a directory descends in place,
      # so whole subtrees interleave positionally — which is precisely an
      # element-wise compare of the component arrays ("a/x" before "a.txt",
      # since "a" < "a.txt" at the first component; "lib/deep/core.rb" before
      # "lib/util.rb" via "deep" < "util").
      # PERF: replacing "/" with NUL byte ("\x00") is equivalent to array component
      # comparison because NUL (0x00) is strictly less than any valid path byte,
      # avoiding intermediate Array allocations per path (~8.4x faster, ~62.5% fewer allocations).
      # PERF: in-place sort_by! avoids array re-allocation
      def order_like_walker(paths)
        paths.sort_by! { |p| p.tr("/", "\x00") }
      end
    end
  end
end
