# frozen_string_literal: true

require "monitor"
require "json"
require_relative "../errors"
require_relative "../../log"
require_relative "../../platform"
require_relative "../../security/guard"
require_relative "stdio_spawner"
require_relative "stdio_line_framer"
require_relative "stdio_inbound"

module Rubik
  module MCP
    module Transport
      class Stdio
        STDERR_TAIL_LINES = 20
        # Upper bound on a single stdin write; Platform.write_until turns a
        # stalled server pipe into Errno::EPIPE instead of deadlocking.
        STDIN_WRITE_TIMEOUT = 5.0
        MAX_STDOUT_LINE_BYTES = StdioLineFramer::MAX_STDOUT_LINE_BYTES
        SERVER_REQUEST_ERROR_CODE = StdioInbound::SERVER_REQUEST_ERROR_CODE
        OVERSIZED_LINE_ERROR_CODE = StdioLineFramer::OVERSIZED_LINE_ERROR_CODE
        TOOLS_LIST_CHANGED = StdioInbound::TOOLS_LIST_CHANGED

        attr_reader :command, :args, :env, :inherit_env, :root_dir, :running, :wait_thr
        attr_accessor :on_notification

        def initialize(command, args: [], env: {}, inherit_env: true, root_dir: Dir.pwd, guard: nil)
          @command = command
          @args = Array(args).map(&:to_s)
          @env = env || {}
          @inherit_env = self.class.coerce_inherit_env(inherit_env)
          @root_dir = File.expand_path(root_dir)
          @guard = guard || Rubik::Security::Guard.new
          @running = false
          @req_id = 0
          @stdin = nil
          @stdout = nil
          @stderr = nil
          @wait_thr = nil
          @reader_thr = nil
          @stderr_thr = nil
          @stderr_mutex = Mutex.new
          @stderr_tail = []
          @mutex = Mutex.new
          # Serializes open/close; @write_mutex is separate so a stalled write
          # never blocks teardown or response delivery.
          @lifecycle_monitor = Monitor.new
          @write_mutex = Mutex.new
          @cv = ConditionVariable.new
          @responses = {}
          @closed = false
          @close_complete = false
          @generation = 0
          @child_identity = nil
          @pending_requests = Set.new
          @spawner = StdioSpawner.new(
            command: @command, args: @args, env: @env,
            inherit_env: @inherit_env, root_dir: @root_dir, guard: @guard
          )
          @inbound = StdioInbound.new(
            mutex: -> { @mutex }, pending_requests: -> { @pending_requests },
            responses: -> { @responses }, cond_var: -> { @cv },
            notification_handler: -> { @on_notification },
            write_message: ->(reply) { write_message(reply) }
          )
        end

        def open
          @lifecycle_monitor.synchronize do
            return if running?

            # Reap any lingering FDs/threads from a child that exited on its own.
            close if @wait_thr || @reader_thr || @stderr_thr

            result = @spawner.spawn
            @stdin = result.stdin
            @stdout = result.stdout
            @stderr = result.stderr
            @wait_thr = result.wait_thr
            @child_identity = result.child_identity

            @mutex.synchronize do
              @running = true
              @closed = false
              @close_complete = false
              @generation += 1
              @req_id = 0
              @responses.clear
              @pending_requests.clear
            end
            @stderr_mutex.synchronize { @stderr_tail.clear }

            start_stderr_thread
            start_reader_thread
            self
          end
        end
        alias start open

        def verify_spawn_argv!(cmd_parts)
          @spawner.verify_spawn_argv!(cmd_parts)
        end

        def resolved_binary_name(path)
          @spawner.resolved_binary_name(path)
        end

        def send_request(method, params = {}, timeout: 10)
          raise ConnectionError, "MCP transport is not running" unless running? && @stdin

          req_id = @mutex.synchronize do
            @req_id += 1
            @pending_requests.add(@req_id)
            @pending_requests.add(@req_id.to_s)
            @req_id
          end

          msg = {
            "jsonrpc" => "2.0",
            "id" => req_id,
            "method" => method.to_s,
            "params" => params || {}
          }

          begin
            write_message(msg)
            wait_for_response(req_id, timeout: timeout)
          ensure
            @mutex.synchronize do
              @pending_requests.delete(req_id)
              @pending_requests.delete(req_id.to_s)
              @responses.delete(req_id)
              @responses.delete(req_id.to_s)
            end
          end
        end

        def send_notification(method, params = {})
          raise ConnectionError, "MCP transport is not running" unless @running && @stdin

          msg = {
            "jsonrpc" => "2.0",
            "method" => method.to_s,
            "params" => params || {}
          }

          write_message(msg)
        end

        def close
          @lifecycle_monitor.synchronize do
            # Never take @write_mutex here: killing the child unblocks any stalled writer.
            return if @close_complete

            child_died = false
            exited_pid = @wait_thr&.pid
            @mutex.synchronize do
              child_died = !@running
              @closed = true
              @running = false
            end

            current = Thread.current
            # Defer killing/joining self when close is called from reader/stderr (issue #746).
            kill_thread(@reader_thr) unless @reader_thr.nil? || @reader_thr.equal?(current)
            kill_thread(@stderr_thr) unless @stderr_thr.nil? || @stderr_thr.equal?(current)

            if @wait_thr&.alive?
              pid_to_kill = @wait_thr.pid
              Rubik::Platform.kill_tree(pid_to_kill, identity: @child_identity)
              join_thread(@wait_thr)

              if @wait_thr.alive?
                abandoned_waiter = @wait_thr
                Thread.new do
                  begin
                    abandoned_waiter.join(2.5)
                  rescue StandardError
                    nil
                  end
                  Rubik::Log.warn(:mcp, "abandoned child process pid #{pid_to_kill} did not exit within reaper window") if abandoned_waiter.alive?
                end
              end
            end
            @wait_thr = nil

            [@stdin, @stdout, @stderr].each do |io|
              io&.close unless io&.closed?
            rescue StandardError
              nil
            end

            unless @reader_thr.nil? || @reader_thr.equal?(current)
              join_thread(@reader_thr)
              @reader_thr = nil
            end

            unless @stderr_thr.nil? || @stderr_thr.equal?(current)
              join_thread(@stderr_thr)
              @stderr_thr = nil
            end

            if child_died
              hint = stderr_tail.last(5).join(" | ")[0, 512]
              Rubik::Log.warn(:mcp, "MCP child process (pid #{exited_pid}) had already exited; recent stderr: #{hint}") unless hint.empty?
            end

            @mutex.synchronize do
              @responses.clear
              @pending_requests.clear
              @cv.broadcast
            end

            # Leave clear when called from reader/stderr so the next close joins them (#746).
            @close_complete = true unless @reader_thr.equal?(current) || @stderr_thr.equal?(current)
          end
        end
        alias stop close
        alias dispose close

        def running?
          @mutex.synchronize do
            @running && (@wait_thr.nil? || @wait_thr.alive?)
          end
        end

        def stderr_tail
          @stderr_mutex.synchronize { @stderr_tail.dup }
        end

        def pid
          @wait_thr&.pid
        end

        class << self
          def coerce_inherit_env(value)
            StdioSpawner.coerce_inherit_env(value)
          end
        end

        private

        def spawn_env
          @spawner.spawn_env
        end

        def kill_thread(thread)
          thread&.kill
        rescue StandardError
          nil
        end

        def join_thread(thread)
          thread&.join(0.5)
        rescue StandardError
          nil
        end

        def write_message(msg_hash)
          json = JSON.dump(msg_hash)
          # Validate pipe under @mutex, then write outside it under @write_mutex
          # so a stalled write never blocks close/timeouts/response delivery.
          stdin = @mutex.synchronize do
            raise ConnectionError, "Process stdin is closed" if @stdin.nil? || @stdin.closed?

            @stdin
          end
          @write_mutex.synchronize do
            Rubik::Platform.write_until(stdin, "#{json}\n", timeout: stdin_write_timeout)
            stdin.flush
          end
        rescue IOError, Errno::EPIPE, Errno::EINTR => e
          close
          raise ConnectionError, "Failed to write to MCP server: #{e.message}"
        end

        # Overridable in tests to exercise a non-draining pipe without waiting 5s.
        def stdin_write_timeout
          STDIN_WRITE_TIMEOUT
        end

        def wait_for_response(req_id, timeout: 10)
          start_time = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          response = @mutex.synchronize do
            loop do
              match = @responses.delete(req_id) || @responses.delete(req_id.to_s) || @responses.delete(req_id.to_i)
              break match if match
              raise ConnectionError, "MCP transport stopped while waiting for response" unless @running

              elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - start_time
              remaining = timeout - elapsed
              if remaining <= 0
                @responses.delete(req_id)
                # The stderr tail is the one place a wedged server explains
                # itself (crash traces, logging storms); attach it so the
                # timeout is diagnosable instead of opaque.
                hint = stderr_tail.last(3).join(" | ")[0, 512]
                suffix = hint.empty? ? "" : "; server stderr: #{hint}"
                raise TimeoutError, "Timed out waiting for MCP response to request #{req_id} after #{timeout}s#{suffix}"
              end

              @cv.wait(@mutex, remaining)
            end
          end

          if response["error"]
            err = response["error"]
            code = err.is_a?(Hash) ? err["code"] : nil
            msg = err.is_a?(Hash) ? (err["message"] || err.to_s) : err.to_s
            code_str = code ? " (#{code})" : ""
            raise ProtocolError, "MCP error#{code_str}: #{msg}"
          end

          response["result"]
        end

        def start_reader_thread
          gen = @mutex.synchronize { @generation }
          framer = StdioLineFramer.new(
            stdout: @stdout,
            max_bytes: MAX_STDOUT_LINE_BYTES,
            on_oversized_error: ->(err_msg) { handle_incoming_message(err_msg) }
          )
          @reader_thr = Thread.new do
            while @mutex.synchronize { @running } && @stdout && !@stdout.closed?
              line = begin
                framer.read_line
              rescue IOError, Errno::EBADF
                nil
              end
              break unless line

              line = line.strip
              next if line.empty?

              begin
                msg = JSON.parse(line)
                handle_incoming_message(msg)
              rescue JSON::ParserError
                # Ignore non-JSON server logs, keep reader alive
              end
            end
          ensure
            @mutex.synchronize do
              if @generation == gen
                @running = false
                @cv.broadcast
              end
            end
          end
        end

        # Drain stderr continuously so a chatty server cannot wedge on a full pipe.
        def start_stderr_thread
          @stderr_thr = Thread.new do
            while @running && @stderr && !@stderr.closed?
              line = begin
                @stderr.gets
              rescue IOError, Errno::EBADF
                nil
              end
              break unless line

              line = line.chomp
              # Cap retained size per line: a newline-less flood must not
              # turn the diagnostic tail into a memory hog.
              line = line[0, 4096] if line.length > 4096

              @stderr_mutex.synchronize do
                @stderr_tail << line
                @stderr_tail.shift while @stderr_tail.length > STDERR_TAIL_LINES
              end
            end
          rescue IOError, Errno::EBADF
            nil
          rescue StandardError => e
            # A silently dead drainer would recreate the exact wedge this
            # thread exists to prevent — make its death greppable.
            Rubik::Log.warn(:mcp, "stderr drain thread exited unexpectedly (#{e.class}: #{e.message}); the MCP child may block on a full stderr pipe")
          end
        end

        def handle_incoming_message(msg)
          @inbound.handle_incoming_message(msg)
        end

        def handle_server_message(msg)
          @inbound.handle_server_message(msg)
        end
      end
    end
  end
end
