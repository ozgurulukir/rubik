# frozen_string_literal: true

require "forwardable"
require "monitor"
require_relative "client"
require_relative "circuit_breaker"
require_relative "client_delegation"
require_relative "client_provisioner"
require_relative "context_binding"
require_relative "status_report"
require_relative "../runtime/server_command"
require_relative "../config_reader"
require_relative "../runtime/diagnostic_engine"

module Rubik
  module LSP
    class Manager
      extend Forwardable

      # LSP server ids (deliberately separate from Context::Scanner::EXTENSION_MAP).
      EXTENSION_MAP = {
        ".go" => "go", ".rs" => "rust", ".zig" => "zig",
        ".c" => "c", ".h" => "c", ".cpp" => "c", ".hpp" => "c",
        ".py" => "python", ".rb" => "ruby",
        ".ts" => "typescript", ".tsx" => "typescript",
        ".js" => "javascript", ".jsx" => "javascript",
        ".sh" => "bash", ".bash" => "bash",
        ".cr" => "crystal", ".gleam" => "gleam", ".vue" => "vue"
      }.freeze

      DOCUMENT_LANGUAGE_ID_MAP = {
        ".cpp" => "cpp", ".hpp" => "cpp",
        ".tsx" => "typescriptreact", ".jsx" => "javascriptreact",
        ".sh" => "shellscript", ".bash" => "shellscript"
      }.freeze

      MAX_CONSECUTIVE_CRASHES = CircuitBreaker::MAX_CONSECUTIVE_CRASHES
      CIRCUIT_COOLDOWN_SECONDS = CircuitBreaker::CIRCUIT_COOLDOWN_SECONDS
      CIRCUIT_STABILITY_SECONDS = CircuitBreaker::CIRCUIT_STABILITY_SECONDS

      attr_reader :config, :root_dir, :clients
      attr_accessor :runtime_manager, :context

      def_delegator :@breaker, :crash_stats
      def_delegator :@breaker, :open?, :circuit_open?
      def_delegator :@breaker, :record_crash
      def_delegator :@breaker, :reset!, :reset_circuit!
      def_delegator :@context_binding, :registered_disposable_langs
      def_delegator :@status_report, :summary, :status_summary
      def_delegators :@delegation,
                     :sync_buffer_file, :did_save_file, :did_close_file, :sync_buffer_file_if_needed,
                     :diagnostics_for, :diagnostics_snapshot_for, :wait_for_diagnostics,
                     :all_diagnostics, :all_diagnostic_snapshots, :refresh_pending_diagnostic_snapshots,
                     :hover, :definition, :references

      def initialize(config:, root_dir: Dir.pwd, runtime_manager: nil, context: nil)
        @config = config
        @root_dir = File.expand_path(root_dir)
        @runtime_manager = runtime_manager
        @context = context || runtime_manager&.context
        @clients = {}
        @breaker = CircuitBreaker.new(clock: -> { monotonic_now })
        @provisioner = ClientProvisioner.new(config: @config, root_dir: @root_dir)
        @recovery_errors = {}
        # Short-hold state lock: guards mutable registry hashes; NEVER held across
        # handshake/stop/provisioning/diagnostics/context calls (issue #716).
        # Lock order: language lock -> @monitor -> breaker (leaf).
        @monitor = Monitor.new
        @language_locks = {}
        @disposal_generation = Hash.new(0)
        @context_binding = ContextBinding.new(
          context_provider: -> { effective_context }, state_lock: @monitor, clients: @clients,
          disposal_generation: @disposal_generation, stop_client: ->(client) { stop_client_safely(client) }
        )
        @delegation = ClientDelegation.new(
          enabled: -> { enabled? }, client_for: ->(path) { client_for(path) },
          document_language_id: ->(path) { document_language_id(path) },
          snapshot_clients: -> { snapshot_clients }, inactive_error: ->(path, client) { inactive_client_error(path, client) },
          sync_buffer_file: ->(path, content) { sync_buffer_file(path, content) }
        )
        @status_report = StatusReport.new(
          config: @config, root_dir: @root_dir, enabled: -> { enabled? },
          auto_diagnostics: -> { auto_diagnostics? }, clients_snapshot: -> { @monitor.synchronize { @clients.dup } }
        )
      end

      def enabled?
        Rubik::Config.get(@config, "lsp.enabled", false) == true
      end

      def auto_diagnostics?
        Rubik::Config.get(@config, "lsp.auto_diagnostics", true) == true
      end

      def detect_language(file_path)
        ext = File.extname(file_path).downcase
        EXTENSION_MAP[ext]
      end

      def document_language_id(file_path)
        ext = File.extname(file_path).downcase
        DOCUMENT_LANGUAGE_ID_MAP[ext] || detect_language(file_path) || "plaintext"
      end

      def ensure_healthy!(language_or_client)
        return nil unless enabled?

        lang = language_for(language_or_client)
        return nil unless lang

        preferred = language_or_client if language_or_client.is_a?(Client)
        resolve_client(lang, preferred)
      end

      def client_for(language_or_file)
        lang = language_for(language_or_file)
        return nil unless lang

        resolve_client(lang)
      end

      def start_client(lang)
        lang_str = lang.to_s.downcase
        language_lock(lang_str).synchronize do
          generation = @monitor.synchronize { @disposal_generation[lang_str] }
          outcome = @provisioner.provision(lang_str, existing: @monitor.synchronize { @clients[lang_str] })
          client = outcome[:client]

          if (failure = outcome[:diagnosis])
            return {
              ok: false,
              error: "Server binary '#{Rubik::Runtime::ServerCommand.display(client.server_cmd)}' not found",
              diagnostic: failure,
              suggestion: failure.suggestion
            }
          end

          return { ok: true, message: "LSP server for '#{lang_str}' is already running (PID: #{client.server_pid})" } if client.running

          start_guard = @context_binding.register_start_disposable(lang_str, client)
          begin
            started = start_with_timeout(client)
            return { ok: false, error: "LSP server for '#{lang_str}' was stopped while starting" } unless publish_started_client(lang_str, client, generation)

            if started
              reset_circuit!(lang_str)
              @monitor.synchronize { @recovery_errors.delete(lang_str) }
              @context_binding.register_client_guarded(lang_str, client)
              { ok: true, message: "Started LSP server for '#{lang_str}' (#{Rubik::Runtime::ServerCommand.display(client.server_cmd)})" }
            else
              restart_failed(lang_str, client, drop_stored: true)
              failure = Runtime::DiagnosticEngine.diagnose(
                cmd: Rubik::Runtime::ServerCommand.display(client.server_cmd),
                exit_code: 1,
                stderr: "Failed to initialize LSP server handshake for '#{lang_str}'"
              )
              { ok: false, error: "Failed to initialize LSP server for '#{lang_str}'", diagnostic: failure, suggestion: failure.suggestion }
            end
          ensure
            @context_binding.unregister_start_disposable(start_guard)
          end
        end
      end

      def stop_client(lang)
        lang_str = lang.to_s.downcase
        language_lock(lang_str).synchronize do
          client = @monitor.synchronize do
            current = @clients[lang_str]
            next nil unless current

            @disposal_generation[lang_str] += 1
            @clients.delete(lang_str)
            current
          end
          return { ok: false, error: "No active client for '#{lang_str}'" } unless client

          # Context calls and teardown happen outside the state lock so a
          # context disposal holding its own monitor can never deadlock with
          # a start that is publishing state (issue #716).
          unregister_client(lang_str)
          client.stop
          { ok: true, message: "Stopped LSP server for '#{lang_str}'" }
        end
      end

      def stop_all
        langs = @monitor.synchronize { @clients.keys }
        langs.each { |lang_str| stop_client(lang_str) }
      end

      private

      def language_lock(lang)
        key = lang.to_s.downcase
        @monitor.synchronize { @language_locks[key] ||= Mutex.new }
      end

      def snapshot_clients
        @monitor.synchronize { @clients.values }
      end

      def language_for(language_or_file)
        if language_or_file.is_a?(Client)
          language_or_file.language.to_s.downcase
        elsif language_or_file.to_s.include?(".")
          detect_language(language_or_file)
        else
          language_or_file.to_s.downcase
        end
      end

      # Resolve (starting/recovering as needed) the client for `lang`. The
      # per-language lock is held for the entire resolve so start/stop stay
      # mutually exclusive for that language; @monitor is only taken for
      # short registry snapshots/mutations — never across provisioning,
      # `client.start`, or `client.stop`.
      def resolve_client(lang, preferred = nil)
        lang_str = lang.to_s.downcase
        language_lock(lang_str).synchronize do
          stored, generation = @monitor.synchronize { [@clients[lang_str], @disposal_generation[lang_str]] }
          @breaker.open?(lang_str) # also retires crash history after sustained healthy operation
          client = stored || preferred
          recovering = false

          if client && client_dead?(client)
            recovering = true
            restart_failed(lang_str, client, drop_stored: true, unregister: stored.equal?(client))
            client = nil
          end

          if recovering && circuit_open?(lang_str)
            remember_recovery_error(lang_str, "LSP server restart for '#{lang_str}' is blocked by the circuit breaker")
            return nil
          end
          if recovering && !auto_start?
            remember_recovery_error(lang_str, "LSP server restart for '#{lang_str}' is disabled")
            return nil
          end

          return nil unless client || enabled?

          published =
            if client.nil?
              outcome = @provisioner.provision(lang_str)
              client = outcome[:client]
              if startable?(lang_str, client)
                apply_start(lang_str, client, generation, recovering)
              else
                remember_recovery_error(lang_str, recovery_message(lang_str)) if recovering
                publish_client_state(lang_str, client, generation)
              end
            elsif !client.running && startable?(lang_str, client)
              apply_start(lang_str, client, generation, recovering)
            else
              true
            end

          # A stop/dispose that won the race has already stopped the client;
          # never hand a disposed instance back to the caller.
          published ? client : nil
        end
      end

      def apply_start(lang, client, generation, recovering)
        start_guard = @context_binding.register_start_disposable(lang, client)
        if start_with_timeout(client)
          publish_started_client(lang, client, generation, register: true)
        else
          restart_failed(lang, client, reason: recovering ? "LSP server restart failed for '#{lang}'" : nil)
          publish_client_state(lang, client, generation)
        end
      ensure
        @context_binding.unregister_start_disposable(start_guard)
      end

      # Publish a client that just handshook, then register its coeffect. A
      # stop/dispose that bumped the generation while we were starting wins:
      # the obsolete client is stopped outside the state lock and never
      # published.
      def publish_started_client(lang, client, generation, register: false)
        published = @monitor.synchronize do
          next false unless @disposal_generation[lang] == generation

          @clients[lang] = client
          true
        end
        unless published
          stop_client_safely(client)
          return false
        end

        # Coeffect registration takes the runtime context's monitor; never
        # hold the state lock across it (context disposal may call back into
        # this manager).
        start_succeeded(lang, client) if register
        true
      end

      # Publish an idle/failed client (matching the historical behaviour of
      # storing the provisioned client even when it never started).
      def publish_client_state(lang, client, generation)
        published = @monitor.synchronize do
          next false unless @disposal_generation[lang] == generation

          @clients[lang] = client
          true
        end
        stop_client_safely(client) unless published
        published
      end

      def startable?(lang, client) = client.available? && auto_start? && !circuit_open?(lang)
      def auto_start? = Rubik::Config.get(@config, "lsp.auto_start", true)
      def remember_recovery_error(lang, message) = @monitor.synchronize { @recovery_errors[lang] = message }

      def recovery_message(lang)
        if circuit_open?(lang)
          "LSP server restart for '#{lang}' is blocked by the circuit breaker"
        elsif !auto_start?
          "LSP server restart for '#{lang}' is disabled"
        else
          "LSP server restart failed for '#{lang}': server unavailable"
        end
      end

      # Shared failure path for the restart branches: count the crash, drop the
      # registration and (optionally) the stored client, and record the
      # recovery error shown to later callers — all under the short state lock.
      # The client teardown runs OUTSIDE the state lock (issue #716); callers
      # hold the language lock so a concurrent stop still orders after us.
      def restart_failed(lang, client, reason: nil, drop_stored: false, unregister: true)
        unregistered = @monitor.synchronize do
          record_crash(lang)
          @clients.delete(lang) if drop_stored && @clients[lang].equal?(client)
          @recovery_errors[lang] = reason if reason
          unregister
        end
        unregister_client(lang) if unregistered
        stop_client_safely(client)
      end

      def start_succeeded(lang, client)
        @breaker.note_healthy_start(lang)
        @monitor.synchronize { @recovery_errors.delete(lang) }
        @context_binding.register_client_guarded(lang, client)
      end

      def client_dead?(client)
        (client.running && client.respond_to?(:alive?) && !client.alive?) ||
          (client.respond_to?(:crashed?) && client.crashed?)
      end

      def register_client(lang, client) = @context_binding.register_client(lang, client)
      def unregister_client(lang) = @context_binding.unregister_client(lang)
      def dispose_client(lang) = @context_binding.dispose_client(lang)
      def effective_context = @context || @runtime_manager&.context

      # The real Client accepts the handshake deadline as a keyword; older
      # duck-typed clients and test doubles expose a zero-arity start.
      def start_with_timeout(client)
        parameters = begin
          client.method(:start).parameters
        rescue NameError
          nil
        end
        accepts_timeout = parameters.nil? || parameters.any? do |kind, name|
          kind == :keyrest || ([:key, :keyreq].include?(kind) && name == :initialize_timeout)
        end
        accepts_timeout ? client.start(initialize_timeout: initialize_timeout) : client.start
      end

      def initialize_timeout
        value = Rubik::Config.get(@config, "lsp.initialize_timeout", 30)
        value.is_a?(Numeric) && value.positive? ? value : 30
      end

      def stop_client_safely(client)
        client.stop
      rescue StandardError
        nil
      end

      def monotonic_now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

      # :nodoc: test observability seam — true only while the calling thread
      # holds the short state lock. Concurrency tests use it to prove teardown
      # runs outside the lock.
      def state_lock_held? = @monitor.mon_owned?

      def inactive_client_error(file_path, client)
        lang = client&.language || detect_language(file_path)
        error = @monitor.synchronize { @recovery_errors[lang] }
        error || "LSP not active for '#{file_path}'"
      end
    end
  end
end
