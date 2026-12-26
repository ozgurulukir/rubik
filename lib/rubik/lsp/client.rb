# frozen_string_literal: true

require_relative "../runtime/server_command"
require_relative "transport"
require_relative "document_store"
require_relative "document_sync"
require_relative "diagnostics"
require_relative "../platform"
require_relative "../log"

module Rubik
  module LSP
    class Client
      # Typed request failure. The class itself lives on the Transport (the
      # correlation registry that raises it moved there, issue #470); the
      # constant is aliased here so the public exception surface
      # (Rubik::LSP::Client::RequestError) is unchanged.
      RequestError = Transport::RequestError

      SERVERS = {
        "go" => "gopls",
        "rust" => "rust-analyzer",
        "zig" => "zls",
        "c" => "clangd",
        "cpp" => "clangd",
        "python" => "ruff server",
        "ruby" => "ruby-lsp",
        "typescript" => "typescript-language-server --stdio",
        "javascript" => "typescript-language-server --stdio",
        "bash" => "bash-language-server start",
        "crystal" => "crystalline",
        "gleam" => "gleam lsp",
        "vue" => "vue-language-server --stdio"
      }.freeze

      DIAGNOSTIC_PULL_TIMEOUT = Diagnostics::DIAGNOSTIC_PULL_TIMEOUT

      # Handshake deadline. Real servers on a cold or large workspace can
      # exceed five seconds, so the Manager passes the configured
      # `lsp.initialize_timeout` explicitly; this is the library fallback.
      DEFAULT_INITIALIZE_TIMEOUT = 30

      # The snapshot shape returned when no running client holds the
      # document — one home shared by Client rescue paths and the Manager's
      # inactive fallbacks, so the contract gains a key once, not 4×.
      UNAVAILABLE_SNAPSHOT = Diagnostics::UNAVAILABLE_SNAPSHOT

      attr_reader :language, :server_cmd, :root_dir, :server_capabilities,
                  :sync_capabilities, :command_error
      # The JSON-RPC transport delegate (issue #470), diagnostics delegate
      # (issue #1227), and document-sync delegate (issue #1228). Exposed
      # read-only as seams for focused unit tests and white-box injection;
      # the protocol API above remains the supported surface.
      attr_reader :transport, :diagnostics, :document_sync

      def initialize(language, root_dir: Dir.pwd, server_cmd: nil)
        @language = language.to_s.downcase
        @root_dir = Rubik::Platform.expand_path(root_dir)
        cmd = server_cmd || SERVERS[@language]
        @server_cmd = cmd
        @command_error = nil
        begin
          @server_argv = Rubik::Runtime::ServerCommand.argv(cmd)
        rescue ArgumentError => e
          # A config typo must become a diagnosis in the provisioner, not an
          # ArgumentError escaping hover/ensure_healthy! (issue #697).
          @command_error = e.message
          @server_argv = []
        end
        if ["typeprof", "typescript-language-server"].include?(File.basename(@server_argv.first.to_s)) && !@server_argv.include?("--stdio")
          @server_argv << "--stdio"
        elsif File.basename(@server_argv.first.to_s) == "solargraph" && !@server_argv.include?("stdio")
          @server_argv << "stdio"
        end
        # The transport owns spawn/reader/correlation (issue #470); it is
        # created first because the DocumentStore shares its mutex/condvar.
        @transport = Transport.new(
          root_dir: @root_dir,
          on_message: ->(msg) { handle_incoming_message(msg) }
        )
        @document_mutex = Mutex.new
        # The ONE acquisition rule for document state (see the invariant
        # documented on Rubik::LSP::DocumentStore): hold @document_mutex
        # across every @document_store call; the store takes the transport
        # mutex for the diagnostic hashes. Transport writes (@write_mutex)
        # may only happen inside those document_mutex regions, giving the
        # single legal order document_mutex -> write_mutex -> transport mutex.
        @document_store = DocumentStore.new(@transport.mutex, @transport.cv)
        @server_capabilities = {}
        @sync_capabilities = DocumentSync.normalize_sync_capabilities(nil)
        @document_sync = DocumentSync.new(
          document_store: @document_store,
          document_mutex: @document_mutex,
          root_dir: @root_dir,
          language: @language,
          alive: -> { alive? },
          running: -> { running },
          sync_capabilities: -> { @sync_capabilities },
          send_request: ->(method, params) { send_request(method, params) },
          send_notification: ->(method, params) { send_notification(method, params) },
          on_document_synced: ->(abs_path, version) { @diagnostics.trigger_pull_unlocked(abs_path, version) }
        )
        @diagnostics = Diagnostics.new(
          document_store: @document_store,
          document_mutex: @document_mutex,
          transport: @transport,
          alive: -> { alive? },
          normalize_path: ->(p) { @document_sync.normalized_document_path(p) },
          document_uri: ->(p) { @document_sync.document_uri(p) }
        )
      end

      def binary_name
        @server_argv.first
      end

      def available?
        bin = binary_name
        return false if bin.nil? || bin.empty?

        !resolved_binary(bin).nil?
      end

      def start(initialize_timeout: DEFAULT_INITIALIZE_TIMEOUT)
        return false unless available?

        stop if alive? || @transport.stale?

        @document_mutex.synchronize do
          @document_store.reset
        end
        @transport.reset_correlation
        @diagnostics.reset_pull_state!

        cmd_parts = @server_argv.dup
        bin = cmd_parts.first
        resolved_bin = resolved_binary(bin)
        return false unless resolved_bin

        cmd_parts[0] = resolved_bin if resolved_bin

        @transport.spawn(cmd_parts)

        root_uri = Rubik::Platform.to_file_uri(@root_dir)
        init_res = send_request("initialize", {
                                  processId: Process.pid,
                                  rootUri: root_uri,
                                  workspaceFolders: [
                                    { uri: root_uri, name: File.basename(@root_dir) }
                                  ],
                                  capabilities: {
                                    workspace: {
                                      workspaceFolders: true,
                                      configuration: true
                                    },
                                    textDocument: {
                                      hover: { contentFormat: ["markdown", "plaintext"] },
                                      synchronization: {
                                        dynamicRegistration: false,
                                        willSave: false,
                                        willSaveWaitUntil: false,
                                        didSave: true
                                      },
                                      definition: { dynamicRegistration: false },
                                      references: { dynamicRegistration: false },
                                      publishDiagnostics: { relatedInformation: true }
                                    }
                                  }
                                }, timeout: initialize_timeout)

        if init_res.nil?
          stop
          return false
        end

        @server_capabilities = init_res.is_a?(Hash) ? (init_res["capabilities"] || {}) : {}
        @sync_capabilities = normalize_sync_capabilities(@server_capabilities["textDocumentSync"])
        @diagnostics.configure_from_capabilities(@server_capabilities)
        unless send_notification("initialized", {})
          stop
          return false
        end
        @transport.mark_running
        init_res
      rescue StandardError => e
        # The handshake failure cause (bad server binary, protocol mismatch,
        # JSON parse error) is the only diagnostic an operator gets — never
        # discard it silently (log.rb doctrine: Log, not raw warn, in lib/).
        Rubik::Log.error(:lsp, "handshake failed: #{e.class}: #{e.message}")
        stop
        false
      end

      def alive?
        @transport.alive?
      end

      def running
        @transport.running
      end

      def crashed?
        @transport.crashed?
      end

      # PID of the spawned language server process (nil when not running).
      def server_pid
        @transport.server_pid
      end

      def stop
        return unless running || @transport.resources?

        begin
          if running
            send_request("shutdown", {}, timeout: 2)
            send_notification("exit", {})
          end
        rescue StandardError
          # A failed/wedged shutdown write is not a reason to leave the server
          # alive — bounded writes make this a deadline rather than a hang.
        ensure
          # Always retract the transport, even if an Interrupt/non-StandardError
          # unwinds the graceful shutdown: kill_tree is the only thing that can
          # unblock a writer parked on a full stdin pipe.
          @transport.shutdown
          @diagnostics.reset_pull_state!
        end
      end
      alias dispose stop

      def definition(file_path, line, character)
        @document_sync.position_request("textDocument/definition", file_path, line, character)
      end

      def references(file_path, line, character)
        @document_sync.position_request(
          "textDocument/references", file_path, line, character,
          context: { includeDeclaration: true }
        )
      end

      def hover(file_path, line, character)
        @document_sync.position_request("textDocument/hover", file_path, line, character)
      end

      def did_open(file_path, content, language_id = @language)
        @document_sync.did_open(file_path, content, language_id)
      end

      def did_change(file_path, content)
        @document_sync.did_change(file_path, content)
      end

      def did_close(file_path)
        @document_sync.did_close(file_path)
      end

      def did_save(file_path, content = nil)
        @document_sync.did_save(file_path, content)
      end

      def document_open?(file_path)
        @document_sync.document_open?(file_path)
      end

      def diagnostics_for(file_path)
        @diagnostics.diagnostics_for(file_path)
      end

      def all_diagnostics
        @diagnostics.all_diagnostics
      end

      def diagnostics_snapshot_for(file_path)
        @diagnostics.diagnostics_snapshot_for(file_path)
      end

      def wait_for_diagnostics(file_path, timeout: 0.2)
        @diagnostics.wait_for_diagnostics(file_path, timeout: timeout)
      end

      def all_diagnostic_snapshots
        @diagnostics.all_diagnostic_snapshots
      end

      def refresh_pending_diagnostic_snapshots
        @diagnostics.refresh_pending_diagnostic_snapshots
      end

      private

      # ---- Delegates to LSP::Diagnostics (issue #1227). These thin shims keep
      # ---- existing white-box `client.send(...)` tests working unchanged.
      def send_pull_diagnostics_unlocked(abs_path, version)
        @diagnostics.send_pull_diagnostics_unlocked(abs_path, version)
      end

      def apply_pull_diagnostics_result(abs_path, pulled_version, result, generation: nil)
        @diagnostics.apply_pull_diagnostics_result(abs_path, pulled_version, result, generation: generation)
      end

      def record_related_documents(related)
        @diagnostics.record_related_documents(related)
      end

      # ---- Delegates to the transport (issue #470). These thin shims keep
      # ---- the Client's internal call sites and per-instance test stubs
      # ---- working unchanged; the implementations live on Transport.
      def send_request(method, params, timeout: 5)
        @transport.send_request(method, params, timeout: timeout)
      end

      def wait_for_response(req_id, timeout: 5)
        @transport.wait_for_response(req_id, timeout: timeout)
      end

      def send_notification(method, params)
        @transport.send_notification(method, params)
      end

      def write_message(msg_hash)
        @transport.write_message(msg_hash)
      end

      def start_reader_thread
        @transport.start_reader_thread
      end

      def sanitized_spawn_env
        @transport.sanitized_spawn_env
      end

      # ---- Incoming message routing (protocol concern, stays on Client).

      def handle_incoming_message(msg)
        if msg.key?("method") && msg.key?("id")
          handle_server_request(msg)
        elsif msg.key?("id")
          @transport.correlate_response(msg)
        elsif msg["method"] == "textDocument/publishDiagnostics"
          @diagnostics.handle_publish_diagnostics(msg["params"])
        end
      end

      # ---- Delegates to LSP::DocumentSync (issue #1228). These thin shims keep
      # ---- existing white-box `client.send(...)` tests working unchanged.
      def normalized_document_path(file_path)
        @document_sync.normalized_document_path(file_path)
      end

      def document_uri(file_path)
        @document_sync.document_uri(file_path)
      end

      def utf16_length(text)
        @document_sync.utf16_length(text)
      end

      def normalize_sync_capabilities(value)
        @document_sync.normalize_sync_capabilities(value)
      end

      def resolved_binary(bin)
        if bin.include?("/") || (Rubik::Platform.windows? && bin.include?("\\"))
          path = File.expand_path(bin, @root_dir)
          return path if Rubik::Platform.executable_file?(path)

          return nil
        end

        Rubik::Platform.which(bin)
      end

      def handle_server_request(msg)
        case msg["method"]
        when "workspace/configuration"
          params = msg["params"]
          items = params.is_a?(Hash) && params["items"].is_a?(Array) ? params["items"] : []
          write_message({ jsonrpc: "2.0", id: msg["id"], result: items.map { {} } })
        when "client/registerCapability", "client/unregisterCapability"
          write_message({
                          jsonrpc: "2.0", id: msg["id"],
                          error: { code: -32_602, message: "Dynamic capability registration is not supported" }
                        })
        when "window/workDoneProgress/create"
          write_message({ jsonrpc: "2.0", id: msg["id"], result: nil })
        else
          write_message({
                          jsonrpc: "2.0", id: msg["id"],
                          error: { code: -32_601, message: "Method not found: #{msg['method']}" }
                        })
        end
      end
    end
  end
end
