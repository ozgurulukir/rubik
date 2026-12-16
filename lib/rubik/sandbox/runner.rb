# frozen_string_literal: true

require_relative "../log"
require_relative "driver"
require_relative "driver/process"
require_relative "../security/errors"
require_relative "../platform"
require_relative "../storage/layout"

module Rubik
  module Sandbox
    class Runner
      attr_reader :root_dir, :driver, :host_driver, :allowed_external_dirs, :config, :guard, :context, :scratch_dir

      # Honest description of what sandboxing actually guarantees. The drivers
      # restrict writes/network and strip credential-shaped env vars, but they
      # are NOT a confidentiality boundary: bubblewrap still exposes the
      # workspace and any explicitly allowed read-only binds, and the process
      # driver runs on the host with only command-level guardrails.
      INTEGRITY_ONLY_NOTE = "integrity only, NOT a secret-confinement boundary " \
                            "(credential-shaped env vars are stripped; bwrap clears the sandbox env; " \
                            "allowed read-only binds can still expose host files)"

      def initialize(root_dir: Dir.pwd, allow_network: false, driver: nil, config: nil, allowed_external_dirs: [], guard: nil, context: nil)
        @root_dir = File.expand_path(root_dir)
        @config = config
        @context = context
        @scratch_dir = nil # set via register_scratch_dir (issue #805 composition wiring)
        @rw_allowed_dirs = []
        @preferred_driver = driver
        # Shared session guard (Composition provides it). Injected into every
        # driver_opts rebuild below so reconfigure! cycles never strand a
        # policy-less driver — the ProcessDriver consults it on cmd.exe
        # re-verification, where an empty-allowlist guard would silently
        # re-block commands the operator allowlisted.
        @guard = guard
        @allow_network = allow_network || Rubik::Storage::Layout.config_get(@config, "sandbox.allow_network", false) || false
        @allowed_external_dirs = (
          Array(allowed_external_dirs) +
          Array(Rubik::Storage::Layout.config_get(@config, "workspace.allowed_external_dirs", []))
        ).map { |d| File.expand_path(d.to_s, @root_dir) }.uniq
        # Baseline captured BEFORE the first reconfigure: entries from
        # construction arguments plus the config's current value. Dirs added
        # later via add_allowed_dir (runtime-only) survive reconfigurations.
        @baseline_allowed_dirs = @allowed_external_dirs.dup

        reconfigure!

        @cleanups = []
        if @config.respond_to?(:on_change)
          @cleanups << @config.on_change("sandbox") { reconfigure! }
          # Track explicit edits to the allow-list key itself. Once the user
          # has set this key at any scope, the config becomes authoritative:
          # reconfigure! recomputes config-sourced entries from scratch so
          # REMOVING a dir actually shrinks the live allow-list (the previous
          # union-based merge was monotonic and left stale dirs allowed).
          @cleanups << @config.on_change("workspace.allowed_external_dirs") do
            @allowed_dirs_config_touched = true
            reconfigure!
          end
          # Write grants are read from config when the drivers are built, so
          # an edit must rebuild them to reach the sandbox mounts.
          @cleanups << @config.on_change("workspace.rw_allowed_dirs") { rebuild_drivers! }
        end

        @context.on_dispose { dispose } if @context.respond_to?(:on_dispose)
      end

      # Unregisters accumulated configuration observers (AGENTS.md Ω Inverses).
      def dispose
        while (cleanup = @cleanups&.pop)
          begin
            cleanup.call
          rescue StandardError => e
            Rubik::Log.warn(:sandbox, "Sandbox::Runner cleanup failed: #{e.message}")
          end
        end
      end

      def sandbox_enabled?
        return true if @preferred_driver && !@preferred_driver.is_a?(String) && !@preferred_driver.is_a?(Symbol)
        return false if Rubik::Storage::Layout.config_get(@config, "sandbox.driver", nil).to_s.downcase.then { |d| ["process", "none"].include?(d) }
        return false if @preferred_driver.to_s.downcase.then { |d| ["process", "none"].include?(d) }

        val = Rubik::Storage::Layout.config_get(@config, "sandbox.enabled", false)
        val == true || val.to_s.downcase == "true"
      end

      def reconfigure!
        @allow_network = Rubik::Storage::Layout.config_get(@config, "sandbox.allow_network", @allow_network)
        if @config && @allowed_dirs_config_touched
          # Config authoritative (user has edited the key at some scope):
          # recompute config-sourced entries from scratch so REMOVING a dir
          # shrinks the live allow-list. Runtime-only additions made through
          # add_allowed_dir (absent from the baseline and the config) are
          # preserved; explicit remove_allowed_dir deletions stay deleted
          # because they are absent from both inputs.
          #
          # A malformed (non-Array) value must fail CLOSED: treating it as an
          # empty config list and warning, rather than silently keeping the
          # previously-merged union (which would leave stale dirs allowed).
          raw_allowed = Rubik::Storage::Layout.config_get(@config, "workspace.allowed_external_dirs", [])
          unless raw_allowed.is_a?(Array)
            Rubik::Log.warn(:sandbox, "[SANDBOX] workspace.allowed_external_dirs must be an Array (got #{raw_allowed.class}); " \
                                      "treating as empty — the config is authoritative, so stale dirs are revoked.")
            raw_allowed = []
          end
          baseline = @baseline_allowed_dirs || []
          config_allowed = raw_allowed.map { |d| File.expand_path(d.to_s, @root_dir) }
          runtime_added = (@allowed_external_dirs - baseline) - config_allowed
          @allowed_external_dirs = (config_allowed + runtime_added).uniq
        end
        # Key untouched: construction baseline + runtime mutations stand —
        # an unrelated sandbox key (enabled, timeout…, 15) must not wipe dirs.

        rebuild_drivers!
      end

      # Rebuild both drivers from the current grants. Config is read for the
      # driver options only: the allowed-dir lists are taken as they are, so
      # an explicit runtime removal cannot be undone by a config re-read.
      def rebuild_drivers!
        @sandbox_enabled = sandbox_enabled?
        if @sandbox_enabled && Rubik::Storage::Layout.config_get(@config, "workspace.allow_external_writes", false)
          Rubik::Log.warn_once(:sandbox_external_writes, :security,
                               "[SANDBOX] workspace.allow_external_writes governs edit tools only; " \
                               "grant sandbox write mounts via workspace.rw_allowed_dirs")
        end

        driver_opts = {
          image: @config&.fetch("sandbox.image", "rubik-sandbox:latest"),
          shell: Rubik::Storage::Layout.config_get(@config, "sandbox.shell", "auto"),
          allowed_dirs: allowed_paths,
          # Only the working tree and sanctioned roots are writable.
          chdir: @root_dir,
          writable_dirs: writable_allowed_paths,
          guard: @guard
        }

        @host_driver = Driver::ProcessDriver.new(driver_opts)

        @driver = if @preferred_driver && !@preferred_driver.is_a?(String) && !@preferred_driver.is_a?(Symbol)
                    @preferred_driver
                  elsif @sandbox_enabled
                    driver_to_use = @preferred_driver || Rubik::Storage::Layout.config_get(@config, "sandbox.driver", nil) || "auto"
                    Driver.best_available(driver_to_use, driver_opts)
                  end

        # Fail closed: a configured sandbox that cannot be satisfied must
        # never silently degrade to host execution (issue #672). The warning
        # is unconditional and the refusal is enforced in #run.
        @sandbox_requested_driver = @preferred_driver || Rubik::Storage::Layout.config_get(@config, "sandbox.driver", nil) || "auto"
        @sandbox_unavailable = @sandbox_enabled && @driver.nil?
        return unless @sandbox_unavailable

        Rubik::Log.warn(:security, "[SANDBOX] sandbox requested but unavailable (driver=#{@sandbox_requested_driver}); " \
                                   "refusing unsandboxed host execution")
      end

      def allowed_paths
        roots = [@root_dir]
        if @config
          extra_roots = Array(Rubik::Storage::Layout.config_get(@config, "workspace.additional_roots", [])).map { |r| File.expand_path(r.to_s, @root_dir) }
          roots.concat(extra_roots)
        end
        roots.concat(@allowed_external_dirs)
        roots.uniq
      end

      # Writable mount roots: the working tree plus explicitly granted dirs.
      # allow_external_writes governs edit tools only, never sandbox mounts.
      def writable_allowed_paths
        writable = [@root_dir]
        if @config
          explicit = Rubik::Storage::Layout.config_get(@config, "workspace.rw_allowed_dirs", nil)
          Array(explicit).each { |d| writable << File.expand_path(d.to_s, @root_dir) }
        end
        writable.concat(@rw_allowed_dirs)
        writable << @scratch_dir if @scratch_dir
        writable.uniq
      end

      # `rw: nil` keeps the dir's current write mode, as in Buffer::Manager; an
      # explicit flag is authoritative, so a read-only grant downgrades an
      # earlier writable one.
      def add_allowed_dir(path, rw: nil) # rubocop:disable Naming/MethodParameterName -- rw: bilinçli kisa kwarg
        expanded = File.expand_path(path.to_s, @root_dir)
        @allowed_external_dirs << expanded unless @allowed_external_dirs.include?(expanded)
        if rw
          @rw_allowed_dirs << expanded unless @rw_allowed_dirs.include?(expanded)
        elsif rw == false
          @rw_allowed_dirs.delete(expanded)
        end
        expanded
      end

      # Session scratch root (issue #805): grants the dir like any allowed
      # external dir AND remembers it so the per-run isolation note can name
      # the sanctioned writable area. Added AFTER construction, so it lands
      # in the runtime-added set and survives config-touched reconfigure!.
      def register_scratch_dir(path)
        expanded = add_allowed_dir(path, rw: true)
        @scratch_dir = expanded
        rebuild_drivers!
        expanded
      end

      # Revocation is absolute: the read mount and any write grant both end.
      def remove_allowed_dir(path)
        expanded = File.expand_path(path.to_s, @root_dir)
        @allowed_external_dirs.delete(expanded)
        @rw_allowed_dirs.delete(expanded)
        @scratch_dir = nil if @scratch_dir && Rubik::Platform.path_equal?(@scratch_dir, expanded)
        rebuild_drivers!
        expanded
      end

      def verify_chdir_safety!(chdir)
        expanded = File.expand_path(chdir.to_s, @root_dir)
        safe = allowed_paths.any? do |allowed|
          Rubik::Platform.resolved_path_under?(expanded, allowed)
        end

        unless safe
          raise Rubik::Security::BlockedWriteError.new(
            "Execution blocked: chdir directory '#{chdir}' (#{expanded}) is outside of allowed workspace roots and external dirs.",
            kind: :chdir_outside_root,
            path: expanded
          )
        end

        true
      end

      def allow_network?
        if @config
          cfg_val = Rubik::Storage::Layout.config_get(@config, "sandbox.allow_network", nil)
          return true if cfg_val == true || cfg_val.to_s.downcase == "true"
          return false if cfg_val == false || cfg_val.to_s.downcase == "false"

          unless cfg_val.nil?
            Rubik::Log.warn(:sandbox, "[SANDBOX] Unparseable sandbox.allow_network value '#{cfg_val}'; defaulting to fail-closed (false)")
            return false
          end
        end
        @allow_network == true || @allow_network.to_s.downcase == "true"
      end

      def allow_network
        allow_network?
      end

      # `verified:` means the caller already ran the shared command gate on
      # this exact string (RunCommandTool / `!sh`); drivers then skip their
      # defense-in-depth re-gate so one execution cannot prompt or audit
      # twice. Direct callers leave it false and keep the re-gate.
      def run(cmd, timeout: nil, chdir: @root_dir, verified: false)
        if @sandbox_unavailable
          raise Rubik::Security::BlockedWriteError.new(
            "Sandbox requested but unavailable (driver=#{@sandbox_requested_driver}); refusing to execute " \
            "unsandboxed on the host. Install a sandbox driver (bwrap/docker/podman) or explicitly opt out " \
            "with sandbox.enabled=false / sandbox.driver=process.",
            kind: :sandbox_unavailable
          )
        end

        chdir_path = File.expand_path(chdir.to_s, @root_dir)
        verify_chdir_safety!(chdir_path)

        parsed_timeout = timeout&.to_i
        effective_timeout = (parsed_timeout&.positive? ? parsed_timeout : nil) ||
                            Rubik::Storage::Layout.config_get(@config, "sandbox.timeout_seconds", 15).to_i
        effective_timeout = 15 if effective_timeout <= 0
        mem_limit = Rubik::Storage::Layout.config_get(@config, "sandbox.memory_limit_mb", 512)
        cpus = Rubik::Storage::Layout.config_get(@config, "sandbox.cpus", "1.0")

        active_driver = if sandbox_enabled? && @driver
                          @driver
                        else
                          @host_driver || Driver::ProcessDriver.new(shell: Rubik::Storage::Layout.config_get(@config, "sandbox.shell", "auto"),
                                                                    guard: @guard)
                        end

        res = active_driver.run(
          cmd,
          timeout: effective_timeout,
          chdir: chdir_path,
          allow_network: allow_network?,
          **resource_limit_args(active_driver, mem_limit, cpus),
          verified: verified
        )

        if res.is_a?(Hash)
          res = res.dup if res.frozen?
          # Session review B7: the per-run isolation line confused more than
          # it informed once operators settled their setup — `sandbox.isolation_note`
          # (default true, the historical behavior) can silence it.
          res[:isolation] = isolation_disclosure if disclose_isolation?
        end
        res
      end

      # Only drivers that actually enforce resource ceilings receive the
      # configured limits. A driver that cannot (bwrap, process) declares
      # supports_resource_limits? == false, so the limits are neither passed
      # nor silently ignored (issue #742).
      def resource_limit_args(driver, memory_limit_mb, cpus)
        return {} unless driver.respond_to?(:supports_resource_limits?) && driver.supports_resource_limits?

        { memory_limit_mb: memory_limit_mb, cpus: cpus }
      end

      def disclose_isolation?
        Rubik::Storage::Layout.config_get(@config, "sandbox.isolation_note", true) != false
      end

      def isolation_disclosure
        if @sandbox_unavailable
          return "🔍 Execution: sandbox requested but unavailable (driver=#{@sandbox_requested_driver}) — " \
                 "direct host execution refused"
        end

        scratch_note = @scratch_dir ? " Sanctioned scratch area for throwaway files: #{@scratch_dir}." : ""
        if sandbox_enabled? && @driver
          net_status = allow_network? ? "allowed" : "none"
          "🔍 Isolation: sandbox (#{@driver.name}, network=#{net_status}) — #{INTEGRITY_ONLY_NOTE}#{scratch_note} " \
            "Other allowed roots are mounted read-only."
        else
          "🔍 Execution: direct (safe execution guardrails active; sandbox disabled)#{scratch_note}"
        end
      end

      def isolation_level
        return "sandbox requested but unavailable" if @sandbox_unavailable
        return "sandbox (#{@driver.name})" if sandbox_enabled? && @driver

        "direct (safe host)"
      end
    end
  end
end
