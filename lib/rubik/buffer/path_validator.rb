# frozen_string_literal: true

require_relative "../platform"

module Rubik
  module Buffer
    module PathValidator
      # Regex for "simple filenames" — alphanumeric, hyphens, underscores only.
      # Covers Gemfile, Dockerfile, LICENSE, README, Makefile, CHANGELOG, TODO,
      # Vagrantfile, Procfile, and similar convention filenames without extensions.
      SIMPLE_FILENAME_RE = /\A[a-zA-Z][a-zA-Z0-9_-]*\z/

      # Characters that are never valid in a file path — typically indicate LLM
      # code fragment leakage (trailing comma from argument lists, leading ?
      # from Ruby symbol syntax, shell wildcards, etc.).
      INVALID_PATH_CHARS = [",", "?", "*", '"', "<", ">", "|", "\0"].freeze

      class << self
        # SECURITY CONTRACT (issue #1011): +valid?+ is ONLY a lexical SHAPE
        # gate for model-supplied paths. It deliberately accepts ".."-bearing
        # and drive-prefixed paths (e.g. "../secret.rb", "C:/tmp/x.rb") as
        # well as absolute paths — a true path can legitimately have those
        # shapes. It is NOT an authorization or containment check and
        # MUST NOT be used to decide whether a path may be written or read.
        # Use +contained_relative?+ for the lexical workspace-relative gate,
        # +contained_under_roots?+ / Buffer::Manager for write authorization
        # (they resolve symlinks). Boundary behavior is pinned in
        # test/unit/test_write_file_path_validation.rb.
        #
        # Narrow garbage-path filter, NOT a containment check: it rejects LLM
        # code-fragment leakage, but deliberately accepts absolute paths so
        # configured external dirs can be written. Containment lives in
        # BufferManager#sanitize_path and the apply-time recheck; write tools
        # delegate there rather than re-implementing a shape gate (issue #721).
        #
        # A path passes this filter if it:
        #   1. Is non-nil and non-blank
        #   2. Contains no invalid characters (see INVALID_PATH_CHARS)
        #   3. Matches at least one positive pattern:
        #      a. A "simple filename" (alphanumeric + hyphens/underscores only)
        #      b. Contains a dot followed by at least one character (extension)
        #      c. Contains a path separator (/ or \)
        #
        # @param path [String, nil] the path to validate
        # @return [Boolean] true if the path is valid
        def valid?(path)
          return false if path.nil? || path.to_s.strip.empty?

          cleaned = path.to_s.strip

          # 1. NEGATIVE CHECK: Reject paths with invalid characters.
          #    Runs BEFORE positive checks — catches LLM code fragment leakage
          #    (trailing comma, leading question mark, etc.).
          return false if contains_invalid_chars?(cleaned)

          # 2. Simple filename (alphanumeric + hyphens/underscores, no extension)
          return true if SIMPLE_FILENAME_RE.match?(cleaned)

          # 3. Valid file extension — contains a dot with at least 1 char after
          return true if cleaned.include?(".") && !cleaned.end_with?(".")

          # 4. Contains a path separator
          return true if cleaned.include?("/") || cleaned.include?("\\")

          # 5. No condition matched — garbage
          false
        end

        # Shape gate for model-supplied paths that must stay workspace-relative:
        # no drive prefix, no "~" and no ".." segment. Kept for callers that
        # need a lexical shape check (e.g. grep/list filters). The write tools
        # deliberately do NOT use this gate — they delegate to the Buffer
        # Manager so an authorized absolute path (additional root or allowed
        # external dir) is writable and one containment contract governs both
        # writes and diagnostics (issue #721).
        def contained_relative?(path)
          cleaned = path.to_s.strip
          return false unless valid?(cleaned)
          return false if cleaned.start_with?("/", "\\", "~")
          return false if cleaned.match?(%r{\A[a-zA-Z]:[\\/]})

          !cleaned.split(%r{[/\\]}, -1).include?("..")
        end

        # Root-returning form of the shared containment predicate (issue
        # #730). Returns the first root that contains +path+ — expanded, so
        # callers can key off it — or nil when the path escapes every root.
        # Buffer::Manager uses this to classify a path as :root / :external
        # without carrying a second copy of the boundary logic.
        def containing_root(path, roots)
          expanded = Rubik::Platform.expand_path(path.to_s)
          Array(roots).compact.each do |root|
            expanded_root = Rubik::Platform.expand_path(root.to_s)
            drive_shaped = windows_shaped_path?(expanded) || windows_shaped_path?(expanded_root)
            contained = if drive_shaped && !Rubik::Platform.windows?
                          # A drive-rooted path can reach a POSIX host (LSP
                          # payloads, fixtures, mounted drives). Its
                          # containment is lexical and case-insensitive —
                          # resolving it against the POSIX cwd would inspect
                          # the wrong tree (same rule as Platform#normalize_path).
                          # On Windows the drive path is native, so it must
                          # still take the symlink-aware branch.
                          lexical_path_under?(expanded, expanded_root)
                        else
                          Rubik::Platform.resolved_path_under?(expanded, expanded_root)
                        end
            return expanded_root if contained
          end
          nil
        end

        # THE containment predicate shared by write authorization (via
        # Buffer::Manager) and diagnostic ingestion (issue #721). Resolves
        # symlinks on both sides through Platform.resolved_path_under?, so a
        # link cannot redirect a path outside every authorized root. An empty
        # root list authorizes nothing (fail closed).
        def contained_under_roots?(path, roots)
          !containing_root(path, roots).nil?
        end

        private

        def contains_invalid_chars?(cleaned)
          cleaned.chars.any? { |c| INVALID_PATH_CHARS.include?(c) }
        end

        def windows_shaped_path?(path)
          path.to_s.match?(%r{\A[a-zA-Z]:[\\/]})
        end

        def lexical_path_under?(child, parent)
          norm_child = normalize_lexical_segments(child)
          norm_parent = normalize_lexical_segments(parent)
          norm_child == norm_parent || norm_child.start_with?("#{norm_parent}/")
        end

        # Collapse "." and ".." before comparing: Platform.expand_path is a
        # no-op for drive-shaped paths on POSIX, so "C:/root/../secret.rb"
        # would otherwise pass as a child of "C:/root" (issue #721).
        def normalize_lexical_segments(path)
          normalized = path.to_s.tr("\\", "/")
          prefix = normalized[/\A[a-zA-Z]:/]&.downcase
          segments = []
          normalized.split("/").each do |segment|
            case segment
            when "", "." then next
            when ".." then segments.pop
            else segments << segment.downcase
            end
          end
          [prefix, *segments].compact.join("/")
        end
      end
    end
  end
end
