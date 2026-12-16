# frozen_string_literal: true

require_relative "../../security/guard" unless defined?(Rubik::Security::Guard)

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
        def verify_command_safety!(cmd, shell: nil)
          guard.verify_command_safety!(cmd, shell: shell)
          true
        end

        # Assemble the driver result with output hygiene applied uniformly:
        # stdout/stderr are redacted and `output` is recomputed from the
        # redacted parts, so a credential a command prints can never reach
        # model-visible output through any driver. Every driver funnels its
        # result through this one home.
        # NOTE: integrity hygiene, NOT a secret-confinement boundary.
        def finalize_result(res, driver: name, stderr: nil, extra: {})
          require_relative "../../security/redactor" unless defined?(Rubik::Security::Redactor)
          stdout = Rubik::Security::Redactor.redact(res[:stdout])
          stderr = Rubik::Security::Redactor.redact(stderr || res[:stderr])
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

        # Issue #591/#1007: bind-mount configured allowed dirs. Only the
        # intended working tree (options[:chdir] — the Runner's root_dir) is
        # writable; other allowed roots are read-only unless the caller has
        # explicitly granted write access (options[:writable_dirs], e.g. the
        # operator-sanctioned scratch area). Mirrors BubblewrapDriver's
        # --bind/--ro-bind split. A legacy caller that supplies allowed_dirs
        # without chdir keeps the historical rw behaviour (no silent
        # tightening of a standalone driver contract).
        #
        # ProcessDriver runs on the host without container mounts, so this
        # helper is consumed only by the container drivers.
        def allowed_dir_mounts
          writable = writable_dirs
          legacy = @options[:chdir].nil?

          Array(@options[:allowed_dirs]).filter_map do |dir|
            expanded = File.expand_path(dir.to_s)
            next unless File.directory?(expanded)

            writable_here = legacy || writable.any? do |w|
              expanded == w || expanded.start_with?("#{w}/", "#{w}\\")
            end
            mode = writable_here ? "rw" : "ro"
            ["-v", "#{expanded}:#{expanded}:#{mode}"]
          end.flatten
        end

        def writable_dirs
          explicit = Array(@options[:writable_dirs]).map { |dir| File.expand_path(dir.to_s) }
          # The chdir root is the intended writable working tree. Expand it
          # from the process cwd only when the caller supplied it.
          root = @options[:chdir]
          explicit << File.expand_path(root.to_s) unless root.nil?
          explicit.uniq
        end
      end
    end
  end
end
