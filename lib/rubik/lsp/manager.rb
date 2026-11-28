# frozen_string_literal: true

require "monitor"
require_relative "client"
require_relative "circuit_breaker"
require_relative "client_provisioner"
require_relative "server_command"
require_relative "../storage/layout"
require_relative "../runtime/discovery"
require_relative "../runtime/diagnostic_engine"

module Rubik
  module LSP
    class Manager
      # LSP server ids. Deliberately diverges from
      # Context::Scanner::EXTENSION_MAP (which maps to index language
      # tags); the two tables serve different consumers — keep them
      # separate.
      EXTENSION_MAP = {
        ".go" => "go",
        ".rs" => "rust",
        ".zig" => "zig",
        ".c" => "c",
        ".h" => "c",
        ".cpp" => "c",
        ".hpp" => "c",
        ".py" => "python",
        ".rb" => "ruby",
        ".ts" => "typescript",
        ".tsx" => "typescript",
        ".js" => "javascript",
        ".jsx" => "javascript",
        ".sh" => "bash",
        ".bash" => "bash",
        ".cr" => "crystal",
        ".gleam" => "gleam",
        ".vue" => "vue"
      }.freeze

      DOCUMENT_LANGUAGE_ID_MAP = {
        ".cpp" => "cpp",
        ".hpp" => "cpp",
        ".tsx" => "typescriptreact",
        ".jsx" => "javascriptreact",
        ".sh" => "shellscript",
        ".bash" => "shellscript"
      }.freeze

      # Circuit-breaker policy lives in CircuitBreaker (issue #497); the
      # constants are re-exposed here for API compatibility.
      MAX_CONSECUTIVE_CRASHES = CircuitBreaker::MAX_CONSECUTIVE_CRASHES
      CIRCUIT_COOLDOWN_SECONDS = CircuitBreaker::CIRCUIT_COOLDOWN_SECONDS
      CIRCUIT_STABILITY_SECONDS = CircuitBreaker::CIRCUIT_STABILITY_SECONDS

      attr_reader :config, :root_dir, :clients
      # :nodoc: test observability door — read-only view of the per-language
      # disposable-registration tracking (issue #450). No production consumer.
      attr_reader :registered_disposable_langs
      attr_accessor :runtime_manager, :context

      def initialize(config:, root_dir: Dir.pwd, runtime_manager: nil, context: nil)
        @config = config
        @root_dir = File.expand_path(root_dir)
        @runtime_manager = runtime_manager
        @context = context || runtime_manager&.context
        @clients = {}
        @breaker = CircuitBreaker.new(clock: -> { monotonic_now })
        @provisioner = ClientProvisioner.new(config: @config, root_dir: @root_dir)
        @recovery_errors = {}
        @registered_disposable_langs = {}
        @client_inverses = {}
        @monitor = Monitor.new
      end

      # Per-language crash history (live hash from the CircuitBreaker).
      def crash_stats
        @breaker.crash_stats
      end

      def enabled?
        Rubik::Storage::Layout.config_get(@config, "lsp.enabled", false) == true
      end

      def auto_diagnostics?
        Rubik::Storage::Layout.config_get(@config, "lsp.auto_diagnostics", true) == true
      end

      def detect_language(file_path)
        ext = File.extname(file_path).downcase
        EXTENSION_MAP[ext]
      end

      def document_language_id(file_path)
        ext = File.extname(file_path).downcase
        DOCUMENT_LANGUAGE_ID_MAP[ext] || detect_language(file_path) || "plaintext"
      end

      # Circuit-breaker state machine (extracted to CircuitBreaker, #497);
      # Manager keeps the public delegating API.
      def circuit_open?(lang)
        @breaker.open?(lang)
      end

      def record_crash(lang)
        @breaker.record_crash(lang)
      end

      def reset_circuit!(lang)
        @breaker.reset!(lang)
      end

      def ensure_healthy!(language_or_client)
        return nil unless enabled?

        lang = language_for(language_or_client)
        return nil unless lang

        @monitor.synchronize do
          preferred = language_or_client if language_or_client.is_a?(Client)
          client_for_unlocked(lang, preferred)
        end
      end

      def client_for(language_or_file)
        lang = language_for(language_or_file)
        return nil unless lang

        @monitor.synchronize { client_for_unlocked(lang) }
      end

      def start_client(lang)
        lang_str = lang.to_s.downcase
        @monitor.synchronize do
          outcome = @provisioner.provision(lang_str, existing: @clients[lang_str])
          client = outcome[:client]

          if (failure = outcome[:diagnosis])
            return {
              ok: false,
              error: "Server binary '#{ServerCommand.display(client.server_cmd)}' not found",
              diagnostic: failure,
              suggestion: failure.suggestion
            }
          end

          if client.running
            { ok: true, message: "LSP server for '#{lang_str}' is already running (PID: #{client.server_pid})" }
          else
            res = client.start
            @clients[lang_str] = client
            if res
              reset_circuit!(lang_str)
              @recovery_errors.delete(lang_str)
              register_client_unlocked(lang_str, client)
              { ok: true, message: "Started LSP server for '#{lang_str}' (#{ServerCommand.display(client.server_cmd)})" }
            else
              restart_failed(lang_str, client, drop_stored: true)
              failure = Runtime::DiagnosticEngine.diagnose(
                cmd: ServerCommand.display(client.server_cmd),
                exit_code: 1,
                stderr: "Failed to initialize LSP server handshake for '#{lang_str}'"
              )
              {
                ok: false,
                error: "Failed to initialize LSP server for '#{lang_str}'",
                diagnostic: failure,
                suggestion: failure.suggestion
              }
            end
          end
        end
      end

      def stop_client(lang)
        lang_str = lang.to_s.downcase
        @monitor.synchronize do
          client = @clients[lang_str]
          return { ok: false, error: "No active client for '#{lang_str}'" } unless client

          client.stop
          @clients.delete(lang_str)
          unregister_client_unlocked(lang_str)
          { ok: true, message: "Stopped LSP server for '#{lang_str}'" }
        end
      end

      def stop_all
        @monitor.synchronize do
          @clients.each do |lang_str, client|
            client.stop
            unregister_client_unlocked(lang_str)
          end
          @clients.clear
        end
      end

      def sync_buffer_file(file_path, content)
        return false unless enabled?

        with_running_client(file_path, ->(_client) { false }) do |client|
          # Try did_change, or did_open if not yet opened
          if client.document_open?(file_path)
            client.did_change(file_path, content)
          else
            client.did_open(file_path, content, document_language_id(file_path))
          end
        end
      end

      def did_save_file(file_path, content = nil)
        return false unless enabled?

        with_running_client(file_path, ->(_client) { false }) do |client|
          client.did_save(file_path, content)
        end
      end

      def did_close_file(file_path)
        return false unless enabled?

        with_running_client(file_path, ->(_client) { false }) do |client|
          client.did_close(file_path)
        end
      end

      def sync_buffer_file_if_needed(file_path, buffer_manager)
        return false unless enabled? && buffer_manager

        if file_path.nil? || file_path.to_s.strip.empty?
          if buffer_manager.respond_to?(:dirty_files)
            buffer_manager.dirty_files.each_key do |f|
              content = buffer_manager.read(f)
              sync_buffer_file(f, content) if content
            end
          end
          return true
        end

        path_str = file_path.to_s.strip
        needs_sync = begin
          if buffer_manager.respond_to?(:dirty?)
            buffer_manager.method(:dirty?).arity.zero? ? buffer_manager.dirty? : buffer_manager.dirty?(path_str)
          else
            false
          end
        rescue ArgumentError
          buffer_manager.dirty?
        end

        return unless needs_sync

        content = buffer_manager.read(path_str)
        sync_buffer_file(path_str, content) if content
      end

      def diagnostics_for(file_path)
        with_running_client(file_path, ->(_client) { [] }) do |client|
          client.diagnostics_for(file_path)
        end
      end

      def diagnostics_snapshot_for(file_path)
        with_running_client(file_path, ->(_client) { Client::UNAVAILABLE_SNAPSHOT }) do |client|
          client.diagnostics_snapshot_for(file_path)
        end
      end

      def wait_for_diagnostics(file_path, timeout: 0.2)
        with_running_client(file_path, ->(_client) { Client::UNAVAILABLE_SNAPSHOT }) do |client|
          client.wait_for_diagnostics(file_path, timeout: timeout)
        end
      end

      def all_diagnostics
        result = {}
        @monitor.synchronize do
          @clients.each_value do |client|
            next unless client.running

            result.merge!(client.all_diagnostics)
          end
        end
        result
      end

      def all_diagnostic_snapshots
        result = {}
        @monitor.synchronize do
          @clients.each_value do |client|
            next unless client.running

            result.merge!(client.all_diagnostic_snapshots)
          end
        end
        result
      end

      # Re-issues textDocument/diagnostic pulls for every document still
      # pending (issue #583). Delegates per client; bounded by the client's
      # pull timeout so this can never hang the caller.
      def refresh_pending_diagnostic_snapshots
        @monitor.synchronize do
          @clients.each_value do |client|
            next unless client.running

            client.refresh_pending_diagnostic_snapshots
          end
        end
        nil
      end

      def hover(file_path, line, character)
        with_running_client(file_path, ->(client) { { ok: false, error: inactive_client_error(file_path, client) } }) do |client|
          client.hover(file_path, line, character)
        end
      end

      def definition(file_path, line, character)
        with_running_client(file_path, ->(client) { { ok: false, error: inactive_client_error(file_path, client) } }) do |client|
          client.definition(file_path, line, character)
        end
      end

      def references(file_path, line, character)
        with_running_client(file_path, ->(client) { { ok: false, error: inactive_client_error(file_path, client) } }) do |client|
          client.references(file_path, line, character)
        end
      end

      def status_summary
        client_statuses = {}
        @monitor.synchronize do
          Client::SERVERS.each do |lang, def_cmd|
            cmd = Rubik::Storage::Layout.config_get(@config, "lsp.servers.#{lang}", nil) || def_cmd
            active_c = @clients[lang]
            # A malformed configured command is a real error, not a reason to
            # advertise a probed fallback as "available" (issue #697).
            config_error = begin
              ServerCommand.argv(cmd)
              nil
            rescue ArgumentError => e
              e.message
            end
            avail = if config_error
                      false
                    elsif active_c
                      active_c.available?
                    else
                      Runtime::Discovery.binary_available?(cmd)
                    end
            probed = avail ? cmd : Runtime::Discovery.probe_lsp(lang, root_dir: @root_dir)

            client_statuses[lang] = {
              server_cmd: ServerCommand.display(cmd),
              probed_cmd: probed,
              available: avail || (!config_error && !probed.nil?),
              config_error: config_error,
              running: active_c&.running || false,
              diagnostics_count: active_c ? active_c.all_diagnostics.values.flatten.size : 0,
              diagnostics_pending_count: active_c ? active_c.all_diagnostic_snapshots.values.count { |s| s[:state] == :pending } : 0
            }
          end
        end

        {
          enabled: enabled?,
          auto_diagnostics: auto_diagnostics?,
          servers: client_statuses
        }
      end

      private

      def language_for(language_or_file)
        if language_or_file.is_a?(Client)
          language_or_file.language.to_s.downcase
        elsif language_or_file.to_s.include?(".")
          detect_language(language_or_file)
        else
          language_or_file.to_s.downcase
        end
      end

      # Caller MUST hold @monitor. Dead-client removal and replacement startup
      # happen in one critical section so concurrent requests share one client.
      def client_for_unlocked(lang, preferred = nil)
        @breaker.open?(lang) # also retires crash history after sustained healthy operation
        stored = @clients[lang]
        client = stored || preferred
        recovering = false

        if client && client_dead?(client)
          recovering = true
          restart_failed(lang, client, drop_stored: true, unregister: stored.equal?(client))
          client = nil
        end

        if recovering && circuit_open?(lang)
          @recovery_errors[lang] = "LSP server restart for '#{lang}' is blocked by the circuit breaker"
          return nil
        end
        if recovering && !Rubik::Storage::Layout.config_get(@config, "lsp.auto_start", true)
          @recovery_errors[lang] = "LSP server restart for '#{lang}' is disabled"
          return nil
        end

        return nil unless client || enabled?

        if client.nil?
          outcome = @provisioner.provision(lang)
          client = outcome[:client]

          if client.available? && Rubik::Storage::Layout.config_get(@config, "lsp.auto_start", true) && !circuit_open?(lang)
            if client.start
              start_succeeded(lang, client)
            else
              restart_failed(lang, client, reason: recovering ? "LSP server restart failed for '#{lang}'" : nil)
            end
          elsif recovering
            @recovery_errors[lang] = if circuit_open?(lang)
                                       "LSP server restart for '#{lang}' is blocked by the circuit breaker"
                                     elsif !Rubik::Storage::Layout.config_get(@config, "lsp.auto_start", true)
                                       "LSP server restart for '#{lang}' is disabled"
                                     else
                                       "LSP server restart failed for '#{lang}': server unavailable"
                                     end
          end
          @clients[lang] = client
        elsif !client.running && Rubik::Storage::Layout.config_get(@config, "lsp.auto_start", true) &&
              client.available? && !circuit_open?(lang)
          if client.start
            start_succeeded(lang, client)
          else
            restart_failed(lang, client, reason: recovering ? "LSP server restart failed for '#{lang}'" : nil)
          end
        end

        client
      end

      # Shared failure path for the restart branches: count the crash, tear
      # the client down, drop its registration, and (optionally) record the
      # recovery error shown to later callers. Caller MUST hold @monitor.
      def restart_failed(lang, client, reason: nil, drop_stored: false, unregister: true)
        record_crash(lang)
        stop_client_safely(client)
        @clients.delete(lang) if drop_stored && @clients[lang].equal?(client)
        unregister_client_unlocked(lang) if unregister
        @recovery_errors[lang] = reason if reason
      end

      # Success path counterpart of restart_failed. Caller MUST hold @monitor.
      def start_succeeded(lang, client)
        @breaker.note_healthy_start(lang)
        @recovery_errors.delete(lang)
        register_client_unlocked(lang, client)
      end

      def client_dead?(client)
        (client.running && client.respond_to?(:alive?) && !client.alive?) ||
          (client.respond_to?(:crashed?) && client.crashed?)
      end

      def register_client_unlocked(lang, client)
        lang_str = lang.to_s.downcase
        effective_ctx = @context || @runtime_manager&.context
        return unless effective_ctx

        effective_ctx.provide("lsp:#{lang_str}", client)
        return if @registered_disposable_langs[lang_str] == effective_ctx.object_id

        inverse = effective_ctx.register_disposable do
          current = @clients[lang_str]
          current.stop if current&.running
        end
        @registered_disposable_langs[lang_str] = effective_ctx.object_id
        @client_inverses[lang_str] = inverse
      end

      def unregister_client_unlocked(lang)
        lang_str = lang.to_s.downcase
        @registered_disposable_langs.delete(lang_str)
        inverse = @client_inverses.delete(lang_str)
        effective_ctx = @context || @runtime_manager&.context
        return unless effective_ctx

        effective_ctx.unprovide("lsp:#{lang_str}") if effective_ctx.respond_to?(:unprovide)
        effective_ctx.unregister_disposable(inverse) if inverse && effective_ctx.respond_to?(:unregister_disposable)
      end

      def stop_client_safely(client)
        client.stop
      rescue StandardError
        nil
      end

      def monotonic_now
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end

      def inactive_client_error(file_path, client)
        lang = client&.language || detect_language(file_path)
        @monitor.synchronize do
          @recovery_errors[lang] || "LSP not active for '#{file_path}'"
        end
      end

      # One running-client funnel for the file-scoped delegation methods:
      # resolves the client and yields it while running; otherwise calls the
      # fallback lambda with the (possibly nil) client. The fallback owns the
      # per-method inactive shape (false, [], the unavailable snapshot, the
      # hover-error hash) so observable outputs stay byte-identical.
      def with_running_client(file_path, fallback)
        client = client_for(file_path)
        return fallback.call(client) unless client&.running

        yield client
      end
    end
  end
end
