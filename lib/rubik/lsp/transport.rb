# frozen_string_literal: true

require "open3"
require "json"
require_relative "../errors"
require_relative "../platform"
require_relative "../log"
require_relative "transport/read_framer"
require_relative "transport/correlation"
require_relative "transport/message_writer"

module Rubik
  module LSP
    # JSON-RPC-over-stdio transport for LSP::Client (issue #470). Owns the
    # generic plumbing that has nothing to do with the LSP protocol:
    #
    # * process spawn/teardown (Open3 popen3, stderr drain, kill tree),
    # * the reader thread and its byte-exact Content-Length framing (ReadFramer),
    # * the request/response correlation registry (Correlation) guarded by
    #   @mutex + @cv,
    # * thread-safe framed writes (MessageWriter) guarded by @write_mutex.
    #
    # Protocol concerns (the initialize handshake, document sync, diagnostics
    # routing, server-request handling) stay in Client, which delegates the
    # plumbing here and receives every non-response incoming message through
    # the on_message callback. stop (shutdown) remains the exact inverse of
    # start (spawn): every resource the transport opens is retracted in LIFO
    # order, and a failing inverse never aborts the unwind.
    class Transport
      class RequestError < Rubik::Error
        attr_reader :reason

        def initialize(reason, message)
          @reason = reason
          super(message)
        end
      end

      WRITE_TIMEOUT = MessageWriter::WRITE_TIMEOUT
      MAX_FRAME_SIZE = ReadFramer::MAX_FRAME_SIZE
      BODY_READ_TIMEOUT = ReadFramer::BODY_READ_TIMEOUT
      HEADER_READ_TIMEOUT = ReadFramer::HEADER_READ_TIMEOUT
      BODY_READ_CHUNK = ReadFramer::BODY_READ_CHUNK

      attr_reader :mutex, :cv, :running

      def initialize(root_dir:, on_message:)
        @root_dir = root_dir
        @on_message = on_message
        @running = false
        @crashed = false
        @req_id = 0
        @stdin = nil
        @stdout = nil
        @stderr = nil
        @wait_thr = nil
        @server_identity = nil
        @reader_thr = nil
        @stderr_drain = nil
        @reader_alive = false
        @mutex = Mutex.new
        @write_mutex = Mutex.new
        @cv = ConditionVariable.new
        @responses = {}
        @pending_requests = {}
        @reader_failure = nil
        @read_framer = build_read_framer
        @correlation = build_correlation
        @message_writer = build_message_writer
      end

      # Spawn the server process for +argv+ (already resolved to an absolute
      # binary by the caller), install the reader thread and the stderr
      # drain. Returns true; all failures raise and are handled by the
      # caller's handshake rescue.
      def spawn(argv)
        @stdin, @stdout, @stderr, @wait_thr = Open3.popen3(sanitized_spawn_env, *argv, chdir: @root_dir)
        @server_identity = Rubik::Platform.process_identity(@wait_thr.pid)
        # Binary mode: LSP framing is byte-exact. Text-mode pipes on Windows
        # translate CRLF→LF on read, so Content-Length counts and read(len)
        # disagree and the JSON body arrives truncated (the reader's old
        # silent rescue-then-break hid this — no real server was ever
        # spawned in tests).
        @stdin.binmode
        @stdout.binmode
        @running = false
        @crashed = false
        @reader_alive = false

        start_reader_thread
        # An unread stderr pipe fills its OS buffer (~64KB) and blocks the
        # server itself mid-write; drain continuously, discard content.
        @stderr_drain = Rubik::Platform::IoDrain.start(@stderr)
        true
      end

      # Called by Client after a successful initialize handshake; only then
      # does alive? report true (mirrors the pre-extraction @running = true).
      def mark_running
        @running = true
      end

      def crashed?
        @crashed == true
      end

      def alive?
        return false unless @running
        return false unless @reader_alive

        if @wait_thr
          return false unless @wait_thr.alive?
          return false if @stdin&.closed? || @stdout&.closed?
        end

        true
      end

      # True when a previous spawn left live plumbing that stop must retract
      # before a new spawn (the `@wait_thr&.alive? || @reader_alive` half of
      # Client#start's stop-if condition).
      def stale?
        @wait_thr&.alive? || @reader_alive
      end

      # True when any teardown-able resource exists (the stop guard).
      def resources?
        @wait_thr || @reader_thr
      end

      # PID of the spawned server process, nil when nothing was spawned.
      def server_pid
        @wait_thr&.pid
      end

      # Clear correlation state before a (re)start. Also rewinds the request
      # id counter, mirroring the pre-extraction start() behavior.
      def reset_correlation
        @correlation.reset
      end

      # Full teardown: retract every resource in LIFO order — stderr drain,
      # reader thread, pipes, then the server process tree. A failing
      # inverse must never abort the unwind (half-unwound transport state is
      # worse than a failed close).
      def shutdown
        @running = false
        @crashed = false
        @reader_alive = false
        # Drain first: its thread may be blocked in gets on @stderr.
        @stderr_drain&.stop
        @stderr_drain = nil
        begin
          @reader_thr&.kill
        rescue StandardError
          nil
        end

        [@stdin, @stdout, @stderr].each do |io|
          io.close
        rescue StandardError
          nil
        end

        begin
          @reader_thr&.join(0.5)
          @reader_thr = nil
        rescue StandardError
          nil
        end
        return unless @wait_thr&.alive?

        Rubik::Platform.kill_tree(@wait_thr.pid, identity: @server_identity)
        begin
          @wait_thr.join
        rescue StandardError
          nil
        end
      end

      def send_request(method, params, timeout: 5)
        @correlation.send_request(method, params, timeout: timeout)
      end

      def wait_for_response(req_id, timeout: 5)
        @correlation.wait_for_response(req_id, timeout: timeout)
      end

      def send_notification(method, params)
        msg = {
          jsonrpc: "2.0",
          method: method,
          params: params
        }
        write_message(msg)
      end

      def write_message(msg_hash)
        @message_writer.write_message(msg_hash)
      end

      # Single source for the write deadline; overridable in tests so a
      # non-draining pipe can be exercised without waiting the full 5s.
      def write_timeout
        WRITE_TIMEOUT
      end

      def correlate_response(msg)
        @correlation.correlate_response(msg)
      end

      # Language servers execute project code (e.g. typescript-language-server
      # loads a repo's config/plugins), so an untrusted repository must not
      # inherit host credentials. Shared scrub list with TaskManager, the
      # sandbox driver and MCP stdio (issue #697).
      def sanitized_spawn_env
        Rubik::Platform.credential_free_env
      end

      # Starts (or restarts) the framing reader thread. Public because the
      # spawn phase and the test seam both drive it directly.
      def start_reader_thread
        @reader_alive = true
        @reader_thr = Thread.new do
          while (@running || @reader_alive) && @stdout && !@stdout.closed?
            begin
              body = @read_framer.read_frame
              break unless body

              begin
                parsed = JSON.parse(body)
                dispatch(parsed)
              rescue StandardError => e
                Rubik::Log.warn(:lsp, "Failed to handle message: #{e.class}: #{e.message}")
              end
            rescue IOError, Errno::EPIPE, Errno::ECONNRESET
              break
            rescue StandardError => e
              Rubik::Log.warn(:lsp, "Reader loop error: #{e.class}: #{e.message}")
              next
            end
          end
        ensure
          @mutex.synchronize do
            @crashed = true if @running
            @reader_alive = false
            @running = false
            @reader_failure ||= "LSP response reader stopped before completing the request"
            @cv.broadcast
          end
        end
      end

      private

      def build_read_framer
        ReadFramer.new(
          stdout: -> { @stdout },
          on_failure: ->(message) { record_reader_failure(message) },
          reader_failed: -> { @reader_failure },
          header_timeout: -> { header_read_timeout },
          body_timeout: -> { body_read_timeout }
        )
      end

      def build_correlation
        Correlation.new(
          mutex: @mutex,
          cond_var: @cv,
          responses: @responses,
          pending_requests: @pending_requests,
          next_req_id: -> { @req_id += 1 },
          reset_req_id: -> { @req_id = 0 },
          reader_failure: -> { @reader_failure },
          clear_reader_failure: -> { @reader_failure = nil },
          write_message: ->(msg) { write_message(msg) },
          send_notification: ->(method, params) { send_notification(method, params) },
          error_class: RequestError
        )
      end

      def build_message_writer
        MessageWriter.new(
          stdin: -> { @stdin },
          write_mutex: @write_mutex,
          write_timeout: -> { write_timeout },
          on_write_failure: ->(message) { handle_write_failure(message) }
        )
      end

      def handle_write_failure(message)
        @mutex.synchronize do
          @reader_failure ||= message
          @running = false
          @crashed = true if @wait_thr
          @cv.broadcast
        end
      end

      def read_header_line_with_deadline
        @read_framer.read_header_line_with_deadline
      end

      # Single source for the header deadline; overridable in tests so a
      # stalled header can be exercised without waiting the full 5s.
      def header_read_timeout
        HEADER_READ_TIMEOUT
      end

      def read_body_with_deadline(length)
        @read_framer.read_body_with_deadline(length)
      end

      def record_reader_failure(message)
        @mutex.synchronize do
          next if @reader_failure

          @reader_failure = message
        end
      end

      # Single source for the body deadline; overridable in tests so a stalled
      # pipe can be exercised without waiting the full 5s.
      def body_read_timeout
        BODY_READ_TIMEOUT
      end

      # Responses are correlated inside the transport; every other message
      # (server requests, notifications such as publishDiagnostics) is
      # protocol and goes to the Client via the on_message callback.
      def dispatch(msg)
        if msg.key?("id") && !msg.key?("method")
          correlate_response(msg)
        else
          @on_message.call(msg)
        end
      end
    end
  end
end
