# frozen_string_literal: true

require "fileutils"
require "yaml"
require_relative "errors"
require_relative "log"
require_relative "platform"
require_relative "secret_store"

module Rubik
  class SecretStore
    # The always-present fallback: owner-only store next to the global
    # config, created 0600 from the first byte (same discipline as
    # Config::Store#ensure_owner_only!), atomic replace on every write.
    class FileBackend
      def initialize(path = default_path)
        @path = path
      end

      attr_reader :path

      def write(name, value)
        ensure_owner_only!
        data = read_all
        data[name] = value
        atomic_replace(data)
      end

      def read(name)
        read_all[name]
      end

      def delete(name)
        # Owner-only first: atomic_write preserves the target's existing
        # mode, so a store that somehow went world-readable must be
        # remediated here rather than preserved by the replace.
        ensure_owner_only!
        data = read_all
        data.delete(name)
        atomic_replace(data)
        true
      end

      private

      def read_all
        return {} unless File.exist?(@path)

        parsed = YAML.safe_load_file(@path, permitted_classes: [], aliases: false)
        parsed.is_a?(Hash) ? parsed : {}
      rescue Psych::Exception => e
        Rubik::Log.debug(:security, "secret file store unreadable, treating as empty (#{e.class}: #{e.message})")
        {}
      rescue SystemCallError => e
        # Callers rescue SecretStore::Error only; leaking a raw Errno would
        # crash provider builds and REPL boot on an unreadable store (#673).
        raise Error, "secret file store read failed: #{e.message}"
      end

      def atomic_replace(data)
        # Crash-durable replace via Platform::FileSystem (issue #811
        # discipline): O_EXCL temp, fail-closed data fsync, rename retry,
        # best-effort parent-dir fsync. The mode comes from the target
        # itself — write/delete both run ensure_owner_only! first, so the
        # replaced store stays 0600. Durability failures surface as the
        # store's own Error: callers (secret policy, !secrets) rescue
        # SecretStore::Error only.
        Rubik::Platform.atomic_write(@path, YAML.dump(data))
      rescue Rubik::Platform::DurabilityError, SystemCallError => e
        raise Error, "secret file store write failed: #{e.message}"
      end

      def ensure_owner_only!
        FileUtils.touch(@path) unless File.exist?(@path)
        File.chmod(0o600, @path)
      rescue SystemCallError => e
        Rubik::Log.debug(:security, "could not enforce owner-only permissions on secret store (#{e.class}: #{e.message})")
        nil
      end

      def default_path
        home = if defined?(Rubik::Platform) && Rubik::Platform.respond_to?(:home_dir)
                 begin
                   Rubik::Platform.home_dir
                 rescue StandardError
                   nil
                 end
               else
                 ENV["USERPROFILE"] || ENV.fetch("HOME", nil)
               end
        # No "." fallback: an owner-only secret store must never land in
        # the working tree just because HOME is unset.
        raise Error, "no home directory available for the secret file store (set HOME/USERPROFILE)" if home.nil? || home.to_s.strip.empty?

        File.join(home.to_s, ".rubik", "secrets.yml")
      end
    end
  end
end
