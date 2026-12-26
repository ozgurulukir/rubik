# frozen_string_literal: true

require "fileutils"
require "monitor"
require "tmpdir"
require_relative "errors"
require_relative "log"
require_relative "platform"

module Rubik
  # Keeps provider credentials out of plain config files.
  #
  # Interface (class-level, the only surface callers may use):
  #   - reference?(value)   -> true when value is a stored-secret pointer
  #   - reference_for(name) -> the pointer string for a SecretStore.name
  #   - resolve(value)      -> pointer -> stored value; anything else as-is
  #   - set(name, value)    -> store secret, return its pointer
  #   - fetch(name)         -> stored value or nil (a miss never raises)
  #   - delete(name)        -> idempotent removal
  #   - backend_name        -> symbol for the active backend
  #
  # A "name" is the config dot-path that owns the secret, e.g.
  # "providers.openai.api_key". Config files never receive the secret
  # itself, only the pointer ("rubik-secret:<name>"), so a config file may
  # be committed, synced, or shared without leaking credentials.
  #
  # Backend chain (first available wins, file fallback always exists):
  #   macOS   - Keychain generic passwords via the security CLI; the
  #             secret travels on stdin (flag-then-stdin mode), never argv
  #   Windows - Credential Manager via PowerShell PasswordVault; payloads
  #             travel as env vars into FIXED scripts (secret base64)
  #   Linux   - secret-service D-Bus via secret-tool; secret on stdin
  #   always  - a ruthlessly simple owner-only 0600 YAML store at
  #             ~/.rubik/secrets.yml — plaintext on disk is the honest
  #             last resort, surfaced via backend_name
  #
  # Test seam: SecretStore.backend= injects any object responding to
  # read/write/delete, so unit tests never touch a host keyring.
  class SecretStore
    REFERENCE_PREFIX = "rubik-secret:"
    SERVICE = "rubik"
    NAME_PATTERN = /\A\w[\w.-]*\z/

    class Error < Rubik::Error; end

    @monitor = Monitor.new
    @backend = nil

    class << self
      def backend_name
        monitor_sync { backend_class_name(backend) }
      end

      def available?
        true
      end

      def valid_name?(name)
        name.to_s.match?(NAME_PATTERN)
      end

      def reference?(value)
        value.is_a?(String) && value.start_with?(REFERENCE_PREFIX)
      end

      def reference_for(name)
        "#{REFERENCE_PREFIX}#{validate_name!(name)}"
      end

      def resolve(value)
        return value unless reference?(value)

        fetch(value.delete_prefix(REFERENCE_PREFIX))
      rescue Error => e
        # A hand-edited pointer (empty name, hostile characters) must not
        # crash provider builds or REPL boot — an unresolvable reference
        # resolves to nil, and Registry warns loudly instead.
        Rubik::Log.debug(:security, "secret reference unresolved (#{e.class}: #{e.message})")
        nil
      end

      # Stores the secret and returns its reference. Raises Error when the
      # active OS backend refuses; Config decides the fallback policy.
      def set(name, value)
        validate_name!(name)
        value = value.to_s unless value.is_a?(String)
        raise Error, "secret value must be a non-empty string" unless value.is_a?(String) && !value.empty?

        backend.write(name, value)
        reference_for(name)
      end

      def fetch(name)
        validate_name!(name)
        backend.read(name)
      end

      def delete(name)
        validate_name!(name)
        backend.delete(name)
        true
      end

      # Test seam: inject a backend object responding to read/write/delete.
      def backend=(backend_obj)
        monitor_sync { @backend = backend_obj }
      end

      def reset!
        monitor_sync { @backend = nil }
      end

      private

      def backend
        monitor_sync { @backend ||= select_backend }
      end

      def monitor_sync(&)
        @monitor.synchronize(&)
      end

      def validate_name!(name)
        name_str = name.to_s
        return name_str if valid_name?(name_str)

        raise Error, "invalid secret name: #{name_str.inspect} (expected a dot-path like providers.openai.api_key)"
      end
    end

    def self.select_backend
      # Test armor (RUBIK_TEST=1, the repo-wide convention): a test run
      # must NEVER touch the host keyring, even through an un-injected
      # path — an interactive-authorization `security` spawn on a headless
      # CI runner hangs forever. Un-injected tests get the owner-only
      # file store in a temp location instead.
      return FileBackend.new(test_file_backend_path) if ENV["RUBIK_TEST"] == "1"

      [MacosKeychainBackend, WindowsCredManBackend, LinuxSecretToolBackend].each do |klass|
        return klass.new if klass.available?
      end
      FileBackend.new
    end

    TEST_BACKEND_MUTEX = Mutex.new

    # Process-unique mktmpdir path so parallel test workers cannot observe
    # each other's writes and no predictable file is left in the OS tempdir.
    def self.test_file_backend_path
      TEST_BACKEND_MUTEX.synchronize do
        @test_file_backend_path ||= begin
          require "tmpdir"
          dir = Dir.mktmpdir("rubik-test-secrets-")
          at_exit { FileUtils.remove_entry(dir) if dir && File.directory?(dir) }
          File.join(dir, "secrets.yml")
        end
      end
    end

    def self.backend_class_name(backend_obj)
      case backend_obj
      when MacosKeychainBackend then :macos_keychain
      when WindowsCredManBackend then :windows_credman
      when LinuxSecretToolBackend then :linux_secret_service
      else :file
      end
    end
  end

  module Security
    SecretStore = Rubik::SecretStore
  end
end

require_relative "secret_store_backends"
require_relative "secret_store_file_backend"
