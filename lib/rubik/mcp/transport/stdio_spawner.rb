# frozen_string_literal: true

require "open3"
require "shellwords"
require_relative "../errors"
require_relative "../../log"
require_relative "../../platform"
require_relative "../../security/guard"

module Rubik
  module MCP
    module Transport
      # Handles command tokenization, guard/resolved-binary verification,
      # environment sanitization, Open3.popen3 spawning, and child-identity
      # snapshotting for MCP::Transport::Stdio.
      class StdioSpawner
        SpawnResult = Data.define(:stdin, :stdout, :stderr, :wait_thr, :child_identity)

        class << self
          # Config coercion for `inherit_env:`: only an explicit false
          # (boolean or the string/nil-safe "false") opts out; every other
          # value — including nil and unknown types — keeps the inheriting
          # default so hand-written config cannot accidentally widen the
          # credential hole or break the spawn.
          def coerce_inherit_env(value)
            ![false, "false"].include?(value)
          end
        end

        def initialize(command:, args:, env:, inherit_env:, root_dir:, guard:)
          @command = command
          @args = args
          @env = env
          @inherit_env = inherit_env
          @root_dir = root_dir
          @guard = guard
        end

        def spawn
          cmd_parts = build_cmd_parts
          bin = cmd_parts.first
          raise ConnectionError, "MCP command cannot be empty" if bin.nil? || bin.empty?

          verify_and_resolve!(cmd_parts, bin)

          # Match the LSP client's spawn hygiene: the host's bundler/Ruby
          # runtime variables are unset for the child, so an MCP server never
          # inherits a foreign BUNDLE_GEMFILE/RUBYOPT. Explicitly configured
          # env: entries merge on top and win.
          begin
            stdin, stdout, stderr, wait_thr = Open3.popen3(spawn_env, *cmd_parts, chdir: @root_dir)
          rescue SystemCallError => e
            raise ConnectionError, "Failed to spawn MCP process '#{bin}': #{e.message}"
          end

          SpawnResult.new(
            stdin: stdin,
            stdout: stdout,
            stderr: stderr,
            wait_thr: wait_thr,
            child_identity: capture_child_identity(wait_thr)
          )
        end

        # The guard consumes one shell string: shelljoin keeps it aligned
        # with the argv Open3.popen3 receives.
        def verify_spawn_argv!(cmd_parts)
          @guard.verify_command_safety!(Shellwords.shelljoin(cmd_parts), chdir: @root_dir)
        end

        # Executable name without a Windows extension (ruby.exe → ruby).
        def resolved_binary_name(path)
          name = File.basename(path)
          return name unless Rubik::Platform.windows?

          ext = File.extname(name)
          Rubik::Platform.pathext.include?(ext.downcase) ? name.delete_suffix(ext) : name
        end

        # The environment the child runs in: the host's bundler/Ruby runtime
        # variables are unset (Platform.sanitized_spawn_env — the same scrub
        # list the LSP client applies), then explicitly configured env:
        # entries merge on top and win.
        #
        # Credential policy: by default the child inherits the host env (minus
        # the scrub list) because many MCP servers legitimately need operator
        # credentials (GITHUB_TOKEN etc.). With `inherit_env: false` the child
        # still inherits the host env, but credential-shaped variables
        # (CREDENTIAL_ENV_PATTERN) are additionally unset — spawn override
        # semantics need an explicit nil to remove an inherited variable —
        # leaving the sanitized base plus ONLY the server's explicit env:
        # entries for anything credential-shaped. Explicit env: entries always
        # win in both modes. Credential stripping shares the Platform pattern
        # (single CREDENTIAL_ENV_PATTERN for every spawn path); default mode
        # deliberately leaves credential vars implicit to inherit.
        def spawn_env
          base = Rubik::Platform.sanitized_spawn_env
          unless @inherit_env
            ENV.each_key do |key|
              base[key] = nil if key.match?(Rubik::Platform::CREDENTIAL_ENV_PATTERN)
            end
          end
          base.merge(
            @env.transform_keys(&:to_s).transform_values(&:to_s)
          )
        end

        private

        def build_cmd_parts
          if @args.empty? && @command.is_a?(String)
            begin
              Shellwords.split(@command)
            rescue ArgumentError => e
              raise ConnectionError, "Invalid command syntax: #{e.message}"
            end
          else
            [@command.to_s] + @args
          end
        end

        # Red-Team Defense: Verify command safety against destructive operations.
        # Route the MCP spawn command through the same Guard#verify_command_safety!
        # call that RunCommandTool uses — fails closed on any dangerous/unmanaged
        # command. The classifier keys on the binary name and reads an absolute
        # path as a system-path argument, so a resolved binary that carries
        # another name passes the gate under that name (#1009).
        def verify_and_resolve!(cmd_parts, bin)
          verify_spawn_argv!(cmd_parts)
          resolved_bin = Rubik::Platform.which(bin)
          return unless resolved_bin

          cmd_parts[0] = resolved_bin
          spawned_name = resolved_binary_name(resolved_bin)
          verify_spawn_argv!([spawned_name, *cmd_parts[1..]]) unless spawned_name == bin
        rescue Rubik::Security::BlockedWriteError => e
          # No manual audit here: verify_command_safety! already logged
          # "blocked_command" with the TRUE classifier reason before raising
          # — a second hardcoded entry would double-log and mislabel it.
          raise ConnectionError, "Security blocked MCP process: #{e.message}"
        end

        # Snapshot the child's identity at spawn so teardown cannot signal a
        # recycled PID (the guard in Platform.kill_tree needs it).
        def capture_child_identity(wait_thr)
          Rubik::Platform.send(:process_identity, wait_thr.pid)
        rescue StandardError => e
          Rubik::Log.warn(:mcp, "child identity detection failed for pid #{wait_thr&.pid} " \
                                "(#{e.class}: #{e.message}); teardown loses the recycled-PID guard")
          nil
        end
      end
    end
  end
end
