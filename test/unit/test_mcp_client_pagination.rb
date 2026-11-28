# frozen_string_literal: true

require_relative "../test_helper"

# Issue #676: tools/list must follow the server's nextCursor with a page bound
# and a single shared deadline instead of exposing only the first page.
class TestMcpClientPagination < Minitest::Test
  class PagingTransport
    attr_reader :requests
    attr_accessor :on_notification

    def initialize(pages)
      @pages = pages
      @requests = []
    end

    def open; end

    def running? = true

    def close; end

    def send_notification(*); end

    def send_request(method, params = {}, timeout: nil)
      @requests << [method, params.dup, timeout]
      return { "protocolVersion" => "2024-11-05", "serverInfo" => {}, "capabilities" => {} } if method == "initialize"

      @pages.shift || { "tools" => [] }
    end
  end

  def client_with(pages)
    transport = PagingTransport.new(pages)
    client = Rubik::MCP::Client.new("noop", transport: transport)
    client.start!
    [client, transport]
  end

  def test_list_tools_follows_next_cursor_until_last_page
    client, transport = client_with([
                                      { "tools" => [{ "name" => "a" }], "nextCursor" => "page2" },
                                      { "tools" => [{ "name" => "b" }] }
                                    ])

    names = client.list_tools.map { |tool| tool["name"] }

    assert_equal ["a", "b"], names
    list_calls = transport.requests.select { |method, _params, _timeout| method == "tools/list" }
    assert_equal 2, list_calls.size
    assert_equal({ "cursor" => "page2" }, list_calls.last[1])
  end

  def test_list_tools_stops_at_page_bound
    pages = Array.new(30) { |i| { "tools" => [{ "name" => "t#{i}" }], "nextCursor" => "next#{i}" } }
    client, transport = client_with(pages)

    tools = client.list_tools

    assert_equal Rubik::MCP::Client::MAX_TOOL_PAGES, tools.size
    list_calls = transport.requests.count { |method, _params, _timeout| method == "tools/list" }
    assert_equal Rubik::MCP::Client::MAX_TOOL_PAGES, list_calls
  end

  def test_list_tools_stops_on_repeated_cursor
    client, transport = client_with([
                                      { "tools" => [{ "name" => "a" }], "nextCursor" => "same" },
                                      { "tools" => [{ "name" => "b" }], "nextCursor" => "same" },
                                      { "tools" => [{ "name" => "c" }] }
                                    ])

    names = client.list_tools.map { |tool| tool["name"] }

    assert_equal ["a", "b"], names
    list_calls = transport.requests.count { |method, _params, _timeout| method == "tools/list" }
    assert_equal 2, list_calls
  end

  def test_tools_list_changed_notification_bumps_generation_and_fires_callback
    client, transport = client_with([{ "tools" => [] }])
    received = []
    client.on_tools_changed { |msg| received << msg }

    transport.on_notification.call({ "jsonrpc" => "2.0", "method" => "notifications/tools/list_changed" })

    assert_equal 1, client.tools_generation
    assert_equal(["notifications/tools/list_changed"], received.map { |msg| msg["method"] })
  end

  def test_list_tools_shares_one_deadline_across_pages
    pages = Array.new(3) do |i|
      page = { "tools" => [{ "name" => "t#{i}" }] }
      page["nextCursor"] = "c#{i}" if i < 2
      page
    end
    client, transport = client_with(pages)

    client.list_tools(timeout: 0.5)

    timeouts = transport.requests.select { |method, _params, _timeout| method == "tools/list" }.map { |row| row[2] }
    assert_equal 3, timeouts.size
    assert(timeouts.all? { |value| value.is_a?(Numeric) && value.positive? })
    assert_operator timeouts.last, :<=, timeouts.first
  end
end
