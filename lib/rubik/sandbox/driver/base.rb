# frozen_string_literal: true

require_relative "../../errors"
require_relative "../../security/guard" unless defined?(Rubik::Security::Guard)
require_relative "../../platform"

module Rubik
  module Sandbox
    module Driver
      class Base
        CONTAINER_HARDENING_FLAGS = [
          "--read-only",
          "--cap-drop", "ALL",
          "--security-opt", "no-new-privileges",
          "--tmpfs", "/tmp:rw,noexec,nosuid"
        ].freeze

        attr_reader :options

        def initialize(options = {})
          @options = options || {}
        end

        # Returns the short driver name derived from the class name.
        #
        # @return [String] the driver name (e.g. "docker" for DockerDriver)
        def name
          self.class.name.split("::").last.sub("Driver", "").downcase
        end

        def available?
          raise NotImplementedError
        end

        # Whether this driver can enforce memory/CPU ceilings. The Runner only
        # forwards `memory_limit_mb:` / `cpus:` to drivers that answer true;
        # a driver that cannot enforce them must not accept-and-ignore the
        # limits (issue #742). bwrap has no cgroup-limit flags, and the
        # process driver runs directly on the host.
        def supports_resource_limits?
          false
        end

        def run(cmd, timeout: 15, chdir: Dir.pwd, allow_network: false, verified: false)
          raise NotImplementedError
        end

        private

        # Security guard gating spawns (issue #591). The Runner injects the
        # shared session guard via driver_opts (options[:guard]) so operator
        # policy — the live command allowlist above all — applies to every
        # driver; the lazy local fallback (silent audit, zero policy) serves
        # only standalone / test-constructed drivers. Every driver re-verifies
        # the raw command through this shared helper before spawning.
        def guard
          @options[:guard] || (@guard ||= Rubik::Security::Guard.new(audit_log_path: nil))
        end

        # Re-run the security guard's classification before spawning. Blocks
        # a command the operator policy / catastrophic fallback regex rejects.
        def verify_command_safety!(cmd, shell: nil, chdir: nil)
          guard.verify_command_safety!(cmd, shell: shell, chdir: chdir)
          true
        end

        # Assemble the driver result with output hygiene applied uniformly:
        # stdout/stderr are redacted and `output` is recomputed from the
        # redacted parts, so a credential a command prints can never reach
        # model-visible output through any driver. Every driver funnels its
        # result through this one home.
        # NOTE: integrity hygiene, NOT a secret-confinement boundary.
        def finalize_result(res, driver: name, stderr: nil, extra: {})
          require_relative "../../redactor" unless defined?(Rubik::Redactor)
          stdout = Rubik::Redactor.redact(res[:stdout])
          stderr = Rubik::Redactor.redact(stderr || res[:stderr])
          {
            ok: res[:ok],
            exit_code: res[:exit_code],
            # Explicit timeout flag plumbed to the tool layer (#597-3).
            timed_out: res[:timed_out] == true,
            stdout: stdout,
            stderr: stderr,
            output: [stdout, stderr].reject(&:empty?).join("\n"),
            duration: res[:duration],
            driver: driver,
            **extra
          }
        end

        # Bind allowed dirs; only explicitly granted roots are writable.
        # Legacy callers without chdir or writable_dirs keep rw mounts by contract.
        def allowed_dir_mounts
          writable = writable_dirs
          legacy = @options[:chdir].nil? && @options[:writable_dirs].nil?

          Array(@options[:allowed_dirs]).filter_map do |dir|
            expanded = File.expand_path(dir.to_s)
            next unless File.directory?(expanded)

            mode = legacy || writable_mount?(expanded, writable) ? "rw" : "ro"
            ["-v", bind_mount_spec(expanded, expanded, mode)]
          end.flatten
        end

        # Docker/Podman `-v host:container:mode` splits on `:`. Fail closed
        # before spawning if a host or container path contains `:` (allowing
        # only a leading Windows drive prefix like `C:/...` on Windows).
        def validate_bind_mount_path!(path)
          path_str = path.to_s
          rest = Rubik::Platform.windows? ? path_str.sub(%r{\A[A-Za-z]:(?=[\\/])}, "") : path_str
          return path_str unless rest.include?(":")

          raise Rubik::Error, "Cannot mount path containing ':' in #{name} sandbox: #{path_str}"
        end

        def bind_mount_spec(host_path, container_path, mode)
          "#{validate_bind_mount_path!(host_path)}:#{validate_bind_mount_path!(container_path)}:#{mode}"
        end

        # Only explicitly granted writable roots are writable; chdir alone
        # never escalates a read-only grant to rw (issue #1129).
        def writable_dirs
          Array(@options[:writable_dirs]).map { |dir| File.expand_path(dir.to_s) }.uniq
        end

        # One mount-mode decision for every driver, case- and separator-aware.
        def writable_mount?(dir, writable_dirs)
          writable_dirs.any? do |root|
            Rubik::Platform.path_equal?(dir, root) || Rubik::Platform.path_under?(dir, root)
          end
        end

        # Mount mode for the workspace/chdir directory.
        def workspace_mount_mode(workspace, writable = writable_dirs)
          writable_mount?(workspace, writable) ? "rw" : "ro"
        end
      end
    end
  end
end
