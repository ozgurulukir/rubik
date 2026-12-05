# frozen_string_literal: true

require_relative "../test_helper"
require "json"
require "tmpdir"
require "stringio"

# Issue #676: the stdio transport must answer id-bearing server requests,
# surface tools/list_changed, and bound the stdout line it buffers.
class TestMcpTransportHardening < Minitest::Test
  class RecordingStdin
    attr_reader :writes

    def initialize
      @writes = []
    end

    def closed? = false

    def write_nonblock(data, **_opts)
      @writes << data
      data.bytesize
    end

    def flush; end
  end

  class ChunkedStdout
    def initialize(chunks)
      @chunks = chunks
    end

    def closed? = false

    def readpartial(_size)
      chunk = @chunks.shift
      raise EOFError, "end of stream" if chunk.nil?

      chunk
    end
  end

  def setup
    @tmp = Dir.mktmpdir("rubik_mcp_hardening")
    @transport = Rubik::MCP::Transport::Stdio.new("noop", root_dir: @tmp)
    @stdin = RecordingStdin.new
    @transport.instance_variable_set(:@stdin, @stdin)
    @transport.instance_variable_set(:@running, true)
  end

  def teardown
    FileUtils.rm_rf(@tmp)
  end

  def written_messages
    @stdin.writes.map { |line| JSON.parse(line) }
  end

  def test_server_ping_request_receives_empty_result
    @transport.send(:handle_incoming_message, { "jsonrpc" => "2.0", "id" => 77, "method" => "ping", "params" => {} })

    reply = written_messages.first
    assert_equal 77, reply["id"]
    assert_equal({}, reply["result"])
    refute reply.key?("error")
  end

  def test_roots_list_request_receives_empty_roots
    @transport.send(:handle_incoming_message, { "jsonrpc" => "2.0", "id" => 12, "method" => "roots/list" })

    assert_equal({ "roots" => [] }, written_messages.first["result"])
  end

  def test_unsupported_server_request_receives_method_not_found
    @transport.send(:handle_incoming_message, {
                      "jsonrpc" => "2.0", "id" => 9, "method" => "sampling/createMessage", "params" => {}
                    })

    error = written_messages.first["error"]
    assert_equal(-32_601, error["code"])
    assert_includes error["message"], "sampling/createMessage"
  end

  def test_tools_list_changed_notification_invokes_registered_callback
    received = []
    @transport.on_notification = ->(msg) { received << msg }

    @transport.send(:handle_incoming_message, {
                      "jsonrpc" => "2.0", "method" => "notifications/tools/list_changed", "params" => {}
                    })

    assert_equal(["notifications/tools/list_changed"], received.map { |msg| msg["method"] })
  end

  def test_server_request_with_colliding_id_is_replied_not_stored
    @transport.instance_variable_get(:@pending_requests).add(1)

    @transport.send(:handle_incoming_message, { "jsonrpc" => "2.0", "id" => 1, "method" => "ping" })

    assert_empty @transport.instance_variable_get(:@responses)
    assert_equal 1, written_messages.size
  end

  def test_reader_splits_multiple_messages_from_one_chunk
    stdout = ChunkedStdout.new(["{\"a\":1}\n{\"b\":2}\n"])
    @transport.instance_variable_set(:@stdout, stdout)
    handled = []
    @transport.stub(:handle_incoming_message, ->(msg) { handled << msg }) do
      @transport.send(:start_reader_thread)
      @transport.instance_variable_get(:@reader_thr).join(2)
    end

    assert_equal [{ "a" => 1 }, { "b" => 2 }], handled
  end

  def test_reader_drops_oversized_line_and_keeps_serving
    max = Rubik::MCP::Transport::Stdio::MAX_STDOUT_LINE_BYTES
    long_line = "#{'x' * (max + 16)}\n"
    stdout = ChunkedStdout.new([long_line, "{\"ok\":true}\n"])
    @transport.instance_variable_set(:@stdout, stdout)
    handled = []
    @transport.stub(:handle_incoming_message, ->(msg) { handled << msg }) do
      @transport.send(:start_reader_thread)
      @transport.instance_variable_get(:@reader_thr).join(5)
    end

    assert_equal [{ "ok" => true }], handled
  end

  # Issue #746: a valid reply over the cap must fail the pending request with
  # an explicit protocol error naming the cap, not surface as an opaque timeout.
  def test_oversized_response_fails_pending_request_immediately
    max = Rubik::MCP::Transport::Stdio::MAX_STDOUT_LINE_BYTES
    oversized = "#{JSON.dump({ 'jsonrpc' => '2.0', 'id' => 1, 'result' => { 'data' => 'x' * (max + 10_000) } })}\n"
    @transport.instance_variable_set(:@stdout, StringIO.new(oversized))

    error = nil
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    requester = Thread.new do
      @transport.send_request("big/response", {}, timeout: 3)
    rescue StandardError => e
      error = e
    end
    wait_until(2.0) { @transport.instance_variable_get(:@pending_requests).include?(1) }
    @transport.send(:start_reader_thread)
    requester.join(4)
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

    assert_instance_of Rubik::MCP::ProtocolError, error
    assert_includes error.message, max.to_s, "the error must name the stdout line cap"
    assert_operator elapsed, :<, 2.0, "an oversized reply must fail immediately, not time out"
  end

  class EpipeStdin
    attr_reader :closed

    def initialize
      @closed = false
    end

    def closed? = @closed

    def close = (@closed = true)

    def write_nonblock(*) = raise(Errno::EPIPE, "child already exited")

    def flush; end
  end

  class PingThenEofStdout
    attr_reader :closed

    def initialize
      @closed = false
      @sent = false
    end

    def closed? = @closed

    def close = (@closed = true)

    def readpartial(_size)
      raise EOFError, "server exited" if @sent

      @sent = true
      "#{JSON.dump({ 'jsonrpc' => '2.0', 'id' => 1, 'method' => 'ping' })}\n"
    end
  end

  class WatchedWaiter
    attr_reader :joined

    def initialize
      @alive = true
      @joined = false
    end

    def pid = 999_999

    def alive? = @alive

    def join(_timeout = nil)
      @alive = false
      @joined = true
      self
    end
  end

  # Issue #746: the server sends a request then exits. The reader answers it,
  # hits EPIPE, and calls close from inside the reader thread; a later stop
  # must still finish the teardown (pipes closed, waiter reaped) instead of
  # returning early at the closed guard.
  def test_stop_finishes_teardown_after_reader_hits_epipe
    stdin = EpipeStdin.new
    stdout = PingThenEofStdout.new
    waiter = WatchedWaiter.new
    @transport.instance_variable_set(:@stdin, stdin)
    @transport.instance_variable_set(:@stdout, stdout)
    @transport.instance_variable_set(:@wait_thr, waiter)

    Rubik::Platform.stub(:kill_tree, nil) do
      @transport.send(:start_reader_thread)
      assert wait_until(5.0) { @transport.instance_variable_get(:@closed) },
             "the reader must have invoked close after the child exited"

      @transport.stop
    end

    assert stdin.closed?, "stdin must be closed after stop"
    assert stdout.closed?, "stdout must be closed after stop"
    assert waiter.joined, "the waiter must be joined"
    assert_nil @transport.instance_variable_get(:@wait_thr), "the waiter must be cleared"
    assert_nil @transport.instance_variable_get(:@reader_thr), "the reader must be joined and cleared"
  end

  private

  def wait_until(timeout)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
    until yield
      return false if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

      sleep 0.01
    end
    true
  end
end
