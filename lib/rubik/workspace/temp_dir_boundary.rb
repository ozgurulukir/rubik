# frozen_string_literal: true

require "tmpdir"
require_relative "../log"
require_relative "../platform"
require_relative "../security/errors"
require_relative "../storage/layout"

module Rubik
  module Workspace
    # Default OS temp-dir read-write boundary: seeds the platform temp directory
    # (Dir.tmpdir, plus /tmp on macOS when distinct) into BOTH path guardrails —
    # Buffer::Manager (edit tools, read-write) and Sandbox::Runner (shell chdir
    # & container binds) — so agent scratch files, git worktrees, and build
    # artifacts work without a manual `!allow-dir` grant.
    #
    # Controlled by the operator-only boolean `workspace.allow_temp_dir`
    # (default: true). All other security measures remain active: critical-path
    # write blocks (.env, .git, keys), symlink-escape containment, command
    # classification, and dangerous-root validation (tampered TMPDIR=/ or $HOME
    # fails closed and is never seeded).
    #
    # Test isolation (RUBIK_TEST=1): disabled by default in the test suite so
    # containment tests that allocate both @root and @outside via Dir.mktmpdir
    # keep strict isolation. Opt in via RUBIK_ALLOW_TEMP_DIR_FORCE=1, clearing
    # RUBIK_TEST, or passing `force: true` (or toggling live via ConfigWiring).
    module TempDirBoundary
      module_function

      # Whether the OS temp dir should be seeded at boot for +config+.
      def enabled?(config, force: false)
        return false if test_isolation_disabled?(force: force)

        parse_boolean(Rubik::Storage::Layout.config_get(config, "workspace.allow_temp_dir", true))
      end

      # Returns validated, deduplicated absolute OS temp directory paths safe to
      # seed on the current platform (Linux, macOS, Windows).
      def paths(guard: nil)
        candidates = [Rubik::Platform.tmp_dir]
        # On macOS, Dir.tmpdir points to $TMPDIR (/var/folders/.../T) while
        # tools and scripts also target /tmp (/private/tmp).
        candidates << "/tmp" if Rubik::Platform.macos? && File.directory?("/tmp")

        seen_resolved = []
        candidates.each_with_object([]) do |raw, acc|
          next if raw.nil? || raw.to_s.strip.empty?

          expanded = begin
            File.expand_path(raw.to_s)
          rescue ArgumentError => e
            Rubik::Log.warn(:workspace, "[TEMP_DIR] Refusing to seed malformed OS temp dir: #{e.message}")
            next
          end
          next unless File.directory?(expanded)
          next unless safe_temp_root?(expanded, guard: guard)

          resolved = Rubik::Platform.resolved_path(expanded, strict: true)
          next if resolved.nil?
          next if seen_resolved.any? { |s| Rubik::Platform.path_equal?(s, resolved) }

          seen_resolved << resolved
          acc << expanded
        end
      end

      # Seed OS temp dir(s) onto both guardrails (read-write) and pair the
      # grants with an Ω inverse on +context+ (AGENTS.md §1A). Disposing the
      # context revokes only the grants added here — it NEVER deletes the OS
      # temp directory itself.
      def attach(config:, buffer:, runner:, guard: nil, context: nil, force: false)
        return [] unless enabled?(config, force: force)

        dirs = paths(guard: guard)
        return [] if dirs.empty?

        added_buffer = []
        added_runner = []

        dirs.each do |dir|
          existing_buffer = buffer.respond_to?(:allowed_external_dirs) ? buffer.allowed_external_dirs : []
          if buffer.respond_to?(:add_allowed_dir) && !already_allowed?(existing_buffer, dir)
            buffer.add_allowed_dir(dir, rw: true)
            added_buffer << dir
          end

          existing_runner = runner.respond_to?(:allowed_external_dirs) ? runner.allowed_external_dirs : []
          if runner.respond_to?(:add_allowed_dir) && !already_allowed?(existing_runner, dir)
            runner.add_allowed_dir(dir, rw: true)
            added_runner << dir
          end
        end

        runner.reconfigure! if added_runner.any? && runner.respond_to?(:reconfigure!)

        context&.on_dispose do
          added_buffer.each { |d| buffer.remove_allowed_dir(d) if buffer.respond_to?(:remove_allowed_dir) }
          added_runner.each { |d| runner.remove_allowed_dir(d) if runner.respond_to?(:remove_allowed_dir) }
          runner.reconfigure! if added_runner.any? && runner.respond_to?(:reconfigure!)
        end

        dirs
      end

      # Live-reconfiguration hook (REPL::ConfigWiring): toggling
      # `workspace.allow_temp_dir` at runtime grants or revokes the OS temp dir
      # immediately without a restart, while preserving any explicit
      # `workspace.allowed_external_dirs` entries.
      def sync!(enabled:, config:, buffer:, runner:, guard: nil)
        active = parse_boolean(enabled)
        dirs = paths(guard: guard)
        return [] if dirs.empty?

        if active
          dirs.each do |dir|
            buffer.add_allowed_dir(dir, rw: true) if buffer.respond_to?(:add_allowed_dir)
            runner.add_allowed_dir(dir, rw: true) if runner.respond_to?(:add_allowed_dir)
          end
          runner.reconfigure! if runner.respond_to?(:reconfigure!)
          dirs
        else
          root_dir = buffer&.root_dir || runner&.root_dir || Dir.pwd
          configured = Array(Rubik::Storage::Layout.config_get(config, "workspace.allowed_external_dirs", [])).map do |d|
            File.expand_path(d.to_s, root_dir)
          end
          dirs.each do |dir|
            next if already_allowed?(configured, dir)

            buffer.remove_allowed_dir(dir) if buffer.respond_to?(:remove_allowed_dir)
            runner.remove_allowed_dir(dir) if runner.respond_to?(:remove_allowed_dir)
          end
          runner.reconfigure! if runner.respond_to?(:reconfigure!)
          []
        end
      end

      # True when +path+ matches an active seeded OS temp dir. Used by
      # ConfigWiring so editing `workspace.allowed_external_dirs` does not
      # accidentally revoke the active temp-dir boundary.
      def seeded_dir?(path, config:, guard: nil, force: false)
        return false unless enabled?(config, force: force)

        paths(guard: guard).any? { |dir| Rubik::Platform.path_equal?(dir, path) }
      end

      def test_isolation_disabled?(force: false)
        return false if force

        ENV.fetch("RUBIK_TEST", nil) == "1" && ENV.fetch("RUBIK_ALLOW_TEMP_DIR_FORCE", nil) != "1"
      end

      def parse_boolean(val)
        return true if val == true || val.to_s.strip.downcase == "true"
        return false if val == false || val.to_s.strip.downcase == "false"

        Rubik::Log.warn(:workspace, "[TEMP_DIR] workspace.allow_temp_dir must be a boolean " \
                                    "(got #{val.inspect}); failing closed (false)")
        false
      end

      def safe_temp_root?(expanded, guard:)
        if guard.respond_to?(:verify_root_safety!)
          guard.verify_root_safety!(expanded)
        else
          normalized = Rubik::Platform.normalize_path(expanded)
          dangerous = Rubik::Platform.dangerous_system_roots.include?(normalized) ||
                      Rubik::Platform.drive_root?(expanded) ||
                      Rubik::Platform.path_equal?(expanded, Rubik::Platform.home_dir)
          if dangerous
            Rubik::Log.warn(:workspace, "[TEMP_DIR] Refusing to seed unsafe OS temp dir: #{expanded}")
            return false
          end
        end
        true
      rescue Rubik::Security::BlockedWriteError => e
        Rubik::Log.warn(:workspace, "[TEMP_DIR] Refusing to seed unsafe OS temp dir '#{expanded}': #{e.message}")
        false
      end

      def already_allowed?(list, dir)
        Array(list).any? { |entry| Rubik::Platform.path_equal?(entry, dir) }
      end
    end
  end
end
