# frozen_string_literal: true

require "json"
require "uri"
require_relative "../runtime/server_command"
require_relative "transport"
require_relative "document_store"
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
      # The JSON-RPC transport delegate (issue #470) and diagnostics delegate
      # (issue #1227). Exposed read-only as seams for focused unit tests and
      # white-box injection; the protocol API above remains the supported surface.
      attr_reader :transport, :diagnostics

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
        @sync_capabilities = {
          source: :not_advertised, open_close: false, change: 0,
          save: false, include_text: false
        }.freeze
        @diagnostics = Diagnostics.new(
          document_store: @document_store,
          document_mutex: @document_mutex,
          transport: @transport,
          alive: -> { alive? },
          normalize_path: ->(p) { normalized_document_path(p) },
          document_uri: ->(p) { document_uri(p) }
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
        position_request("textDocument/definition", file_path, line, character)
      end

      def references(file_path, line, character)
        position_request(
          "textDocument/references", file_path, line, character,
          context: { includeDeclaration: true }
        )
      end

      def hover(file_path, line, character)
        position_request("textDocument/hover", file_path, line, character)
      end

      def did_open(file_path, content, language_id = @language)
        return false unless alive? && @sync_capabilities[:open_close]

        abs_path = normalized_document_path(file_path)
        @document_mutex.synchronize do
          if @document_store.open?(abs_path)
            return true if @document_store.content_for(abs_path) == content

            return send_document_change_unlocked(abs_path, content)
          end

          send_document_open_unlocked(abs_path, content, language_id)
        end
      rescue StandardError => e
        Rubik::Log.warn(:lsp, "did_open failed for #{file_path}: #{e.class}: #{e.message}")
        false
      end

      def did_change(file_path, content)
        return false unless alive?

        abs_path = normalized_document_path(file_path)
        @document_mutex.synchronize do
          # An unknown document needs a didOpen, not a delta (issue #1006).
          return send_document_open_unlocked(abs_path, content) unless @document_store.open?(abs_path)

          send_document_change_unlocked(abs_path, content)
        end
      rescue StandardError => e
        Rubik::Log.warn(:lsp, "did_change failed for #{file_path}: #{e.class}: #{e.message}")
        false
      end

      def did_close(file_path)
        return false unless running && @sync_capabilities[:open_close]

        abs_path = normalized_document_path(file_path)
        @document_mutex.synchronize do
          return false unless @document_store.open?(abs_path)

          @document_store.commit(abs_path) do
            @document_store.evict(abs_path)
            send_notification("textDocument/didClose", {
                                textDocument: { uri: document_uri(abs_path) }
                              })
          end
        end
      rescue StandardError => e
        Rubik::Log.warn(:lsp, "did_close failed for #{file_path}: #{e.class}: #{e.message}")
        false
      end

      def did_save(file_path, content = nil)
        return false unless alive? && @sync_capabilities[:save]
        return false if @sync_capabilities[:include_text] && content.nil?

        abs_path = normalized_document_path(file_path)
        params = { textDocument: { uri: document_uri(abs_path) } }
        params[:text] = content if @sync_capabilities[:include_text] && !content.nil?
        send_notification("textDocument/didSave", params)
      rescue StandardError => e
        Rubik::Log.warn(:lsp, "did_save failed for #{file_path}: #{e.class}: #{e.message}")
        false
      end

      def document_open?(file_path)
        return false if file_path.nil? || file_path.to_s.strip.empty?

        abs_path = normalized_document_path(file_path)
        @document_mutex.synchronize { @document_store.open?(abs_path) }
      rescue ArgumentError
        false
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

      def normalized_document_path(file_path)
        raise ArgumentError, "file_path cannot be nil or empty" if file_path.nil? || file_path.to_s.strip.empty?

        return normalize_windows_document_path(file_path) if windows_document_path?(file_path) || windows_document_path?(@root_dir)

        path = Rubik::Platform.expand_path(file_path, @root_dir)
        Rubik::Platform.normalize_path(path)
      end

      def windows_document_path?(path)
        path.to_s.match?(%r{\A[A-Za-z]:[\\/]}) || path.to_s.start_with?("\\\\")
      end

      def normalize_windows_document_path(file_path)
        raw = file_path.to_s.tr("\\", "/")
        root = @root_dir.to_s.tr("\\", "/")
        combined = if raw.match?(%r{\A[A-Za-z]:/}) || raw.start_with?("//")
                     raw
                   else
                     "#{root}/#{raw}"
                   end

        prefix = combined.match(%r{\A([A-Za-z]:|//[^/]+/[^/]+)})&.[](1)
        segments = combined.delete_prefix(prefix.to_s).split("/").each_with_object([]) do |segment, result|
          next if segment.empty? || segment == "."

          segment == ".." ? result.pop : result << segment
        end
        [prefix, *segments].compact.reject(&:empty?).join("/").downcase
      end

      # The collapsed positional query (issue #406): definition, references
      # and hover differ only in the LSP method string (references adds the
      # includeDeclaration context). Adding typeDefinition/implementation is
      # a one-line public wrapper around this helper.
      # +line+ and +character+ arrive as ZERO-BASED Ruby character offsets
      # (the tools subtract 1 from their 1-based UI coordinates). LSP
      # Positions count UTF-16 code units, so the character offset is
      # converted when the open document's line text is available.
      def position_request(method, file_path, line, character, extra_params = {})
        return { ok: false, error: "LSP server not running" } unless alive?

        params = {
          textDocument: { uri: document_uri(file_path) },
          position: { line: line, character: lsp_character(file_path, line, character) }
        }.merge(extra_params)
        res = send_request(method, params)

        { ok: true, result: res }
      rescue StandardError => e
        { ok: false, error: e.message }
      end

      # Converts a zero-based Ruby character column to the UTF-16 code-unit
      # offset the LSP wire format requires. Without the open document text
      # there is nothing to convert, so the caller's value is passed through.
      def lsp_character(file_path, line, character)
        offset = character.to_i
        return offset unless offset.positive?

        content = @document_mutex.synchronize do
          @document_store.content_for(normalized_document_path(file_path))
        end
        return offset if content.nil?

        text = content.to_s.split(/\r\n|\n|\r/, -1)[line.to_i]
        text ? utf16_length(text[0, offset]) : offset
      end

      def resolved_binary(bin)
        if bin.include?("/") || (Rubik::Platform.windows? && bin.include?("\\"))
          path = File.expand_path(bin, @root_dir)
          return path if Rubik::Platform.executable_file?(path)

          return nil
        end

        Rubik::Platform.which(bin)
      end

      # Shared didOpen transition; callers hold @document_mutex. A failed
      # send restores the pre-transition snapshot (issue #1006).
      def send_document_open_unlocked(abs_path, content, language_id = @language)
        return false unless alive? && @sync_capabilities[:open_close]

        @document_store.commit(abs_path) do
          version = @document_store.next_version
          @document_store.stage_version(abs_path, content, version)
          sent = send_notification("textDocument/didOpen", {
                                     textDocument: {
                                       uri: document_uri(abs_path),
                                       languageId: language_id.to_s,
                                       version: version,
                                       text: content
                                     }
                                   })
          @diagnostics.trigger_pull_unlocked(abs_path, version) if sent
          Rubik::Log.warn(:lsp, "didOpen write failed for #{abs_path}; document not synced") unless sent
          sent
        end
      end

      def send_document_change_unlocked(abs_path, content)
        return false unless @sync_capabilities[:change].to_i.positive?
        return false unless @document_store.open?(abs_path)
        return true if @document_store.content_for(abs_path) == content

        old_content = @document_store.content_for(abs_path)
        @document_store.commit(abs_path) do
          version = @document_store.next_version
          @document_store.stage_version(abs_path, content, version)
          sent = send_notification("textDocument/didChange", {
                                     textDocument: {
                                       uri: document_uri(abs_path),
                                       version: version
                                     },
                                     contentChanges: build_content_changes(old_content, content)
                                   })
          @diagnostics.trigger_pull_unlocked(abs_path, version) if sent
          sent
        end
      end

      # Spec 3.17: Full sync (kind 1) replaces the whole document with a
      # range-less change event. Incremental sync (kind 2) REQUIRES a range —
      # a range-less event is invalid there, and servers that honor the spec
      # (e.g. ruby-lsp, the default ruby server, or typeprof as a fallback)
      # drop or misapply it. For incremental servers we send ONE edit spanning the
      # entire OLD document, which is semantically a full replacement but
      # structurally spec-valid.
      # Character offsets are UTF-16 code units per the LSP spec.
      def build_content_changes(old_content, new_content)
        return [{ text: new_content }] unless @sync_capabilities[:change].to_i == 2
        return [{ text: new_content }] if old_content.nil?

        old_content = old_content.to_s
        [{
          range: {
            start: { line: 0, character: 0 },
            end: end_position_for(old_content)
          },
          text: new_content
        }]
      end

      # LSP Position for the exclusive end of content: last line index and
      # the line's length in UTF-16 code units (the spec's offset unit —
      # Ruby String#length counts characters, which diverges for astral-plane
      # code points that encode as surrogate pairs). Empty or nil content
      # resolves to line 0 character 0 (preventing invalid negative line indices).
      def end_position_for(content)
        return { line: 0, character: 0 } if content.nil? || content.empty?

        lines = content.split(/\r\n|\n|\r/, -1)
        last_line = [lines.length - 1, 0].max
        last_text = lines.last.to_s
        { line: last_line, character: utf16_length(last_text) }
      end

      def utf16_length(text)
        str = text.to_s
        str = str.encode("UTF-16LE", invalid: :replace, undef: :replace) unless str.encoding == Encoding::UTF_16LE
        str.bytesize / 2
      rescue StandardError
        text.to_s.length
      end

      def normalize_sync_capabilities(value)
        case value
        when Numeric
          change = value.to_i.clamp(0, 2)
          {
            source: :legacy_numeric,
            open_close: change.positive?,
            change: change,
            save: false,
            include_text: false
          }.freeze
        when Hash
          save = value["save"]
          change = (value["change"] || 0).to_i.clamp(0, 2)
          open_close = value.key?("openClose") ? (value["openClose"] == true) : change.positive?
          {
            source: :options,
            open_close: open_close,
            change: change,
            save: !save.nil? && save != false,
            include_text: save.is_a?(Hash) && save["includeText"] == true
          }.freeze
        else
          {
            source: :not_advertised,
            open_close: false,
            change: 0,
            save: false,
            include_text: false
          }.freeze
        end
      end

      def document_uri(file_path)
        Rubik::Platform.to_file_uri(normalized_document_path(file_path))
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
                          jsonrpc: "2.0",
                          id: msg["id"],
                          error: { code: -32_601, message: "Method not found: #{msg['method']}" }
                        })
        end
      end
    end
  end
end
