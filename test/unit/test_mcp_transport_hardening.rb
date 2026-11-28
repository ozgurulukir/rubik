# frozen_string_literal: true

require_relative "../test_helper"
require "json"
require "tmpdir"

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
end
