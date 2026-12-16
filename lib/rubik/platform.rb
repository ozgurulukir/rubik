# frozen_string_literal: true

require "rbconfig"
require "tmpdir"
require "fileutils"
require "cgi"
require "json"

require_relative "platform/path"
require_relative "storage/layout"
require_relative "platform/process"
require_relative "platform/filesystem"
require_relative "platform/sanitize"
require_relative "platform/io_drain"

module Rubik
  module Platform
    # Common constants shared across sub-modules
    WINDOWS_SHELL_BUILTINS = [
      "echo", "dir", "cd", "cls", "set", "type", "copy", "move", "del", "md", "rd", "exit", "rem", "ver", "vol"
    ].freeze

    # Credential-shaped variable names stripped from child-process
    # environments (issue #586, suffix variants #1007). Matching is by
    # underscore-delimited segment (case-insensitive) so OPENAI_API_KEY,
    # MY_SECRET, AWS_ACCESS_KEY_ID, MYTOKEN and APIKEY are covered without
    # matching words like "tokenizer" (an unanchored `TOKEN` substring would
    # scrub benign names and break child processes). NOTE: integrity
    # hygiene, NOT a confinement boundary. Defined at module level (not
    # inside class << self) so every spawn path can reference
    # Rubik::Platform::CREDENTIAL_ENV_PATTERN directly.
    # Helper Regexp interpolated into CREDENTIAL_ENV_PATTERN below. As a
    # real Regexp (not a source string) its own flags do not inherit the
    # outer pattern's /x whitespace mode — each joined segment stays literal.
    CREDENTIAL_SUFFIX_PATTERN = Regexp.union(
      /\A(?:[A-Z][A-Z0-9]*_)*(?:MY|API|ACCESS|AUTH|BEARER|SESSION|REFRESH|PRIVATE|PUBLIC|CLIENT|OAUTH|JWT|GITHUB)(?:[A-Z0-9_]*_)?(?:TOKEN|KEY)\z/i,
      /\A(?:[A-Z][A-Z0-9]*_)*(?:AWS|AZURE|GOOGLE|SLACK|STRIPE|ADMIN|USER|TEST|DEV|PROD)(?:[A-Z0-9_]*_)?(?:TOKEN|KEY)\z/i,
      /\A(?:DATABASE|REDIS|MONGO|POSTGRES|MYSQL|AMQP)_URL\z/i,
      /_(?:DATABASE|REDIS|CONNECTION)_URL\z/i
    )
    private_constant :CREDENTIAL_SUFFIX_PATTERN

    CREDENTIAL_ENV_PATTERN = /
      (?:_|\A)(?:KEY|TOKEN|SECRET|PASSWORD|PASSWD|PAT|CREDENTIALS?)(?:_|\z)
      # Appended suffix variants (#1007): MYTOKEN, APIKEY, OPENAI_APIKEY.
      # A known credential qualifier is required — a bare `TOKEN|KEY` suffix
      # would also scrub benign words like MONKEY or KEYBOARD_LAYOUT.
      # The helper Regexp carries its own flags, so the outer extended
      # mode cannot turn its joined segments into alternations.
      |#{CREDENTIAL_SUFFIX_PATTERN}
    /ix

    class << self
      # Audit 1: gated debug logging for the platform layer's many intentional
      # rescue-and-fallback paths (UTF-8 sanitation, atomic writes). Follows
      # the codebase's ENV["RUBIK_DEBUG"] convention (see config/store.rb) —
      # silent in normal operation, diagnosable on demand, never raises.
      #
      # $stderr.puts, not Kernel#warn: warn is silenced when $VERBOSE is nil
      # (bundler/rake -W0) — the exact context these diagnostics must survive.
      # Same ruling as Log.emit.
      def debug_warn(msg)
        $stderr.puts "[WARN] #{msg}" if ENV["RUBIK_DEBUG"] # rubocop:disable Style/StderrPuts
      rescue StandardError
        nil
      end

      # Boot/warm async-knob resolution with test-armor defaulting (arch
      # 2026-10-08 #12): an explicit true/false config value always wins;
      # nil (unset) falls back to the RUBIK_TEST env default — RUBIK_TEST=1
      # resolves false so tests warm/boot synchronously. Consumers:
      # repl/lifecycle.rb#warm_up! (ast.async_warm, mcp.async_load).
      def async_knob(config, key)
        value = Rubik::Storage::Layout.config_get(config, key, nil)
        value = ENV["RUBIK_TEST"] != "1" if value.nil?
        value
      end

      # Child-process spawn hygiene, single-homed here so every subprocess
      # family shares one scrub list: bundler and Ruby runtime options must
      # never leak into a spawned helper's environment, where a foreign
      # BUNDLE_GEMFILE or RUBYOPT would change what the child loads. Values
      # are nil so Ruby's spawn semantics UNSET each variable instead of
      # setting it; explicit per-server env: configuration merges on top and
      # wins. Consumers: LSP client, MCP stdio transport.
      def sanitized_spawn_env
        env = {}
        ENV.each_key do |key|
          env[key] = nil if key.start_with?("BUNDLE_", "BUNDLER_") || ["RUBYOPT", "RUBYLIB"].include?(key)
        end
        env
      end

      # sanitized_spawn_env plus an explicit nil for every credential-shaped
      # host variable (spawn semantics: nil UNSETs it; benign variables stay
      # out of the hash and remain normally inheritable). Consumers:
      # TaskManager#start (issue #586), Driver::ProcessDriver#child_env, and
      # the MCP stdio transport's inherit_env: false path — one shared
      # CREDENTIAL_ENV_PATTERN for every spawn path.
      def credential_free_env
        env = sanitized_spawn_env
        ENV.each_key do |key|
          env[key] = nil if key.match?(CREDENTIAL_ENV_PATTERN)
        end
        env
      end

      def host_os
        RbConfig::CONFIG["host_os"] || ""
      end

      def ruby_platform
        RUBY_PLATFORM
      end

      def os_family
        if windows?
          :windows
        elsif macos?
          :macos
        elsif linux?
          :linux
        else
          :unknown
        end
      end

      def windows?
        Gem.win_platform? || !(host_os =~ /mswin|mingw|cygwin|bccwin|wince/i).nil?
      end

      def macos?
        (host_os =~ /darwin/i) != nil
      end

      def linux?
        !windows? && !macos?
      end

      def unix?
        !windows?
      end

      def dev_null
        File::NULL
      end

      def home_dir
        Dir.home
      rescue StandardError
        (ENV["USERPROFILE"] || (ENV.fetch("HOMEDRIVE",
                                          nil) && ENV.fetch("HOMEPATH",
                                                            nil) && "#{ENV.fetch('HOMEDRIVE',
                                                                                 nil)}#{ENV.fetch('HOMEPATH', nil)}") || ENV["HOME"] || ".")
      end

      def tmp_dir
        Dir.tmpdir
      rescue StandardError
        (ENV["TEMP"] || ENV["TMP"] || "/tmp")
      end
    end

    # Include all sub-modules so the singleton class (class << self) gains
    # their methods via extend in the included hook. Each sub-module
    # `extend`s itself when included, making its methods available as
    # `Rubik::Platform.<method>` for backward compatibility.
    include Platform::Path
    include Platform::Process
    include Platform::FileSystem
    include Platform::Sanitize
  end
end
