# frozen_string_literal: true

require_relative "errors"
require_relative "../log"
require_relative "transport/stdio"
require_relative "../version"

module Rubik
  module MCP
    class ToolResult
      attr_reader :content, :is_error, :text

      def initialize(content: [], is_error: false, text: "")
        @content = content
        @is_error = is_error
        @text = text
      end

      def error?
        @is_error
      end

      def to_s
        @text
      end

      def [](key)
        case key.to_s
        when "content" then @content
        when "isError" then @is_error
        when "text" then @text
        end
      end

      def key?(key)
        ["content", "isError", "text"].include?(key.to_s)
      end

      def to_h
        { "content" => @content, "isError" => @is_error, "text" => @text }
      end

      # Formats MCP content blocks into text, replacing non-text items (image,
      # audio, resource, unknown) with bounded descriptors instead of dropping
      # them or emitting raw base64 / Hash#inspect strings (issue #1156).
      def self.format_content(content)
        Array(content).map { |item| format_content_item(item) }.join("\n")
      end

      def self.format_content_item(item)
        return item.to_s unless item.is_a?(Hash)

        raw_type = item["type"] || item[:type]
        type = raw_type.is_a?(String) || raw_type.is_a?(Symbol) ? raw_type.to_s[0, 64] : ""
        return (item["text"] || item[:text]).to_s if type == "text"

        embedded = item["resource"] || item[:resource]
        source = embedded.is_a?(Hash) ? embedded : item
        mime = item["mimeType"] || item[:mimeType] || source["mimeType"] || source[:mimeType]
        uri = item["uri"] || item[:uri] || source["uri"] || source[:uri]
        data = item["data"] || item[:data] || source["blob"] || source[:blob] || source["text"] || source[:text]

        parts = []
        parts << mime[0, 128] if mime.is_a?(String) && !mime.empty?
        parts << "#{data.bytesize} bytes" if data.is_a?(String)
        parts << uri[0, 200] if uri.is_a?(String) && !uri.empty?

        label = type.empty? ? "content" : type[0, 64]
        parts.empty? ? "[#{label}]" : "[#{label}: #{parts.join(', ')}]"
      end
    end

    class Client
      DEFAULT_PROTOCOL_VERSION = "2024-11-05"
      # Connect handshake (initialize + tools/list) and tools/call round-trip
      # defaults. The user-facing mirrors live in config/defaults.rb as
      # mcp.timeout / mcp.call_timeout (MCP::Manager resolves and passes them
      # down); these constants are the last link of that fallback chain.
      DEFAULT_TIMEOUT = 10
      DEFAULT_CALL_TIMEOUT = 30
      # Upper bound on tools/list pages from one server; a broken paginator
      # must not keep the connect handshake alive indefinitely (issue #676).
      MAX_TOOL_PAGES = 20

      attr_reader :name, :transport, :server_info, :server_capabilities, :protocol_version, :initialized, :tools_generation

      def initialize(command, args: [], env: {}, inherit_env: true, name: "unnamed", root_dir: Dir.pwd,
                     transport: nil, guard: nil, call_timeout: nil)
        @name = name.to_s
        @transport = transport || Transport::Stdio.new(command, args: args, env: env, inherit_env: inherit_env,
                                                                root_dir: root_dir, guard: guard)
        # Session-wide tools/call timeout; nil (absent or not a positive
        # number) keeps the per-call DEFAULT_CALL_TIMEOUT fallback.
        @default_call_timeout = positive_number?(call_timeout) ? call_timeout : nil
        @server_info = {}
        @server_capabilities = {}
        @protocol_version = nil
        @initialized = false
        @tools_generation = 0
        @on_tools_changed = nil
      end

      # Callers that cache the proxy tool list register here: a
      # notifications/tools/list_changed from the server bumps the generation
      # and fires the callback so they can re-list (issue #676).
      def on_tools_changed(&block)
        @on_tools_changed = block
      end

      def start!(timeout: DEFAULT_TIMEOUT)
        return self if @initialized && running?

        @transport.open
        @transport.on_notification = ->(msg) { handle_server_notification(msg) } if @transport.respond_to?(:on_notification=)

        init_params = {
          "protocolVersion" => DEFAULT_PROTOCOL_VERSION,
          "capabilities" => {},
          "clientInfo" => {
            "name" => "Rubik",
            "version" => defined?(Rubik::VERSION) ? Rubik::VERSION : "1.0.0"
          }
        }

        result = @transport.send_request("initialize", init_params, timeout: timeout)
        if result.is_a?(Hash)
          @protocol_version = result["protocolVersion"]
          @server_info = result["serverInfo"] || {}
          @server_capabilities = result["capabilities"] || {}
        end

        @transport.send_notification("notifications/initialized", {})
        @initialized = true
        self
      end
      alias start start!

      def list_tools(timeout: DEFAULT_TIMEOUT)
        ensure_running!
        effective_timeout = positive_number?(timeout) ? timeout : DEFAULT_TIMEOUT
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + effective_timeout.to_f
        tools = []
        cursor = nil
        seen_cursors = {}
        pages = 0

        loop do
          remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
          raise TimeoutError, "Timed out listing MCP tools from '#{@name}' after #{effective_timeout}s" if remaining <= 0

          params = cursor ? { "cursor" => cursor } : {}
          res = @transport.send_request("tools/list", params, timeout: remaining)
          tools.concat(extract_tool_page(res))

          next_cursor = res.is_a?(Hash) ? res["nextCursor"] : nil
          break if next_cursor.nil? || next_cursor.to_s.empty?
          break if seen_cursors.key?(next_cursor.to_s)

          seen_cursors[next_cursor.to_s] = true
          cursor = next_cursor
          pages += 1
          if pages >= MAX_TOOL_PAGES
            Rubik::Log.warn(:mcp, "MCP server '#{@name}' exceeded #{MAX_TOOL_PAGES} tools/list pages; stopping pagination")
            break
          end
        end

        tools.compact
      end

      def extract_tool_page(res)
        if res.is_a?(Hash) && res.key?("tools")
          Array(res["tools"]).compact
        elsif res.is_a?(Array)
          res.compact
        else
          []
        end
      end

      def call_tool(tool_name, arguments = {}, timeout: nil)
        ensure_running!
        params = {
          "name" => tool_name.to_s,
          "arguments" => arguments || {}
        }
        res = @transport.send_request("tools/call", params, timeout: resolve_call_timeout(timeout))

        is_error = res.is_a?(Hash) ? (res["isError"] == true) : false
        content = if res.is_a?(Hash) && res["content"].is_a?(Array)
                    res["content"]
                  elsif res.is_a?(Array)
                    res
                  else
                    [{ "type" => "text", "text" => res.to_s }]
                  end

        text = ToolResult.format_content(content)

        ToolResult.new(content: content, is_error: is_error, text: text)
      end

      def ping(timeout: 5)
        ensure_running!
        start_time = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        @transport.send_request("ping", {}, timeout: timeout)
        ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - start_time) * 1000.0).round(2)
      end

      def stop
        @initialized = false
        @transport.close
      end
      alias close stop
      alias dispose stop

      def running?
        @transport&.running? || false
      end

      def stderr_tail
        @transport.respond_to?(:stderr_tail) ? @transport.stderr_tail : []
      end

      private

      def ensure_running!
        raise ConnectionError, "MCP client '#{@name}' is not running" unless running?
      end

      # Per-call override first, then the session-wide constructor value,
      # then the constant — so an explicit timeout argument always wins.
      def resolve_call_timeout(timeout)
        return timeout if positive_number?(timeout)

        @default_call_timeout || DEFAULT_CALL_TIMEOUT
      end

      def handle_server_notification(msg)
        return unless msg.is_a?(Hash) && msg["method"] == Rubik::MCP::Transport::Stdio::TOOLS_LIST_CHANGED

        @tools_generation += 1
        Rubik::Log.warn(:mcp, "MCP server '#{@name}' reported tools/list_changed; re-list tools to refresh")
        @on_tools_changed&.call(msg)
      rescue StandardError => e
        Rubik::Log.warn(:mcp, "tools/list_changed callback failed for '#{@name}' (#{e.class}: #{e.message})")
      end

      def positive_number?(value)
        value.is_a?(Numeric) && value.positive?
      end
    end
  end
end
