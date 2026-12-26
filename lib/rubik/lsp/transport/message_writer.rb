# frozen_string_literal: true

require "json"
require_relative "../../platform"

module Rubik
  module LSP
    class Transport
      # Framed JSON-RPC writer for LSP::Transport.
      # Serializes messages with byte-exact Content-Length headers under the
      # shared @write_mutex with deadline-bounded writes via Platform.write_until.
      class MessageWriter
        WRITE_TIMEOUT = 5.0

        def initialize(stdin:, write_mutex:, on_write_failure:, write_timeout: -> { WRITE_TIMEOUT })
          @stdin_reader = stdin
          @write_mutex = write_mutex
          @write_timeout = write_timeout
          @on_write_failure = on_write_failure
        end

        def write_message(msg_hash)
          json = JSON.dump(msg_hash)
          header = "Content-Length: #{json.bytesize}\r\n\r\n"
          bytes = header + json
          @write_mutex.synchronize do
            stdin = @stdin_reader.call
            # Deadline-bounded write: the old @stdin.write loop could park here
            # forever while holding @write_mutex. Client#stop sends shutdown
            # through this mutex, so a stalled write prevented it from ever
            # reaching the kill_tree that unblocks the pipe.
            Rubik::Platform.write_until(stdin, bytes, timeout: @write_timeout.call)
            stdin.flush
          end
          true
        rescue IOError, SystemCallError, NoMethodError => e
          @on_write_failure.call("LSP transport write failed: #{e.class}: #{e.message}")
          false
        end
      end
    end
  end
end
