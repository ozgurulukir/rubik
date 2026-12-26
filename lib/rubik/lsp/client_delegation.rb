# frozen_string_literal: true

require_relative "client"

module Rubik
  module LSP
    class ClientDelegation
      def initialize(enabled:, client_for:, document_language_id:, snapshot_clients:, inactive_error:, sync_buffer_file: nil)
        @enabled = enabled
        @client_for = client_for
        @document_language_id = document_language_id
        @snapshot_clients = snapshot_clients
        @inactive_error = inactive_error
        @sync_buffer_file = sync_buffer_file || method(:sync_buffer_file)
      end

      def sync_buffer_file(file_path, content)
        return false unless @enabled.call

        with_running_client(file_path, ->(_client) { false }) do |client|
          # Try did_change, or did_open if not yet opened
          if client.document_open?(file_path)
            client.did_change(file_path, content)
          else
            client.did_open(file_path, content, @document_language_id.call(file_path))
          end
        end
      end

      def did_save_file(file_path, content = nil)
        return false unless @enabled.call

        with_running_client(file_path, ->(_client) { false }) do |client|
          client.did_save(file_path, content)
        end
      end

      def did_close_file(file_path)
        return false unless @enabled.call

        with_running_client(file_path, ->(_client) { false }) do |client|
          client.did_close(file_path)
        end
      end

      def sync_buffer_file_if_needed(file_path, buffer_manager)
        return false unless @enabled.call && buffer_manager

        if file_path.nil? || file_path.to_s.strip.empty?
          if buffer_manager.respond_to?(:dirty_files)
            buffer_manager.dirty_files.each_key do |f|
              content = buffer_manager.read(f)
              @sync_buffer_file.call(f, content) if content
            end
          end
          return true
        end

        path_str = file_path.to_s.strip
        needs_sync = begin
          if buffer_manager.respond_to?(:dirty?)
            buffer_manager.method(:dirty?).arity.zero? ? buffer_manager.dirty? : buffer_manager.dirty?(path_str)
          else
            false
          end
        rescue ArgumentError
          buffer_manager.dirty?
        end

        return unless needs_sync

        content = buffer_manager.read(path_str)
        @sync_buffer_file.call(path_str, content) if content
      end

      def diagnostics_for(file_path)
        with_running_client(file_path, ->(_client) { [] }) do |client|
          client.diagnostics_for(file_path)
        end
      end

      def diagnostics_snapshot_for(file_path)
        with_running_client(file_path, ->(_client) { Client::UNAVAILABLE_SNAPSHOT }) do |client|
          client.diagnostics_snapshot_for(file_path)
        end
      end

      def wait_for_diagnostics(file_path, timeout: 0.2)
        with_running_client(file_path, ->(_client) { Client::UNAVAILABLE_SNAPSHOT }) do |client|
          client.wait_for_diagnostics(file_path, timeout: timeout)
        end
      end

      def all_diagnostics
        result = {}
        @snapshot_clients.call.each do |client|
          next unless client.running

          result.merge!(client.all_diagnostics)
        end
        result
      end

      def all_diagnostic_snapshots
        result = {}
        @snapshot_clients.call.each do |client|
          next unless client.running

          result.merge!(client.all_diagnostic_snapshots)
        end
        result
      end

      # Re-issues textDocument/diagnostic pulls for every document still
      # pending (issue #583). Delegates per client; bounded by the client's
      # pull timeout so this can never hang the caller.
      def refresh_pending_diagnostic_snapshots
        @snapshot_clients.call.each do |client|
          next unless client.running

          client.refresh_pending_diagnostic_snapshots
        end
        nil
      end

      def hover(file_path, line, character)
        with_running_client(file_path, ->(client) { { ok: false, error: @inactive_error.call(file_path, client) } }) do |client|
          client.hover(file_path, line, character)
        end
      end

      def definition(file_path, line, character)
        with_running_client(file_path, ->(client) { { ok: false, error: @inactive_error.call(file_path, client) } }) do |client|
          client.definition(file_path, line, character)
        end
      end

      def references(file_path, line, character)
        with_running_client(file_path, ->(client) { { ok: false, error: @inactive_error.call(file_path, client) } }) do |client|
          client.references(file_path, line, character)
        end
      end

      # One running-client funnel for the file-scoped delegation methods:
      # resolves the client and yields it while running; otherwise calls the
      # fallback lambda with the (possibly nil) client. The fallback owns the
      # per-method inactive shape (false, [], the unavailable snapshot, the
      # hover-error hash) so observable outputs stay byte-identical.
      def with_running_client(file_path, fallback)
        client = @client_for.call(file_path)
        return fallback.call(client) unless client&.running

        yield client
      end
    end
  end
end
