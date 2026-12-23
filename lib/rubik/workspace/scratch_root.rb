# frozen_string_literal: true

require "fileutils"
require "securerandom"
require_relative "../platform"
require_relative "../storage/layout"
require_relative "temp_dir_boundary"

module Rubik
  module Workspace
    # Session scratch root (issue #805): ONE operator-configurable temporary
    # directory that BOTH path guardrails derive from, so `write_file` and
    # `run_command` can no longer disagree about the same path.
    #
    #   workspace.scratch_dir: nil (default) -> a per-session dir derived
    #     under the OS temp dir and created 0700 (disabled under RUBIK_TEST=1
    #     so the suite stays filesystem-clean; an explicit value always wins)
    #   "" (empty string) -> scratch disabled, nothing is created or granted
    #   "/path" -> that path is the scratch root (created if missing, 0700)
    #
    # The key is operator-only (config/deep_ops.rb): an agent cannot widen
    # its own sandbox. `prepare` runs once at composition-root boot and
    # `attach` registers the grant on both consumers — Buffer::Manager (edit
    # tools) and Sandbox::Runner (shell) — pairing the mkdir + grants with
    # ONE context inverse (AGENTS.md §1A): disposing the session removes the
    # registrations and deletes the directory, so scratch never leaks.
    module ScratchRoot
      module_function

      @created_mutex = Mutex.new
      @created_paths = Set.new

      # Resolve (and create) the session scratch root from the config.
      # Returns the absolute path, or nil when scratch is disabled or unsafe.
      def prepare(config:, root_dir: Dir.pwd)
        raw = Rubik::Storage::Layout.config_get(config, "workspace.scratch_dir", nil)
        path = case raw
               when nil, false then derived_disabled? ? nil : default_path
               when String
                 stripped = raw.strip
                 stripped.empty? ? nil : File.expand_path(stripped, root_dir)
               else
                 Rubik::Log.warn(:workspace, "[SCRATCH] workspace.scratch_dir must be nil, empty, or a path " \
                                             "(got #{raw.class}); scratch disabled")
                 nil
               end
        return nil unless path
        return nil unless safe_scratch_path?(path, root_dir)

        unless File.directory?(path)
          FileUtils.mkdir_p(path, mode: 0o700)
          record_created(path)
        end
        path
      end

      # Register the grant on both guardrails and pair it with its inverse at
      # the point of application. The context inverse (LIFO accumulator) runs
      # on session dispose: remove the grants, then delete the directory only
      # if this session created it.
      def attach(path:, buffer:, runner:, context:, created: nil)
        return unless path

        buffer&.add_allowed_dir(path, rw: true) if buffer.respond_to?(:add_allowed_dir)
        runner&.register_scratch_dir(path) if runner.respond_to?(:register_scratch_dir)
        context&.on_dispose do
          buffer&.remove_allowed_dir(path) if buffer.respond_to?(:remove_allowed_dir)
          runner&.remove_allowed_dir(path) if runner.respond_to?(:remove_allowed_dir)
          should_remove = created.nil? ? take_created?(path) : created
          FileUtils.rm_rf(path) if should_remove
        end
        path
      end

      # Reject dangerous system roots, home dir, drive roots, root_dir itself,
      # and any ancestor of root_dir so dispose can never wipe the workspace.
      def safe_scratch_path?(path, root_dir)
        return false unless TempDirBoundary.safe_temp_root?(path, guard: nil)

        resolved_path = Rubik::Platform.resolved_path(path, strict: true) || File.expand_path(path)
        resolved_root = Rubik::Platform.resolved_path(root_dir, strict: true) || File.expand_path(root_dir)
        if Rubik::Platform.path_equal?(resolved_path, resolved_root) ||
           Rubik::Platform.resolved_path_under?(resolved_root, resolved_path)
          Rubik::Log.warn(:workspace, "[SCRATCH] Refusing workspace.scratch_dir '#{path}' (matches or contains root_dir '#{root_dir}')")
          return false
        end

        true
      end

      def record_created(path)
        @created_mutex.synchronize { @created_paths << File.expand_path(path) }
      end

      def take_created?(path)
        @created_mutex.synchronize { !@created_paths.delete?(File.expand_path(path)).nil? }
      end

      # Unique per session/process: pid + random suffix keeps concurrent
      # sessions (and repeated boots in one process) from colliding.
      def default_path
        File.join(Dir.tmpdir, "rubik-scratch-#{Process.pid}-#{SecureRandom.hex(4)}")
      end

      # Test isolation (test_helper contract): the suite boots hundreds of
      # compositions, many never disposed — deriving a real dir per boot
      # would litter the OS temp dir. Explicit scratch_dir values still
      # apply, so tests can exercise the wiring deterministically.
      def derived_disabled?
        ENV.fetch("RUBIK_TEST", nil) == "1"
      end
    end
  end
end
