# frozen_string_literal: true

module Rubik
  module LSP
    class Transport
      # Request/response correlation registry for LSP::Transport.
      # Shares @mutex, @cv, @responses, and @pending_requests with Transport
      # while owning pending-id registration, timeout/cancel handling,
      # response pruning, and RequestError mapping.
      class Correlation
        RESPONSE_CACHE_CAP = 100

        def initialize(
          mutex:,
          cond_var:,
          responses:,
          pending_requests:,
          next_req_id:,
          reset_req_id:,
          reader_failure:,
          clear_reader_failure:,
          write_message:,
          send_notification:,
          error_class:
        )
          @mutex = mutex
          @cv = cond_var
          @responses = responses
          @pending_requests = pending_requests
          @next_req_id = next_req_id
          @reset_req_id = reset_req_id
          @reader_failure = reader_failure
          @clear_reader_failure = clear_reader_failure
          @write_message = write_message
          @send_notification = send_notification
          @error_class = error_class
        end

        def reset
          @reset_req_id.call
          @mutex.synchronize do
            @responses.clear
            @pending_requests.clear
            @clear_reader_failure.call
          end
        end

        def send_request(method, params, timeout: 5)
          req_id = @mutex.synchronize do
            id = @next_req_id.call
            @pending_requests[id] = Process.clock_gettime(Process::CLOCK_MONOTONIC)
            id
          end
          msg = {
            jsonrpc: "2.0",
            id: req_id,
            method: method,
            params: params
          }
          unless @write_message.call(msg)
            @mutex.synchronize do
              @pending_requests.delete(req_id)
              @responses.delete(req_id)
            end
            raise @error_class.new(:transport_failure, @reader_failure.call || "LSP request write failed")
          end
          wait_for_response(req_id, timeout: timeout)
        end

        def wait_for_response(req_id, timeout: 5)
          start_time = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          timed_out = false
          failure = nil

          @mutex.synchronize do
            loop do
              if @responses.key?(req_id)
                response = @responses.delete(req_id)
                @pending_requests.delete(req_id)
                if response.key?("error")
                  error = response["error"] || {}
                  raise @error_class.new(:server_error, error["message"] || "LSP server returned an error")
                end
                return response["result"] if response.key?("result")

                raise @error_class.new(:invalid_response, "LSP response did not contain a result")
              end

              current_failure = @reader_failure.call
              if current_failure
                failure = current_failure
                @responses.delete(req_id)
                @pending_requests.delete(req_id)
                break
              end

              remaining = timeout - (Process.clock_gettime(Process::CLOCK_MONOTONIC) - start_time)
              if remaining <= 0
                @responses.delete(req_id)
                @pending_requests.delete(req_id)
                timed_out = true
                break
              end

              @cv.wait(@mutex, remaining)
            end
          end

          if timed_out
            # W9: send $/cancelRequest notification (safely ignored if unsupported)
            begin
              @send_notification.call("$/cancelRequest", { id: req_id })
            rescue StandardError
              nil
            end
            raise @error_class.new(:timeout, "LSP request timed out after #{timeout} seconds")
          end

          raise @error_class.new(:reader_failure, failure) if failure

          nil
        end

        # Correlate an incoming response with the pending-request registry.
        # Server-request ids and late responses are discarded here exactly as
        # before the extraction (issue #206).
        def correlate_response(msg)
          req_id = msg["id"]
          @mutex.synchronize do
            # Discard late response if request is neither pending nor already tracked
            if @pending_requests.key?(req_id)
              @responses[req_id] = msg
              @cv.broadcast
            end
            # Prune stale responses if cap reached
            if @responses.size > RESPONSE_CACHE_CAP
              oldest_keys = @responses.keys.take(@responses.size - RESPONSE_CACHE_CAP)
              oldest_keys.each { |k| @responses.delete(k) }
            end
          end
        end
      end
    end
  end
end
