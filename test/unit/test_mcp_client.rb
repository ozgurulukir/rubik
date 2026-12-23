# frozen_string_literal: true

require_relative "../test_helper"
require "rbconfig"
require "tempfile"
require "minitest/mock"
require "timeout"

class TestMcpClient < Minitest::Test
  def setup
    @ruby = RbConfig.ruby
    # Plan 111 F1: database-less binaries fail closed at the command gate;
    # these tests play the operator allowlisting the test interpreter
    # (same fixture pattern as test_repl_mcp_command.rb).
    @guard = Rubik::Security::Guard.new
    @guard.allowed_commands = [@ruby]
    # Simple inline mock MCP server script
    @mock_server_code = <<~RUBY
      require "json"
      $stdout.sync = true
      $stderr.sync = true
      puts "[mock-mcp-log] Server starting..." # non-JSON line to test log tolerance
      while (line = gets)
        line = line.strip
        next if line.empty?
        begin
          msg = JSON.parse(line)
        rescue JSON::ParserError
          next
        end

        req_id = msg["id"]
        method = msg["method"]

        case method
        when "initialize"
          res = {
            "jsonrpc" => "2.0",
            "id" => req_id,
            "result" => {
              "protocolVersion" => "2024-11-05",
              "capabilities" => { "tools" => {} },
              "serverInfo" => { "name" => "mock-mcp", "version" => "0.1.0" }
            }
          }
          puts JSON.dump(res)
        when "notifications/initialized"
          # no response for notifications
        when "tools/list"
          res = {
            "jsonrpc" => "2.0",
            "id" => req_id,
            "result" => {
              "tools" => [
                {
                  "name" => "echo",
                  "description" => "Echoes back input",
                  "inputSchema" => {
                    "type" => "object",
                    "properties" => { "message" => { "type" => "string" } },
                    "required" => ["message"]
                  }
                },
                {
                  "name" => "failing_tool",
                  "description" => "Fails intentionally",
                  "inputSchema" => { "type" => "object" }
                }
              ]
            }
          }
          puts JSON.dump(res)
        when "tools/call"
          t_name = msg.dig("params", "name")
          t_args = msg.dig("params", "arguments") || {}
          if t_name == "failing_tool"
            res = {
              "jsonrpc" => "2.0",
              "id" => req_id,
              "result" => {
                "content" => [{ "type" => "text", "text" => "Intentional failure occurred" }],
                "isError" => true
              }
            }
          else
            msg_text = t_args["message"] || "default"
            res = {
              "jsonrpc" => "2.0",
              "id" => req_id,
              "result" => {
                "content" => [{ "type" => "text", "text" => "Echo: \#{msg_text}" }],
                "isError" => false
              }
            }
          end
          puts JSON.dump(res)
        when "ping"
          res = { "jsonrpc" => "2.0", "id" => req_id, "result" => {} }
          puts JSON.dump(res)
        end
      end
    RUBY

    # Issue #54: spawning a LONG multiline `ruby -e` child went silently
    # unresponsive on this machine (Windows/Ruby 4.0) — child alive, empty
    # stderr, never reaching its first log line — while the identical code
    # spawned from a file always worked. File-based spawn also mirrors how
    # real MCP servers are configured, so the mock runs `ruby <script>`.
    @mock_server_file = Tempfile.create(["rubik_mock_mcp", ".rb"])
    @mock_server_file.write(@mock_server_code)
    @mock_server_file.close

    @client = Rubik::MCP::Client.new(
      @ruby,
      args: [@mock_server_file.path],
      name: "test-mock",
      guard: @guard
    )
  end

  def teardown
    @client&.stop
    File.delete(@mock_server_file.path) if @mock_server_file && File.exist?(@mock_server_file.path)
  end

  def test_start_and_handshake
    assert_equal false, @client.running?
    @client.start!
    assert_equal true, @client.running?
    assert_equal true, @client.initialized
    assert_equal "2024-11-05", @client.protocol_version
    assert_equal "mock-mcp", @client.server_info["name"]
    assert_equal "0.1.0", @client.server_info["version"]
  end

  def test_list_tools
    @client.start!
    tools = @client.list_tools
    assert_equal 2, tools.size
    names = tools.map { |t| t["name"] }
    assert_includes names, "echo"
    assert_includes names, "failing_tool"
  end

  def test_call_tool_success
    @client.start!
    res = @client.call_tool("echo", { "message" => "Rubik MCP rocks" })
    assert_instance_of Rubik::MCP::ToolResult, res
    assert_equal false, res.error?
    assert_equal "Echo: Rubik MCP rocks", res.to_s
    assert_equal "Echo: Rubik MCP rocks", res["text"]
  end

  def test_call_tool_failure_flag
    @client.start!
    res = @client.call_tool("failing_tool", {})
    assert_equal true, res.error?
    assert_equal "Intentional failure occurred", res.to_s
  end

  def test_call_tool_formats_image_only_content_without_base64_or_inspect
    transport = Object.new
    transport.define_singleton_method(:running?) { true }
    transport.define_singleton_method(:send_request) do |_method, _params, **_opts|
      { "content" => [{ "type" => "image", "data" => "QUJD", "mimeType" => "image/png" }], "isError" => false }
    end
    transport.define_singleton_method(:close) { nil }
    client = Rubik::MCP::Client.new(@ruby, transport: transport, name: "img-mock", guard: @guard)

    res = client.call_tool("screenshot", {})
    assert_equal "[image: image/png, 4 bytes]", res.text
    refute_includes res.text, "QUJD"
    refute_includes res.text, "=>"
  end

  def test_call_tool_formats_mixed_text_and_non_text_content
    transport = Object.new
    transport.define_singleton_method(:running?) { true }
    transport.define_singleton_method(:send_request) do |_method, _params, **_opts|
      {
        "content" => [
          { "type" => "text", "text" => "here is the image" },
          { "type" => "image", "data" => "QUJD", "mimeType" => "image/png" },
          { "type" => "resource", "resource" => { "uri" => "file:///tmp/a.txt", "mimeType" => "text/plain", "text" => "hello" } }
        ],
        "isError" => false
      }
    end
    transport.define_singleton_method(:close) { nil }
    client = Rubik::MCP::Client.new(@ruby, transport: transport, name: "mix-mock", guard: @guard)

    res = client.call_tool("inspect", {})
    assert_equal "here is the image\n[image: image/png, 4 bytes]\n[resource: text/plain, 5 bytes, file:///tmp/a.txt]", res.text
    refute_includes res.text, "QUJD"
  end

  def test_format_content_bounds_type_and_mime_descriptors
    item = { "type" => "A" * 50_000, "mimeType" => "B" * 50_000, "data" => "QUJD" }
    text = Rubik::MCP::ToolResult.format_content([item])

    assert_equal "[#{'A' * 64}: #{'B' * 128}, 4 bytes]", text
    assert_operator text.bytesize, :<=, 250
  end

  def test_format_content_ignores_non_string_descriptors
    item = { "type" => "image", "data" => "QUJD", "mimeType" => { "a" => "b" }, "uri" => { "c" => "d" } }
    assert_equal "[image: 4 bytes]", Rubik::MCP::ToolResult.format_content([item])

    non_string_type = { "type" => { "a" => "b" }, "data" => "QUJD" }
    assert_equal "[content: 4 bytes]", Rubik::MCP::ToolResult.format_content([non_string_type])
  end

  def test_ping
    @client.start!
    latency = @client.ping
    assert_operator latency, :>=, 0.0
  end

  # Issue #636: running?, spawn and @running assignment were not under one
  # lock, so two concurrent opens could spawn two children. Open3 is stubbed:
  # no real process is ever created.
  def test_concurrent_open_spawns_exactly_one_child_process
    transport = Rubik::MCP::Transport::Stdio.new(@ruby, guard: @guard)
    entered = Queue.new
    release = Queue.new
    spawn_count = 0
    count_lock = Mutex.new
    wait_state = { alive: true }
    fake_wait = Object.new
    fake_wait.define_singleton_method(:alive?) { wait_state[:alive] }
    fake_wait.define_singleton_method(:pid) { 424_242 }
    fake_wait.define_singleton_method(:join) do |_timeout = nil|
      wait_state[:alive] = false
      fake_wait
    end
    fake_io = Object.new
    fake_io.define_singleton_method(:closed?) { false }
    fake_io.define_singleton_method(:close) { nil }

    popen = lambda do |*_args, **_kwargs|
      count_lock.synchronize { spawn_count += 1 }
      entered << :in
      release.pop
      [fake_io, fake_io, fake_io, fake_wait]
    end

    transport.stub(:start_reader_thread, nil) do
      transport.stub(:start_stderr_thread, nil) do
        Open3.stub(:popen3, popen) do
          Rubik::Platform.stub(:kill_tree, nil) do
            openers = [Thread.new { transport.open }, Thread.new { transport.open }]
            Timeout.timeout(5) { entered.pop }
            sleep 0.05 # widened spawn window: a racing open must reach popen3
            2.times { release << :go }
            openers.each { |opener| opener.join(5) or flunk("concurrent open did not finish") }
            transport.close
          end
        end
      end
    end

    assert_equal 1, spawn_count, "concurrent opens must spawn exactly one child"
  end

  def test_stop_cleans_up_process
    @client.start!
    pid = @client.transport.pid
    assert pid
    @client.stop
    assert_equal false, @client.running?
    # Give OS a moment to verify process termination
    sleep 0.1
    alive = begin
      Process.kill(0, pid)
      true
    rescue Errno::ESRCH
      false
    end
    assert_equal false, alive, "Process #{pid} should be terminated after stop"
  end
end
