# frozen_string_literal: true

require_relative "../../log"

module Rubik
  module MCP
    module Transport
      # Routes decoded JSON-RPC messages arriving from an MCP stdio server:
      # correlates replies to pending requests, answers server-initiated
      # requests (ping, roots/list, or -32601 error), and forwards
      # tools/list_changed notifications.
      class StdioInbound
        SERVER_REQUEST_ERROR_CODE = -32_601
        TOOLS_LIST_CHANGED = "notifications/tools/list_changed"

        def initialize(mutex:, pending_requests:, responses:, cond_var:, notification_handler:, write_message:)
          @mutex = mutex
          @pending_requests = pending_requests
          @responses = responses
          @cond_var = cond_var
          @notification_handler = notification_handler
          @write_message = write_message
        end

        def handle_incoming_message(msg)
          return unless msg.is_a?(Hash)

          # A message carrying a method is server-initiated, never a reply to
          # one of our pending requests — even when its id collides (issue #555).
          return handle_server_message(msg) if msg.key?("method")
          return unless msg.key?("id")
          return unless msg.key?("result") || msg.key?("error")

          @mutex.call.synchronize do
            return unless @pending_requests.call.include?(msg["id"])

            @responses.call[msg["id"]] = msg
            @cond_var.call.broadcast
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
              @notification_handler.call&.call(msg)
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
          @write_message.call(reply)
        rescue StandardError => e
          Rubik::Log.warn(:mcp, "failed to answer server request '#{msg['method']}' (#{e.class}: #{e.message})")
        end
      end
    end
  end
end
