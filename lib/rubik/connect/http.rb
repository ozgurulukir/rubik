# frozen_string_literal: true

require "json"
require "net/http"
require "uri"

module Rubik
  module Connect
    # Minimal GET-only JSON transport for the connect wizard: catalog fetch
    # and live endpoint probes. Deliberately probe-grade — short fixed
    # timeouts, bounded redirect following (no application retry budgets),
    # no pooling; the retry-hardened POST path stays in LLM::HTTPClient.
    # Never raises: outcome hashes only, so the wizard can degrade honestly
    # (retry / save-anyway / cancel) instead of unwinding mid-question.
    module Http
      DEFAULT_TIMEOUT = 10
      DEFAULT_OPEN_TIMEOUT = 5
      # One shared budget for the whole GET (all redirects + body reads), so a
      # slow-drip server or a long redirect chain cannot hold the wizard open.
      DEFAULT_TOTAL_TIMEOUT = 30
      MIN_REQUEST_TIMEOUT = 0.001
      MONOTONIC_CLOCK = -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }
      MAX_REDIRECTS = 3
      MAX_BODY_BYTES = 1_048_576
      REDIRECT_CODES = [301, 302, 303, 307, 308].freeze
      CREDENTIAL_HEADERS = ["authorization", "proxy-authorization", "cookie", "x-api-key", "api-key"].freeze

      Response = Struct.new(:code, :body, :truncated, :headers, :timed_out, keyword_init: true) do
        def truncated? = !!truncated

        def timed_out? = !!timed_out

        def [](name)
          return nil unless headers

          pair = headers.find { |key, _value| key.to_s.casecmp?(name.to_s) }
          value = pair&.last
          value.is_a?(Array) ? value.first : value
        end
      end

      module_function

      # GET `url` and parse the body as JSON.
      # -> {ok: true, status:, json:}
      #  | {ok: false, error:, status:, reason:, body:}
      # reason: :invalid_url (non-http(s) scheme), :unreachable (transport),
      # :http_error (non-2xx), :bad_response (2xx non-JSON or oversized body).
      def get_json(url, headers: {}, timeout: DEFAULT_TIMEOUT, open_timeout: DEFAULT_OPEN_TIMEOUT, fetcher: nil,
                   max_redirects: MAX_REDIRECTS, max_body_bytes: MAX_BODY_BYTES,
                   total_timeout: DEFAULT_TOTAL_TIMEOUT, deadline: nil, clock: nil)
        uri = parse_url(url)
        return uri unless uri.is_a?(URI::Generic) # parse failure outcome

        max_body_bytes = MAX_BODY_BYTES unless max_body_bytes.is_a?(Numeric) && max_body_bytes.positive?
        clock ||= MONOTONIC_CLOCK
        deadline ||= clock.call + total_timeout.to_f

        response, failure = fetch_with_redirects(
          uri, headers: headers, timeout: timeout, open_timeout: open_timeout, fetcher: fetcher,
               max_redirects: max_redirects, max_body_bytes: max_body_bytes, deadline: deadline, clock: clock
        )
        return failure if failure
        return response unless response.respond_to?(:code) && response.respond_to?(:body)

        status = response.code.to_i
        if response.respond_to?(:truncated?) && response.truncated?
          return { ok: false, error: "response body exceeds #{max_body_bytes} bytes", status: status, reason: :bad_response }
        end

        body = response.body.to_s
        return { ok: false, error: "HTTP #{status}", status: status, reason: :http_error, body: body } unless status.between?(200, 299)

        json = parse_json(body)
        return { ok: false, error: "invalid JSON response", status: status, reason: :bad_response } if json.nil?

        { ok: true, status: status, json: json }
      end

      def parse_json(body)
        JSON.parse(body)
      rescue JSON::ParserError
        nil
      end

      def parse_url(url)
        parsed = begin
          URI.parse(url.to_s)
        rescue URI::Error
          nil
        end
        return invalid_url_outcome if parsed.nil?
        return invalid_url_outcome unless parsed.is_a?(URI::HTTP) || parsed.is_a?(URI::HTTPS)
        return invalid_url_outcome if parsed.host.nil? || parsed.host.empty?

        parsed
      end

      def invalid_url_outcome
        { ok: false, error: "only http/https URLs are supported", status: nil, reason: :invalid_url }
      end

      def deadline_outcome
        { ok: false, error: "timeout", status: nil, reason: :unreachable }
      end

      def expired?(deadline, clock)
        return false unless deadline

        clock.call >= deadline
      end

      def remaining_seconds(deadline, clock)
        return DEFAULT_TOTAL_TIMEOUT unless deadline

        deadline - clock.call
      end

      # Net::HTTP's per-read timeout must never outlive the shared budget.
      def effective_timeout(timeout, deadline, clock)
        ceiling = [timeout.to_f, MIN_REQUEST_TIMEOUT].max
        remaining_seconds(deadline, clock).clamp(MIN_REQUEST_TIMEOUT, ceiling)
      end

      # Follow a bounded number of same-scheme (or http->https upgrade)
      # redirects. Credential headers are dropped when the host or port
      # changes so a user's key is never replayed to a redirect target
      # (issue #675).
      def fetch_with_redirects(uri, headers:, timeout:, open_timeout:, fetcher:, max_redirects:, max_body_bytes:,
                               deadline:, clock:)
        current = uri
        current_headers = headers || {}
        limit = max_redirects.to_i.clamp(0, MAX_REDIRECTS)
        redirects = 0

        loop do
          return [nil, deadline_outcome] if expired?(deadline, clock)

          response, failure = fetch_once(
            current, headers: current_headers, timeout: timeout, open_timeout: open_timeout,
                     fetcher: fetcher, max_body_bytes: max_body_bytes, deadline: deadline, clock: clock
          )
          return [nil, failure] if failure

          target = redirect_target(response, current)
          break [response, nil] unless target && redirects < limit

          current_headers = strip_credentials(current_headers) if cross_host?(current, target)
          current = target
          redirects += 1
        end
      end

      def fetch_once(uri, headers:, timeout:, open_timeout:, fetcher:, max_body_bytes:, deadline:, clock:)
        if fetcher
          res = fetcher.call(uri)
          # A Hash means the transport double already returned an outcome
          # hash (the legacy seam used by probes/tests); pass it through.
          unless res.respond_to?(:code) && res.respond_to?(:body)
            failure = res.is_a?(Hash) ? res : { ok: false, error: "unexpected transport response", status: nil, reason: :unreachable }
            return [nil, failure]
          end

          bounded = bounded_response(res, max_body_bytes, deadline: deadline, clock: clock)
          return [nil, deadline_outcome] if bounded.timed_out?

          [bounded, nil]
        else
          http = Net::HTTP.new(uri.host, uri.port)
          http.use_ssl = uri.is_a?(URI::HTTPS)
          http.open_timeout = open_timeout
          http.read_timeout = effective_timeout(timeout, deadline, clock)
          request = Net::HTTP::Get.new(uri)
          headers.each { |key, value| request[key] = value }
          # Net::HTTP#request returns the response, NOT the block's value, so
          # capture the bounded tuple explicitly instead of relying on the
          # return value of the block.
          bounded = nil
          http.request(request) do |res|
            candidate = bounded_response(res, max_body_bytes, deadline: deadline, clock: clock)
            bounded = candidate.timed_out? ? [nil, deadline_outcome] : [candidate, nil]
          end
          bounded || [nil, { ok: false, error: "empty HTTP response", status: nil, reason: :unreachable }]
        end
      rescue StandardError => e
        [nil, { ok: false, error: "#{e.class}: #{e.message}", status: nil, reason: :unreachable }]
      end

      def bounded_response(res, max_body_bytes, deadline:, clock:)
        body = +""
        truncated = false
        timed_out = false
        if res.respond_to?(:read_body)
          res.read_body do |chunk|
            if expired?(deadline, clock)
              timed_out = true
              break
            end
            if body.bytesize + chunk.bytesize > max_body_bytes
              truncated = true
              remaining = max_body_bytes - body.bytesize
              body << chunk.byteslice(0, remaining) if remaining.positive?
              break
            end
            body << chunk
          end
        else
          raw = res.body.to_s
          truncated = raw.bytesize > max_body_bytes
          body = truncated ? raw.byteslice(0, max_body_bytes) : raw
        end
        headers = if res.respond_to?(:headers)
                    res.headers
                  elsif res.respond_to?(:to_hash)
                    res.to_hash
                  else
                    {}
                  end
        Response.new(code: res.code, body: body, truncated: truncated, headers: headers, timed_out: timed_out)
      end

      def redirect_target(response, current)
        return nil unless REDIRECT_CODES.include?(response.code.to_i)
        return nil unless response.respond_to?(:[])

        location = response["location"] || response["Location"]
        return nil if location.nil? || location.to_s.empty?

        target = begin
          URI.parse(URI.join(current, location.to_s).to_s)
        rescue URI::Error
          nil
        end
        return nil unless target.is_a?(URI::HTTP) && target.host
        return nil unless target.scheme == current.scheme || (current.scheme == "http" && target.scheme == "https")

        target
      end

      def cross_host?(from, to)
        from.host.to_s.downcase != to.host.to_s.downcase || from.port != to.port
      end

      def strip_credentials(headers)
        headers.reject { |key, _value| CREDENTIAL_HEADERS.include?(key.to_s.downcase) }
      end
    end
  end
end
