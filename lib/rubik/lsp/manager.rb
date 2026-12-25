# frozen_string_literal: true

require "monitor"
require_relative "client"
require_relative "circuit_breaker"
require_relative "client_provisioner"
require_relative "../runtime/server_command"
require_relative "../config_reader"
require_relative "../runtime/context"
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
        # Short-hold state lock. It guards the mutable registry hashes below
        # and is NEVER held across a client handshake/stop, provisioning, or
        # client diagnostics call (issue #716). Per-language Mutexes serialize
        # start/stop for a single language; the state lock handles the shared
        # registry. Lock order is always language lock -> @monitor -> breaker
        # (leaf, own lock) — never the reverse.
        @monitor = Monitor.new
        @language_locks = {}
        # Bumped whenever a language is stopped or disposed. A start captures
        # the token before handshaking and refuses to publish if it changed,
        # so a stop that races a start cannot leave an orphaned server.
        @disposal_generation = Hash.new(0)
      end

      # Per-language crash history (live hash from the CircuitBreaker).
      def crash_stats
        @breaker.crash_stats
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

          start_guard = register_start_disposable(lang_str, client)
          begin
            started = start_with_timeout(client)
            return { ok: false, error: "LSP server for '#{lang_str}' was stopped while starting" } unless publish_started_client(lang_str, client, generation)

            if started
              reset_circuit!(lang_str)
              @monitor.synchronize { @recovery_errors.delete(lang_str) }
              register_client_guarded(lang_str, client)
              { ok: true, message: "Started LSP server for '#{lang_str}' (#{Rubik::Runtime::ServerCommand.display(client.server_cmd)})" }
            else
              restart_failed(lang_str, client, drop_stored: true)
              failure = Runtime::DiagnosticEngine.diagnose(
                cmd: Rubik::Runtime::ServerCommand.display(client.server_cmd),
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
          ensure
            unregister_start_disposable(start_guard)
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
        snapshot_clients.each do |client|
          next unless client.running

          result.merge!(client.all_diagnostics)
        end
        result
      end

      def all_diagnostic_snapshots
        result = {}
        snapshot_clients.each do |client|
          next unless client.running

          result.merge!(client.all_diagnostic_snapshots)
        end
        result
      end

      # Re-issues textDocument/diagnostic pulls for every document still
      # pending (issue #583). Delegates per client; bounded by the client's
      # pull timeout so this can never hang the caller.
      def refresh_pending_diagnostic_snapshots
        snapshot_clients.each do |client|
          next unless client.running

          client.refresh_pending_diagnostic_snapshots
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
        # Snapshot the registry so a hung handshake for one language cannot
        # block status rendering for the others (issue #716).
        snapshot = @monitor.synchronize { @clients.dup }
        client_statuses = {}
        Client::SERVERS.each do |lang, def_cmd|
          cmd = Rubik::Config.get(@config, "lsp.servers.#{lang}", nil) || def_cmd
          active_c = snapshot[lang]
          # A malformed configured command is a real error, not a reason to
          # advertise a probed fallback as "available" (issue #697).
          config_error = begin
            Rubik::Runtime::ServerCommand.argv(cmd)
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
            server_cmd: Rubik::Runtime::ServerCommand.display(cmd),
            probed_cmd: probed,
            available: avail || (!config_error && !probed.nil?),
            config_error: config_error,
            running: active_c&.running || false,
            diagnostics_count: active_c ? active_c.all_diagnostics.values.flatten.size : 0,
            diagnostics_pending_count: active_c ? active_c.all_diagnostic_snapshots.values.count { |s| s[:state] == :pending } : 0
          }
        end

        {
          enabled: enabled?,
          auto_diagnostics: auto_diagnostics?,
          servers: client_statuses
        }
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

      # Shared start path for both the fresh-provision and existing-client
      # branches. On success the client is published and registered under the
      # short state lock; on failure the crash bookkeeping runs under the state
      # lock and the teardown (`stop`) happens outside it.
      def apply_start(lang, client, generation, recovering)
        start_guard = register_start_disposable(lang, client)
        if start_with_timeout(client)
          publish_started_client(lang, client, generation, register: true)
        else
          restart_failed(lang, client, reason: recovering ? "LSP server restart failed for '#{lang}'" : nil)
          publish_client_state(lang, client, generation)
        end
      ensure
        unregister_start_disposable(start_guard)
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

      def startable?(lang, client)
        client.available? && auto_start? && !circuit_open?(lang)
      end

      def auto_start?
        Rubik::Config.get(@config, "lsp.auto_start", true)
      end

      def remember_recovery_error(lang, message)
        @monitor.synchronize { @recovery_errors[lang] = message }
      end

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

      # Success path counterpart of restart_failed. Coeffect calls run outside
      # the state lock; only the recovery-error bookkeeping is synchronised.
      def start_succeeded(lang, client)
        @breaker.note_healthy_start(lang)
        @monitor.synchronize { @recovery_errors.delete(lang) }
        register_client_guarded(lang, client)
      end

      def client_dead?(client)
        (client.running && client.respond_to?(:alive?) && !client.alive?) ||
          (client.respond_to?(:crashed?) && client.crashed?)
      end

      # Caller holds the language lock (start/stop for this language are
      # serialised). Context calls run outside @monitor so the context's own
      # disposal monitor can never invert the lock order.
      def register_client(lang, client)
        lang_str = lang.to_s.downcase
        effective_ctx = effective_context
        return unless effective_ctx

        effective_ctx.provide("lsp:#{lang_str}", client)
        return if @monitor.synchronize { @registered_disposable_langs[lang_str] == effective_ctx.object_id }

        # Latch-free disposal: a sealed context may run this inverse on the
        # very thread that already holds this language's lock mid-start, so it
        # must not take the language lock (Ruby Mutex is not reentrant).
        inverse = effective_ctx.register_disposable { dispose_client(lang_str) }
        @monitor.synchronize do
          @registered_disposable_langs[lang_str] = effective_ctx.object_id
          @client_inverses[lang_str] = inverse
        end
      end

      def unregister_client(lang)
        lang_str = lang.to_s.downcase
        inverse = @monitor.synchronize do
          @registered_disposable_langs.delete(lang_str)
          @client_inverses.delete(lang_str)
        end
        effective_ctx = effective_context
        return unless effective_ctx

        effective_ctx.unprovide("lsp:#{lang_str}") if effective_ctx.respond_to?(:unprovide)
        effective_ctx.unregister_disposable(inverse) if inverse && effective_ctx.respond_to?(:unregister_disposable)
      end

      # Context-disposal teardown. Deliberately does NOT take the language lock
      # (see the registration site): bumping the generation makes an in-flight
      # start detect the disposal and stop its own late client.
      def dispose_client(lang)
        lang_str = lang.to_s.downcase
        client = @monitor.synchronize do
          current = @clients[lang_str]
          @disposal_generation[lang_str] += 1
          @clients.delete(lang_str) if current
          # The whole context is being disposed; do not call back into it.
          @registered_disposable_langs.delete(lang_str)
          @client_inverses.delete(lang_str)
          current
        end
        stop_client_safely(client) if client
      end

      def effective_context
        @context || @runtime_manager&.context
      end

      # Covers the window before register_client installs the permanent
      # context inverse: a disposal during the very first handshake must stop
      # the child process instead of orphaning it. Removed after start.
      def register_start_disposable(_lang, client)
        effective_context&.on_dispose { stop_client_safely(client) }
      end

      def unregister_start_disposable(inverse)
        effective_context&.unregister_disposable(inverse) if inverse
      end

      def register_client_guarded(lang, client)
        register_client(lang, client)
      rescue Rubik::Runtime::ContextDisposedError
        drop_client(lang, client)
        stop_client_safely(client)
        raise
      end

      def drop_client(lang, client)
        @monitor.synchronize { @clients.delete(lang) if @clients[lang].equal?(client) }
      end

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

      def monotonic_now
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end

      # :nodoc: test observability seam — true only while the calling thread
      # holds the short state lock. Concurrency tests use it to prove teardown
      # runs outside the lock.
      def state_lock_held?
        @monitor.mon_owned?
      end

      def inactive_client_error(file_path, client)
        lang = client&.language || detect_language(file_path)
        error = @monitor.synchronize { @recovery_errors[lang] }
        error || "LSP not active for '#{file_path}'"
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
