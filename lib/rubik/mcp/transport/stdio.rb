# frozen_string_literal: true

require "open3"
require "monitor"
require "json"
require "shellwords"
require_relative "../errors"
require_relative "../../log"
require_relative "../../platform"
require_relative "../../security/guard"

module Rubik
  module MCP
    module Transport
      class Stdio
        # The child's stderr pipe is drained continuously (see
        # #start_stderr_thread); this many recent lines stay queryable via
        # #stderr_tail for diagnostics.
        STDERR_TAIL_LINES = 20

        # Upper bound on a single stdin write. A server that stops draining
        # stdin lets the OS pipe buffer fill; without a deadline the writer
        # parks forever. Platform.write_until converts that stall into an
        # Errno::EPIPE after this many seconds instead of a deadlock.
        STDIN_WRITE_TIMEOUT = 5.0

        # A single stdout line is JSON-RPC; anything larger is a runaway server.
        # readpartial feeds a bounded buffer instead of gets() growing without
        # limit on a newline-free flood (issue #676).
        MAX_STDOUT_LINE_BYTES = 1_048_576
        SERVER_REQUEST_ERROR_CODE = -32_601
        OVERSIZED_LINE_ERROR_CODE = -32_600
        TOOLS_LIST_CHANGED = "notifications/tools/list_changed"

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
          @stdout_buffer = +""
          @stderr = nil
          @wait_thr = nil
          @reader_thr = nil
          @stderr_thr = nil
          @stderr_mutex = Mutex.new
          @stderr_tail = []
          @mutex = Mutex.new
          # Serializes the whole check-spawn-assign lifecycle; close takes the
          # same monitor so a concurrent teardown cannot race an open.
          @lifecycle_monitor = Monitor.new
          # Writes are serialized on their OWN mutex, never @mutex: @mutex is
          # also taken by close/wait_for_response/the reader, so a stalled
          # write holding it would wedge teardown and response delivery.
          @write_mutex = Mutex.new
          @cv = ConditionVariable.new
          @responses = {}
          @closed = false
          @close_complete = false
          @generation = 0
          @child_identity = nil
          @pending_requests = Set.new
        end

        def open
          @lifecycle_monitor.synchronize do
            return if running?

            # A previous incarnation whose child died on its own (the reader's
            # ensure cleared @running) still holds pipe FDs and an unreaped
            # wait thread; re-spawning over them leaks both. close is
            # idempotent and a no-op when nothing lingers.
            close if @wait_thr || @reader_thr || @stderr_thr

            cmd_parts = if @args.empty? && @command.is_a?(String)
                          begin
                            Shellwords.split(@command)
                          rescue ArgumentError => e
                            raise ConnectionError, "Invalid command syntax: #{e.message}"
                          end
                        else
                          [@command.to_s] + @args
                        end

            bin = cmd_parts.first
            raise ConnectionError, "MCP command cannot be empty" if bin.nil? || bin.empty?

            # Red-Team Defense: Verify command safety against destructive operations.
            # Route the MCP spawn command through the same Guard#verify_command_safety!
            # call that RunCommandTool uses — the narrow DANGEROUS_COMMAND_PATTERNS
            # subset below was a bypass: it misses many dangerous commands the
            # classifier flags. Fails closed on any dangerous/unmanaged command.
            # The classifier keys on the binary name and reads an absolute
            # path as a system-path argument, so a resolved binary that
            # carries another name passes the gate under that name (#1009).
            begin
              verify_spawn_argv!(cmd_parts)
              resolved_bin = Rubik::Platform.which(bin)
              if resolved_bin
                cmd_parts[0] = resolved_bin
                spawned_name = resolved_binary_name(resolved_bin)
                verify_spawn_argv!([spawned_name, *cmd_parts[1..]]) unless spawned_name == bin
              end
            rescue Rubik::Security::BlockedWriteError => e
              # No manual audit here: verify_command_safety! already logged
              # "blocked_command" with the TRUE classifier reason before raising
              # — a second hardcoded entry would double-log and mislabel it.
              raise ConnectionError, "Security blocked MCP process: #{e.message}"
            end

            # Match the LSP client's spawn hygiene: the host's bundler/Ruby
            # runtime variables are unset for the child, so an MCP server never
            # inherits a foreign BUNDLE_GEMFILE/RUBYOPT. Explicitly configured
            # env: entries merge on top and win.
            begin
              @stdin, @stdout, @stderr, @wait_thr = Open3.popen3(spawn_env, *cmd_parts, chdir: @root_dir)
            rescue SystemCallError => e
              raise ConnectionError, "Failed to spawn MCP process '#{bin}': #{e.message}"
            end

            # Snapshot the child's identity at spawn so teardown cannot signal a
            # recycled PID (the guard in Platform.kill_tree needs it).
            @child_identity = begin
              Rubik::Platform.send(:process_identity, @wait_thr.pid)
            rescue StandardError => e
              Rubik::Log.warn(:mcp, "child identity detection failed for pid #{@wait_thr&.pid} " \
                                    "(#{e.class}: #{e.message}); teardown loses the recycled-PID guard")
              nil
            end

            @mutex.synchronize do
              @running = true
              @closed = false
              @close_complete = false
              @generation += 1
              @req_id = 0
              @responses.clear
              @pending_requests.clear
              @stdout_buffer = +""
              @eof_stdout = false
            end
            @stderr_mutex.synchronize { @stderr_tail.clear }

            start_stderr_thread
            start_reader_thread
            self
          end
        end
        alias start open

        # The guard consumes one shell string: shelljoin keeps it aligned
        # with the argv Open3.popen3 receives.
        def verify_spawn_argv!(cmd_parts)
          @guard.verify_command_safety!(Shellwords.shelljoin(cmd_parts))
        end

        # Executable name without a Windows extension (ruby.exe → ruby).
        def resolved_binary_name(path)
          name = File.basename(path)
          return name unless Rubik::Platform.windows?

          ext = File.extname(name)
          Rubik::Platform.pathext.include?(ext.downcase) ? name.delete_suffix(ext) : name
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
            # Never take @write_mutex here: a writer may be stalled in
            # write_until, and killing the child (below) is precisely what
            # unblocks it. Waiting for the write lock would deadlock teardown.
            return if @close_complete

            child_died = false
            # Capture before @wait_thr is nil'd below: the child-died diagnostic
            # must still report WHICH server process failed to start.
            exited_pid = @wait_thr&.pid
            @mutex.synchronize do
              child_died = !@running
              @closed = true
              @running = false
            end

            current = Thread.current
            # Server-request replies are written from the reader thread. If the
            # child already exited that write raises EPIPE and calls close from
            # the reader itself; killing/joining self would skip the rest of the
            # teardown (issue #746), so defer those steps to the next close.
            kill_thread(@reader_thr) unless @reader_thr.nil? || @reader_thr.equal?(current)
            kill_thread(@stderr_thr) unless @stderr_thr.nil? || @stderr_thr.equal?(current)

            if @wait_thr&.alive?
              pid_to_kill = @wait_thr.pid
              Rubik::Platform.kill_tree(pid_to_kill, identity: @child_identity)
              begin
                @wait_thr.join(0.5)
              rescue StandardError
                nil
              end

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

            # A close running ON the reader/stderr thread could not kill or
            # join itself above; leaving the terminal flag clear makes the
            # next stop/open pick up that remaining join (issue #746).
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

        # Recent stderr output from the child (last STDERR_TAIL_LINES lines).
        # The drain keeps the OS pipe buffer empty so a chatty server can
        # never block on stderr write; the tail is what makes that output
        # diagnosable instead of silently discarded.
        def stderr_tail
          @stderr_mutex.synchronize { @stderr_tail.dup }
        end

        def pid
          @wait_thr&.pid
        end

        class << self
          # Config coercion for `inherit_env:`: only an explicit false
          # (boolean or the string/nil-safe "false") opts out; every other
          # value — including nil and unknown types — keeps the inheriting
          # default so hand-written config cannot accidentally widen the
          # credential hole or break the spawn.
          def coerce_inherit_env(value)
            ![false, "false"].include?(value)
          end
        end

        private

        # The environment the child runs in: the host's bundler/Ruby runtime
        # variables are unset (Platform.sanitized_spawn_env — the same scrub
        # list the LSP client applies), then explicitly configured env:
        # entries merge on top and win.
        #
        # Credential policy: by default the child inherits the host env (minus
        # the scrub list) because many MCP servers legitimately need operator
        # credentials (GITHUB_TOKEN etc.). With `inherit_env: false` the child
        # still inherits the host env, but credential-shaped variables
        # (CREDENTIAL_ENV_PATTERN) are additionally unset — spawn override
        # semantics need an explicit nil to remove an inherited variable —
        # leaving the sanitized base plus ONLY the server's explicit env:
        # entries for anything credential-shaped. Explicit env: entries always
        # win in both modes. Credential stripping shares the Platform pattern
        # (single CREDENTIAL_ENV_PATTERN for every spawn path); default mode
        # deliberately leaves credential vars implicit to inherit.
        def spawn_env
          base = Rubik::Platform.sanitized_spawn_env
          unless @inherit_env
            ENV.each_key do |key|
              base[key] = nil if key.match?(Rubik::Platform::CREDENTIAL_ENV_PATTERN)
            end
          end
          base.merge(
            @env.transform_keys(&:to_s).transform_values(&:to_s)
          )
        end

        # Thread#kill/join can raise (dead thread, current thread). Teardown
        # must survive those so one bad thread never aborts a close midway.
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
          # Resolve/validate the pipe under @mutex, then write OUTSIDE it.
          # @mutex is shared with close, wait_for_response and the reader;
          # a large payload to a server not draining stdin would block inside
          # puts while holding it — close could never reach kill_tree, timeouts
          # could not start, and responses could not be stored (bidirectional
          # deadlock). A dedicated write mutex keeps writes serialized while
          # write_until bounds the stall with a deadline.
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

        # Single source for the write deadline; overridable in tests so a
        # non-draining pipe can be exercised without waiting the full 5s.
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
          @reader_thr = Thread.new do
            while @mutex.synchronize { @running } && @stdout && !@stdout.closed?
              line = begin
                read_bounded_stdout_line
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

        # Drain the child's stderr on its own thread. Without a reader, a
        # server that logs more than the OS pipe buffer holds (~64KB on
        # Linux, far less on Windows) blocks inside its write() and stops
        # answering requests — every call then times out with no hint that
        # the child is wedged on its own logging. EOF on stderr must NOT
        # stop the transport: a child may close stderr and keep serving.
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
          return unless msg.is_a?(Hash)

          # A message carrying a method is server-initiated, never a reply to
          # one of our pending requests — even when its id collides (issue #555).
          return handle_server_message(msg) if msg.key?("method")
          return unless msg.key?("id")
          return unless msg.key?("result") || msg.key?("error")

          @mutex.synchronize do
            return unless @pending_requests.include?(msg["id"])

            @responses[msg["id"]] = msg
            @cv.broadcast
          end
        end

        # Server-initiated requests need an answer or the server stalls waiting
        # for one; notifications need to be surfaced instead of silently
        # dropped so callers can re-list tools after a list_changed (issue #676).
        def handle_server_message(msg)
          id = msg["id"]
          unless id
            return unless msg["method"] == TOOLS_LIST_CHANGED

            begin
              @on_notification&.call(msg)
            rescue StandardError => e
              Rubik::Log.warn(:mcp, "tools/list_changed handler failed (#{e.class}: #{e.message})")
            end
            return
          end

          result = case msg["method"]
                   when "ping" then {}
                   when "roots/list" then { "roots" => [] }
                   end
          reply = if result
                    { "jsonrpc" => "2.0", "id" => id, "result" => result }
                  else
                    { "jsonrpc" => "2.0", "id" => id,
                      "error" => { "code" => SERVER_REQUEST_ERROR_CODE,
                                   "message" => "Unsupported server-to-client request: #{msg['method']}" } }
                  end
          write_message(reply)
        rescue StandardError => e
          Rubik::Log.warn(:mcp, "failed to answer server request '#{msg['method']}' (#{e.class}: #{e.message})")
        end

        # Read one newline-terminated line through a bounded buffer. An
        # oversized line is logged and drained to its newline instead of being
        # accumulated in memory.
        def read_bounded_stdout_line
          loop do
            if (index = @stdout_buffer.index("\n"))
              return @stdout_buffer.slice!(0, index + 1).strip
            end
            return nil if @eof_stdout && @stdout_buffer.empty?

            if @stdout_buffer.bytesize > MAX_STDOUT_LINE_BYTES
              fail_oversized_stdout_line
              next
            end

            begin
              @stdout_buffer << @stdout.readpartial(4096)
            rescue EOFError
              @eof_stdout = true
              return nil if @stdout_buffer.empty?

              line = @stdout_buffer
              @stdout_buffer = +""
              return line.strip
            end
          end
        end

        # An oversized line is dropped rather than buffered without bound. If
        # its leading "id" names a pending request, fail that request NOW with
        # a protocol error naming the cap instead of leaving the caller to hit
        # an opaque timeout (issue #746).
        def fail_oversized_stdout_line
          id = extract_leading_response_id(@stdout_buffer)
          Rubik::Log.warn(:mcp, "dropping oversized MCP stdout line (> #{MAX_STDOUT_LINE_BYTES} bytes)")
          discard_oversized_stdout_line
          return if id.nil?

          handle_incoming_message({
                                    "jsonrpc" => "2.0",
                                    "id" => id,
                                    "error" => {
                                      "code" => OVERSIZED_LINE_ERROR_CODE,
                                      "message" => "MCP response exceeded the #{MAX_STDOUT_LINE_BYTES}-byte stdout line cap and was dropped"
                                    }
                                  })
        end

        # The id sits near the start of a JSON-RPC response; scan only a small
        # prefix so a runaway line is never duplicated just to find it.
        def extract_leading_response_id(buffer)
          prefix = buffer.byteslice(0, 512) || buffer
          match = prefix.match(/"id"\s*:\s*("(?:\\.|[^"\\])*"|-?\d+)/)
          return nil unless match

          JSON.parse(match[1])
        rescue JSON::ParserError, ArgumentError
          nil
        end

        def discard_oversized_stdout_line
          loop do
            if (index = @stdout_buffer.index("\n"))
              @stdout_buffer.slice!(0, index + 1)
              return
            end
            begin
              @stdout_buffer << @stdout.readpartial(4096)
            rescue EOFError
              @eof_stdout = true
              @stdout_buffer = +""
              return
            end
          end
        end
      end
    end
  end
end
