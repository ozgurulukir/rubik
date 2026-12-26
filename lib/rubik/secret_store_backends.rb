# frozen_string_literal: true

require "open3"
require_relative "errors"
require_relative "platform"
require_relative "secret_store"

module Rubik
  class SecretStore
    # Shared command plumbing. Backends are the internal seam; tests may
    # subclass and override #run to avoid touching a host keyring.
    class CommandBackend
      # Deadline for the stdin payload write (see #run).
      STDIN_WRITE_TIMEOUT = 5.0

      private

      # Single spawn point for every backend: receives a fully-formed
      # argument vector (never a shell string) plus optional stdin payload.
      #
      # The stdin payload travels through Platform.write_until so a backend
      # that never reads its stdin (headless keychain denial, crashed
      # secret service) fails with a deadline instead of parking the
      # caller forever on a full OS pipe buffer. Every IO failure — a
      # backend that died before reading stdin raising EPIPE, a spawn
      # failure — is converted to Error, because every caller (resolve,
      # set, delete, SecretPolicy, the !secrets commands) rescues only
      # that class.
      def run(argv, input: nil, env: nil)
        env_hash = env.is_a?(Hash) ? env : {}
        merged = ENV.to_h.merge(env_hash)
        Open3.popen3(merged, *argv) do |pin, pout, perr, waiter|
          begin
            Rubik::Platform.write_until(pin, input.to_s, timeout: STDIN_WRITE_TIMEOUT)
          ensure
            begin
              pin.close
            rescue IOError, SystemCallError
              nil
            end
          end
          [pout.read, perr.read, waiter.value]
        end
      rescue IOError, SystemCallError => e
        raise Error, "secret backend command failed: #{e.class}: #{e.message}"
      end
    end

    class MacosKeychainBackend < CommandBackend
      SECURITY = "/usr/bin/security"

      def self.available?
        Rubik::Platform.macos? && File.executable?(SECURITY)
      end

      def write(name, value)
        out, err, st = run(security_write_argv(name), input: value)
        return true if st.success?

        raise Error, "keychain write failed (#{st.exitstatus}): #{err} #{out}"
      end

      def read(name)
        out, _err, st = run(security_read_argv(name))
        # 44 = errSecItemNotFound (honest miss); any other nonzero exit is
        # a denied/failed lookup and must not surface as an empty key.
        return nil unless st.success? || st.exitstatus == 44

        # The CLI appends exactly one newline; chomp (not strip) so
        # legitimate leading/trailing whitespace in the secret survives.
        val = out.chomp
        val.empty? ? nil : val
      end

      def delete(name)
        _out, _err, _st = run(security_delete_argv(name))
        true
      end

      private

      # The security CLI owns this contract: "-w" with no value asks the
      # tool to read the password from its standard input, so the secret
      # never rides argv or `ps` output.
      def security_write_argv(name)
        [SECURITY, "add-generic-password", "-U", "-s", SERVICE, "-a", name, "-w"]
      end

      def security_read_argv(name)
        [SECURITY, "find-generic-password", "-s", SERVICE, "-a", name, "-w"]
      end

      def security_delete_argv(name)
        [SECURITY, "delete-generic-password", "-s", SERVICE, "-a", name]
      end
    end

    class WindowsCredManBackend < CommandBackend
      PS = "powershell.exe"

      def self.available?
        Rubik::Platform.windows? && WindowsCredManBackend.find_in_path(PS)
      end

      def self.find_in_path(binary)
        ENV["PATH"].to_s.split(File::PATH_SEPARATOR).any? do |dir|
          File.executable?(File.join(dir, binary))
        end
      end

      def write(name, value)
        # The secret travels base64-encoded through the environment into a
        # FIXED script: no caller-controlled text is interpolated into any
        # command string, and the base64 alphabet cannot carry metacharacters.
        payload = {
          "RUBIK_SECRET_NAME" => name,
          "RUBIK_SECRET_VALUE_B64" => [value].pack("m0")
        }
        _out, err, st = run(write_script_argv, env: payload)
        # $ErrorActionPreference = 'Stop' makes the script exit nonzero on
        # any vault failure; ignoring the status would hand back a dangling
        # pointer while reporting success.
        return true if st.success?

        raise Error, "PasswordVault write failed (#{st.exitstatus}): #{err.to_s.strip}"
      end

      def read(name)
        out, = run(read_script_argv, env: name_payload(name))
        encoded = out.to_s.strip
        encoded.empty? ? nil : encoded.unpack1("m0").force_encoding(Encoding::UTF_8)
      end

      def delete(name)
        run(delete_script_argv, env: name_payload(name))
        true
      end

      # FIXED scripts (frozen at load, no interpolation): WinRT
      # PasswordVault via Windows PowerShell 5.1, present on every
      # supported Windows release. cmdkey cannot read secrets back, so the
      # vault API is the only stdlib-reachable read path.
      WRITE_PS = <<~PS
        $ErrorActionPreference = 'Stop'
        [void][Windows.Security.Credentials.PasswordVault,Windows.Foundation,ContentType=WindowsRuntime]
        $v = New-Object Windows.Security.Credentials.PasswordVault
        $p = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($env:RUBIK_SECRET_VALUE_B64))
        $c = New-Object Windows.Security.Credentials.PasswordCredential('rubik', $env:RUBIK_SECRET_NAME, $p)
        $v.Add($c)
        Write-Output 'ok'
      PS

      READ_PS = <<~PS
        $ErrorActionPreference = 'Stop'
        [void][Windows.Security.Credentials.PasswordVault,Windows.Foundation,ContentType=WindowsRuntime]
        $v = New-Object Windows.Security.Credentials.PasswordVault
        $c = $v.Retrieve('rubik', $env:RUBIK_SECRET_NAME)
        $c.RetrievePassword()
        Write-Output ([Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($c.Password)))
      PS

      DELETE_PS = <<~PS
        [void][Windows.Security.Credentials.PasswordVault,Windows.Foundation,ContentType=WindowsRuntime]
        $v = New-Object Windows.Security.Credentials.PasswordVault
        try { $c = $v.Retrieve('rubik', $env:RUBIK_SECRET_NAME); $v.Remove($c) } catch { }
        Write-Output 'ok'
      PS

      private

      def name_payload(name)
        { "RUBIK_SECRET_NAME" => name }
      end

      def write_script_argv
        [PS, "-NoProfile", "-NonInteractive", "-Command", WRITE_PS]
      end

      def read_script_argv
        [PS, "-NoProfile", "-NonInteractive", "-Command", READ_PS]
      end

      def delete_script_argv
        [PS, "-NoProfile", "-NonInteractive", "-Command", DELETE_PS]
      end
    end

    class LinuxSecretToolBackend < CommandBackend
      TOOL = "secret-tool"

      def self.available?
        return false unless Rubik::Platform.linux? && LinuxSecretToolBackend.find_in_path(TOOL)

        # Canary probe: headless boxes ship the binary without a running
        # secret service ("Cannot autolaunch D-Bus"), so binary presence
        # alone lies. A missed lookup (exit 1) is a working service; a
        # crashed lookup (other nonzero) is not.
        new.canary_ok?
      end

      def self.find_in_path(binary)
        ENV["PATH"].to_s.split(File::PATH_SEPARATOR).any? do |dir|
          File.executable?(File.join(dir, binary))
        end
      end

      def write(name, value)
        # secret-tool store ADDS a new item; it does not upsert, and
        # lookup concatenates the payloads of every matching item — a
        # re-set secret would silently resolve to "key1key2". Clear any
        # prior items first so set is idempotent (mirroring the -U flag
        # the macOS backend passes to add-generic-password).
        run(clear_argv(name))
        _out, err, st = run(store_argv(name), input: value)
        return true if st.success?

        raise Error, "secret-tool store failed (#{st.exitstatus}): #{err}"
      end

      def read(name)
        out, = run(lookup_argv(name))
        val = out.to_s.strip
        val.empty? ? nil : val
      end

      def delete(name)
        run(clear_argv(name))
        true
      end

      def canary_ok?
        _out, _err, st = run(lookup_argv("rubik-availability-probe"))
        st.exitstatus == 1 || st.success?
      end

      private

      # The secret travels on stdin — never argv — per secret-service
      # convention; attrs (service, account) name the lookup key.
      def store_argv(name)
        [TOOL, "store", "--label=rubik", "service", SERVICE, "account", name]
      end

      def lookup_argv(name)
        [TOOL, "lookup", "service", SERVICE, "account", name]
      end

      def clear_argv(name)
        [TOOL, "clear", "service", SERVICE, "account", name]
      end
    end
  end
end
