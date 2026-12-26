# frozen_string_literal: true

require_relative "../platform"
require_relative "../log"

module Rubik
  module LSP
    # Pull and push diagnostics state machine extracted from LSP::Client
    # (issue #1227).
    #
    # Lock-order invariant:
    #   @document_mutex -> @write_mutex -> @transport.mutex
    #   @pull_mutex is strictly a leaf lock — it must NEVER acquire
    #   @document_mutex, @write_mutex, or @transport.mutex.
    class Diagnostics
      # Bounds every textDocument/diagnostic pull. The reader thread of the
      # pull answers through the transport's response correlation; if the
      # server stalls, the pull times out here, the snapshot stays :pending,
      # and waiters fall through their own bounded timeout. Keeps the
      # lsp_diagnostics tool from ever hanging on a wedged server.
      DIAGNOSTIC_PULL_TIMEOUT = 5

      # The snapshot shape returned when no running client holds the
      # document — one home shared by Client rescue paths and the Manager's
      # inactive fallbacks, so the contract gains a key once, not 4×.
      UNAVAILABLE_SNAPSHOT = {
        state: :unavailable, diagnostics: [].freeze, document_version: nil, published_version: nil
      }.freeze

      def initialize(document_store:, document_mutex:, transport:, alive:, normalize_path:, document_uri:)
        @document_store = document_store
        @document_mutex = document_mutex
        @transport = transport
        @alive = alive
        @normalize_path = normalize_path
        @document_uri = document_uri

        # Populated from the initialize response (see Client#start): true when
        # the server advertises `diagnosticProvider`, meaning diagnostics must
        # be pulled via textDocument/diagnostic instead of (or in addition to)
        # push publishDiagnostics.
        @pull_diagnostics = false
        # Per-path dedupe guard for in-flight pulls. A generation token
        # invalidates results from a previous incarnation (issue #1006).
        @pull_in_flight = {}
        @pull_generation = 0
        @pull_mutex = Mutex.new
      end

      def reset_pull_state!
        @pull_mutex.synchronize do
          @pull_generation += 1
          @pull_in_flight.clear
        end
      end

      def configure_from_capabilities(server_capabilities)
        @pull_diagnostics = pull_diagnostics_advertised?(server_capabilities)
      end

      def pull_diagnostics?
        @pull_diagnostics == true
      end

      # Called from Client#send_document_open_unlocked /
      # send_document_change_unlocked while @document_mutex is held.
      def trigger_pull_unlocked(abs_path, version)
        return false unless pull_diagnostics?

        send_pull_diagnostics_unlocked(abs_path, version)
      end

      def handle_publish_diagnostics(params)
        params ||= {}
        uri = params["uri"].to_s
        raw_path = Rubik::Platform.from_file_uri(uri)
        norm_path = @normalize_path.call(raw_path)
        diags = params["diagnostics"].is_a?(Array) ? params["diagnostics"] : []
        published_version = params["version"]

        @document_mutex.synchronize do
          # Ignore diagnostics for never-opened or closed documents (issues
          # #697, #1133) so unrelated/stale files never leak into the prompt.
          next unless @document_store.open?(norm_path)

          @document_store.record_diagnostics(norm_path, diags, published_version)
        end
      end

      def diagnostics_for(file_path)
        diagnostics_snapshot_for(file_path)[:diagnostics]
      end

      def all_diagnostics
        @document_store.all_diagnostics
      end

      def diagnostics_snapshot_for(file_path)
        abs_path = @normalize_path.call(file_path)
        snapshot = @document_store.diagnostic_snapshot(abs_path)
        refresh_diagnostics_via_pull(abs_path) if pull_diagnostics? && snapshot[:state] == :pending
        snapshot
      rescue ArgumentError, TypeError
        UNAVAILABLE_SNAPSHOT
      end

      def wait_for_diagnostics(file_path, timeout: 0.2)
        abs_path = @normalize_path.call(file_path)
        # Issue a pull whenever a pull-capable server has the document open
        # and we do not yet hold a versioned answer for its current version
        # (:pending) — repeated calls for an already-answered version are
        # deduplicated by the in-flight registry, and :fresh results from a
        # combined push+pull server are returned as-is (freshest data wins).
        refresh_diagnostics_via_pull(abs_path) if pull_diagnostics? && @document_store.open?(abs_path) &&
                                                  @document_store.diagnostic_snapshot(abs_path)[:state] == :pending
        @document_store.await_diagnostics(abs_path, timeout)
      rescue ArgumentError, TypeError
        UNAVAILABLE_SNAPSHOT
      end

      def all_diagnostic_snapshots
        @document_store.all_diagnostic_snapshots
      end

      # Workspace-wide pull refresh (issue #583): re-issue pulls for every
      # document whose snapshot is still :pending. Bounded by the pull
      # timeout on the client side and by the caller's wait on the tool
      # side; a wedged server leaves snapshots :pending rather than
      # hanging the surface.
      def refresh_pending_diagnostic_snapshots
        return unless pull_diagnostics?

        @document_store.all_diagnostic_snapshots.each do |path, snapshot|
          refresh_diagnostics_via_pull(path) if snapshot[:state] == :pending
        end
        nil
      end

      # ---- Pull diagnostics (issue #583). Servers that advertise
      # ---- `diagnosticProvider` (e.g. ruby-lsp, the DEFAULT ruby server,
      # ---- or typeprof as a fallback) never push
      # ---- publishDiagnostics; without an explicit textDocument/diagnostic
      # ---- request the document stays :pending forever and every
      # ---- diagnostics surface reports nothing. Pulls ride the
      # ---- transport's own request correlation: send_request blocks its
      # ---- own thread until the response is matched, so no response can
      # ---- dead-letter, and results are version-guarded on apply so a
      # ---- stale async pull can never clobber a newer snapshot.

      # Fire-and-forget pull, called with @document_mutex held (didOpen /
      # didChange paths). Deduplicated per (path, version) so tight polling
      # loops (diagnostics_snapshot_for) cannot spawn unbounded threads.
      def send_pull_diagnostics_unlocked(abs_path, version)
        return false unless @alive.call
        return false if @pull_mutex.synchronize { @pull_in_flight[abs_path] == version }

        generation = @pull_mutex.synchronize do
          @pull_in_flight[abs_path] = version
          @pull_generation
        end
        uri = @document_uri.call(abs_path)
        Thread.new do
          result = @transport.send_request(
            "textDocument/diagnostic",
            { textDocument: { uri: uri } },
            timeout: DIAGNOSTIC_PULL_TIMEOUT
          )
          apply_pull_diagnostics_result(abs_path, version, result, generation: generation)
        rescue StandardError => e
          # Timeout / transport failure: the snapshot simply stays :pending
          # and waiters fall through their bounded timeout. Never raise
          # out of an unowned thread.
          Rubik::Log.warn(:lsp, "diagnostic pull failed for #{abs_path}: #{e.class}: #{e.message}")
        ensure
          @pull_mutex.synchronize do
            @pull_in_flight.delete(abs_path) if generation == @pull_generation && @pull_in_flight[abs_path] == version
          end
        end
        true
      end

      # Applies a textDocument/diagnostic response. Non-hash results carry
      # no items to install; `kind: "unchanged"` confirms previously recorded
      # diagnostics remain valid for the current document version. Payloads are
      # applied only when the document still sits at the pulled version, so
      # stale async results (a slow server answering after a further edit) are
      # discarded instead of clobbering the newer snapshot. relatedDocuments
      # entries (cross-file diagnostics for OTHER documents, issue #585) are
      # recorded through the same version-guarded path; entries for documents
      # rubik never opened are skipped without erroring.
      def apply_pull_diagnostics_result(abs_path, pulled_version, result, generation: nil)
        return unless result.is_a?(Hash)

        @document_mutex.synchronize do
          # Check the incarnation while holding the document lock so a
          # restart cannot interleave before the write (issue #1006).
          if generation && @pull_mutex.synchronize { generation != @pull_generation }
            Rubik::Log.debug(:lsp, "discarded stale diagnostic pull for #{abs_path}")
            return
          end

          current = @document_store.version_for(abs_path)
          return unless current == pulled_version

          if result["kind"] == "unchanged"
            existing = @document_store.diagnostic_snapshot(abs_path)[:diagnostics]
            @document_store.record_diagnostics(abs_path, existing, current)
          else
            items = result["items"].is_a?(Array) ? result["items"] : []
            # A pull issued at didOpen can land after a richer push for the
            # same version; an empty pull must not erase that data (issue #697).
            existing = @document_store.diagnostic_snapshot(abs_path)
            keep_push = items.empty? && existing[:state] == :fresh &&
                        existing[:published_version] == current && !existing[:diagnostics].empty?
            @document_store.record_diagnostics(abs_path, keep_push ? existing[:diagnostics] : items, current)
          end

          record_related_documents(result["relatedDocuments"])
        end
        nil
      rescue StandardError => e
        Rubik::Log.warn(:lsp, "diagnostic pull result dropped for #{abs_path}: #{e.class}: #{e.message}")
        nil
      end

      # Records cross-file diagnostics from a pull response's relatedDocuments
      # map (DocumentUri -> diagnostic report, issue #585). Each entry goes
      # through the same version-guarded record_diagnostics path as the pulled
      # document; documents rubik never opened (or closed since) are skipped
      # without erroring — a pull response may legitimately reference files
      # outside this client's document store.
      def record_related_documents(related)
        return unless related.is_a?(Hash)

        related.each do |uri, report|
          next unless report.is_a?(Hash)

          begin
            raw_path = Rubik::Platform.from_file_uri(uri)
            path = @normalize_path.call(raw_path)
            next unless @document_store.open?(path)

            current = @document_store.version_for(path)
            next unless current

            # The report carries its own version; using the current document
            # version would disguise a stale cross-file report as fresh.
            reported = report["version"]
            version = reported.is_a?(Numeric) ? reported : current
            items = report["items"].is_a?(Array) ? report["items"] : []
            @document_store.record_diagnostics(path, items, version)
          rescue StandardError => e
            Rubik::Log.warn(:lsp, "relatedDocument entry skipped for #{uri}: #{e.class}: #{e.message}")
          end
        end
      end

      private

      # diagnosticProvider may be a boolean or an options object.
      def pull_diagnostics_advertised?(capabilities)
        provider = capabilities["diagnosticProvider"]
        provider == true || provider.is_a?(Hash)
      end

      # Refresh entry used by wait_for_diagnostics / diagnostics_snapshot_for
      # when the snapshot is still :pending (covers lost or timed-out pulls).
      def refresh_diagnostics_via_pull(abs_path)
        @document_mutex.synchronize do
          return unless @document_store.open?(abs_path)

          version = @document_store.version_for(abs_path)
          send_pull_diagnostics_unlocked(abs_path, version) if version
        end
        nil
      rescue StandardError => e
        Rubik::Log.warn(:lsp, "diagnostic refresh failed for #{abs_path}: #{e.class}: #{e.message}")
        nil
      end
    end
  end
end
