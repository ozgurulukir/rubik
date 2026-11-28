# frozen_string_literal: true

require "net/http"

module Rubik
  module LLM
    # ---- Persistent connection pool ---------------------------------------
    #
    # Opening a brand-new TCP(+TLS) connection per LLM round-trip costs
    # ~100-300 ms each, and an agent turn issues many round-trips. Sessions
    # here persist per (host, port, scheme); a mutex per key serializes
    # concurrent use because a single Net::HTTP session is not thread-safe
    # (same-endpoint calls wait for the current response to finish).
    # Ruby's non-reentrant Mutex would deadlock on same-thread re-entry
    # (nested provider call, Enumerator#next fibers) — those transparently
    # fall back to a private single-use connection. Transport failures and
    # interrupts drop the session so the next attempt dials fresh.
    class ConnectionPool
      CONNECTION_IDLE_TIMEOUT = 300

      # A contended endpoint used to queue behind one mutex for every call.
      # Callers now open a bounded single-use connection instead so parallel
      # agent lanes do not serialize. Once all private slots are taken the
      # caller still queues, keeping the socket count bounded (issue #674 #6).
      MAX_PRIVATE_CONNECTIONS = 8

      @pool_mutex = Mutex.new
      @pool = {}
      @pool_locks = {}
      @pool_locks_guard = Mutex.new
      @pool_owners = {}
      @pool_owners_guard = Mutex.new
      @private_connections = 0
      @private_connections_guard = Mutex.new
      @integrity_lost_errors = nil

      class << self
        # After any of these the socket's integrity is unknown (or the stream
        # was cut mid-read by Ctrl+C): never hand the session back to the pool.
        # Resolved lazily (not a load-time constant) because HTTPClient::
        # RETRYABLE_ERRORS lives in client.rb, which requires this file before
        # defining the HTTPClient class.
        def integrity_lost_errors
          # StreamCallbackError (issue #587): a consumer chunk-callback
          # exception escapes mid-body, so the SSE framing state is unknown.
          # It is deliberately narrower than ClientError — a status-decided
          # ClientError is raised after a full body drain and the session is
          # reusable — so pooling is not penalized on ordinary HTTP failures.
          @integrity_lost_errors ||= [
            *HTTPClient::RETRYABLE_ERRORS, Net::ReadTimeout, IOError,
            OpenSSL::SSL::SSLError, Net::HTTPBadResponse, Interrupt,
            Rubik::LLM::StreamCallbackError
          ].freeze
        end

        # Yields an HTTP session for (host, port, scheme), reusing the pooled
        # keep-alive session when one exists. Same-thread re-entry falls back
        # to a private single-use connection (see the class comment).
        def with_connection(uri, timeout:, open_timeout:, &block)
          key = [uri.host, uri.port, uri.scheme == "https"]
          lock = @pool_locks_guard.synchronize { @pool_locks[key] ||= Mutex.new }

          # Only a genuine same-thread re-entry takes the private-connection
          # path. A ThreadError raised by the caller's callback is an ordinary
          # application error: it must propagate, never re-issue the request.
          return with_private_connection(uri, timeout: timeout, open_timeout: open_timeout, &block) if owned_by_current_thread?(key)

          unless lock.try_lock
            # Held by another thread — re-check for a same-thread re-entry that
            # landed between the first check and try_lock.
            return with_private_connection(uri, timeout: timeout, open_timeout: open_timeout, &block) if owned_by_current_thread?(key)

            if acquire_private_slot
              begin
                return with_private_connection(uri, timeout: timeout, open_timeout: open_timeout, &block)
              ensure
                release_private_slot
              end
            end

            # Every private slot is in use — queue on the pooled session.
            lock.lock
          end

          begin
            @pool_owners_guard.synchronize { @pool_owners[key] = Thread.current }
            http = @pool_mutex.synchronize { @pool[key] }
            if http&.started?
              http.read_timeout = timeout
              http.open_timeout = open_timeout
            else
              http = default_http(uri, timeout: timeout, open_timeout: open_timeout)
              http.keep_alive_timeout = CONNECTION_IDLE_TIMEOUT
              http.start
              @pool_mutex.synchronize { @pool[key] = http }
            end

            block.call(http)
          rescue *integrity_lost_errors
            drop(key, http)
            raise
          rescue ClientError => e
            # A typed provider error raised mid-body also leaves the socket
            # framing unknown, but its class must survive untouched. The
            # marker set in stream_attempt carries that signal here.
            drop(key, http) if e.respond_to?(:stream_integrity_lost?) && e.stream_integrity_lost?
            raise
          ensure
            @pool_owners_guard.synchronize do
              @pool_owners.delete(key) if @pool_owners[key].equal?(Thread.current)
            end
            lock.unlock
          end
        end

        def drop(key, http)
          @pool_mutex.synchronize { @pool.delete(key) if @pool[key].equal?(http) }
          http.finish if http&.started?
        rescue StandardError
          nil
        end

        # Builds the real Net::HTTP transport. open_timeout is bounded LOW and
        # independent of the (long) read timeout: Net::HTTP arms a Timeout thread
        # around TCP connect on Ruby 3.3; a short arming window shrinks the chance
        # that a stale Net::OpenTimeout is injected into unrelated main-thread
        # code after an Interrupt escapes the connect region.
        def default_http(uri, timeout:, open_timeout:)
          http = Net::HTTP.new(uri.host, uri.port)
          http.use_ssl = (uri.scheme == "https")
          http.open_timeout = open_timeout
          http.read_timeout = timeout
          http
        end

        private

        def acquire_private_slot
          @private_connections_guard.synchronize do
            return false if @private_connections >= MAX_PRIVATE_CONNECTIONS

            @private_connections += 1
            true
          end
        end

        def release_private_slot
          @private_connections_guard.synchronize { @private_connections -= 1 }
        end

        def owned_by_current_thread?(key)
          @pool_owners_guard.synchronize { @pool_owners[key].equal?(Thread.current) }
        end

        def with_private_connection(uri, timeout:, open_timeout:, &block)
          http = default_http(uri, timeout: timeout, open_timeout: open_timeout)
          http.start
          begin
            block.call(http)
          ensure
            http.finish if http.started?
          end
        end
      end
    end
  end
end
