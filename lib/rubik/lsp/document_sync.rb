# frozen_string_literal: true

require_relative "../platform"
require_relative "../log"

module Rubik
  module LSP
    # Document synchronization, sync-capability normalization, URI/Windows-path
    # normalization, UTF-16 encoding, and positional request conversion
    # extracted from LSP::Client (issue #1228).
    #
    # Lock-order invariant:
    #   @document_mutex -> @write_mutex -> @transport.mutex
    #   send_document_open_unlocked / send_document_change_unlocked execute
    #   under @document_mutex and invoke @on_document_synced while still
    #   holding @document_mutex inside @document_store.commit.
    class DocumentSync
      def self.normalize_sync_capabilities(value)
        case value
        when Numeric
          change = value.to_i.clamp(0, 2)
          {
            source: :legacy_numeric,
            open_close: change.positive?,
            change: change,
            save: false,
            include_text: false
          }.freeze
        when Hash
          save = value["save"]
          change = (value["change"] || 0).to_i.clamp(0, 2)
          open_close = value.key?("openClose") ? (value["openClose"] == true) : change.positive?
          {
            source: :options,
            open_close: open_close,
            change: change,
            save: !save.nil? && save != false,
            include_text: save.is_a?(Hash) && save["includeText"] == true
          }.freeze
        else
          {
            source: :not_advertised,
            open_close: false,
            change: 0,
            save: false,
            include_text: false
          }.freeze
        end
      end

      def initialize(document_store:, document_mutex:, root_dir:, language:, alive:, running:,
                     sync_capabilities:, send_request:, send_notification:, on_document_synced:)
        @document_store = document_store
        @document_mutex = document_mutex
        @root_dir = root_dir
        @language = language
        @alive = alive
        @running = running
        @sync_capabilities = sync_capabilities
        @send_request = send_request
        @send_notification = send_notification
        @on_document_synced = on_document_synced
      end

      def did_open(file_path, content, language_id = @language)
        return false unless @alive.call && @sync_capabilities.call[:open_close]

        abs_path = normalized_document_path(file_path)
        @document_mutex.synchronize do
          if @document_store.open?(abs_path)
            return true if @document_store.content_for(abs_path) == content

            return send_document_change_unlocked(abs_path, content)
          end

          send_document_open_unlocked(abs_path, content, language_id)
        end
      rescue StandardError => e
        Rubik::Log.warn(:lsp, "did_open failed for #{file_path}: #{e.class}: #{e.message}")
        false
      end

      def did_change(file_path, content)
        return false unless @alive.call

        abs_path = normalized_document_path(file_path)
        @document_mutex.synchronize do
          # An unknown document needs a didOpen, not a delta (issue #1006).
          return send_document_open_unlocked(abs_path, content) unless @document_store.open?(abs_path)

          send_document_change_unlocked(abs_path, content)
        end
      rescue StandardError => e
        Rubik::Log.warn(:lsp, "did_change failed for #{file_path}: #{e.class}: #{e.message}")
        false
      end

      def did_close(file_path)
        return false unless @running.call && @sync_capabilities.call[:open_close]

        abs_path = normalized_document_path(file_path)
        @document_mutex.synchronize do
          return false unless @document_store.open?(abs_path)

          @document_store.commit(abs_path) do
            @document_store.evict(abs_path)
            @send_notification.call("textDocument/didClose", {
                                      textDocument: { uri: document_uri(abs_path) }
                                    })
          end
        end
      rescue StandardError => e
        Rubik::Log.warn(:lsp, "did_close failed for #{file_path}: #{e.class}: #{e.message}")
        false
      end

      def did_save(file_path, content = nil)
        caps = @sync_capabilities.call
        return false unless @alive.call && caps[:save]
        return false if caps[:include_text] && content.nil?

        abs_path = normalized_document_path(file_path)
        params = { textDocument: { uri: document_uri(abs_path) } }
        params[:text] = content if caps[:include_text] && !content.nil?
        @send_notification.call("textDocument/didSave", params)
      rescue StandardError => e
        Rubik::Log.warn(:lsp, "did_save failed for #{file_path}: #{e.class}: #{e.message}")
        false
      end

      def document_open?(file_path)
        return false if file_path.nil? || file_path.to_s.strip.empty?

        abs_path = normalized_document_path(file_path)
        @document_mutex.synchronize { @document_store.open?(abs_path) }
      rescue ArgumentError
        false
      end

      # The collapsed positional query (issue #406): definition, references
      # and hover differ only in the LSP method string (references adds the
      # includeDeclaration context). Adding typeDefinition/implementation is
      # a one-line public wrapper around this helper.
      # +line+ and +character+ arrive as ZERO-BASED Ruby character offsets
      # (the tools subtract 1 from their 1-based UI coordinates). LSP
      # Positions count UTF-16 code units, so the character offset is
      # converted when the open document's line text is available.
      def position_request(method, file_path, line, character, extra_params = {})
        return { ok: false, error: "LSP server not running" } unless @alive.call

        params = {
          textDocument: { uri: document_uri(file_path) },
          position: { line: line, character: lsp_character(file_path, line, character) }
        }.merge(extra_params)
        res = @send_request.call(method, params)

        { ok: true, result: res }
      rescue StandardError => e
        { ok: false, error: e.message }
      end

      # Converts a zero-based Ruby character column to the UTF-16 code-unit
      # offset the LSP wire format requires. Without the open document text
      # there is nothing to convert, so the caller's value is passed through.
      def lsp_character(file_path, line, character)
        offset = character.to_i
        return offset unless offset.positive?

        content = @document_mutex.synchronize do
          @document_store.content_for(normalized_document_path(file_path))
        end
        return offset if content.nil?

        text = content.to_s.split(/\r\n|\n|\r/, -1)[line.to_i]
        text ? utf16_length(text[0, offset]) : offset
      end

      # Shared didOpen transition; callers hold @document_mutex. A failed
      # send restores the pre-transition snapshot (issue #1006).
      def send_document_open_unlocked(abs_path, content, language_id = @language)
        return false unless @alive.call && @sync_capabilities.call[:open_close]

        @document_store.commit(abs_path) do
          version = @document_store.next_version
          @document_store.stage_version(abs_path, content, version)
          sent = @send_notification.call("textDocument/didOpen", {
                                           textDocument: {
                                             uri: document_uri(abs_path),
                                             languageId: language_id.to_s,
                                             version: version,
                                             text: content
                                           }
                                         })
          @on_document_synced.call(abs_path, version) if sent
          Rubik::Log.warn(:lsp, "didOpen write failed for #{abs_path}; document not synced") unless sent
          sent
        end
      end

      def send_document_change_unlocked(abs_path, content)
        return false unless @sync_capabilities.call[:change].to_i.positive?
        return false unless @document_store.open?(abs_path)
        return true if @document_store.content_for(abs_path) == content

        old_content = @document_store.content_for(abs_path)
        @document_store.commit(abs_path) do
          version = @document_store.next_version
          @document_store.stage_version(abs_path, content, version)
          sent = @send_notification.call("textDocument/didChange", {
                                           textDocument: {
                                             uri: document_uri(abs_path),
                                             version: version
                                           },
                                           contentChanges: build_content_changes(old_content, content)
                                         })
          @on_document_synced.call(abs_path, version) if sent
          sent
        end
      end

      # Spec 3.17: Full sync (kind 1) replaces the whole document with a
      # range-less change event. Incremental sync (kind 2) REQUIRES a range —
      # a range-less event is invalid there, and servers that honor the spec
      # (e.g. ruby-lsp, the default ruby server, or typeprof as a fallback)
      # drop or misapply it. For incremental servers we send ONE edit spanning the
      # entire OLD document, which is semantically a full replacement but
      # structurally spec-valid.
      # Character offsets are UTF-16 code units per the LSP spec.
      def build_content_changes(old_content, new_content)
        return [{ text: new_content }] unless @sync_capabilities.call[:change].to_i == 2
        return [{ text: new_content }] if old_content.nil?

        old_content = old_content.to_s
        [{
          range: {
            start: { line: 0, character: 0 },
            end: end_position_for(old_content)
          },
          text: new_content
        }]
      end

      # LSP Position for the exclusive end of content: last line index and
      # the line's length in UTF-16 code units (the spec's offset unit —
      # Ruby String#length counts characters, which diverges for astral-plane
      # code points that encode as surrogate pairs). Empty or nil content
      # resolves to line 0 character 0 (preventing invalid negative line indices).
      def end_position_for(content)
        return { line: 0, character: 0 } if content.nil? || content.empty?

        lines = content.split(/\r\n|\n|\r/, -1)
        last_line = [lines.length - 1, 0].max
        last_text = lines.last.to_s
        { line: last_line, character: utf16_length(last_text) }
      end

      def utf16_length(text)
        str = text.to_s
        str = str.encode("UTF-16LE", invalid: :replace, undef: :replace) unless str.encoding == Encoding::UTF_16LE
        str.bytesize / 2
      rescue StandardError
        text.to_s.length
      end

      def normalize_sync_capabilities(value)
        self.class.normalize_sync_capabilities(value)
      end

      def normalized_document_path(file_path)
        raise ArgumentError, "file_path cannot be nil or empty" if file_path.nil? || file_path.to_s.strip.empty?

        return normalize_windows_document_path(file_path) if windows_document_path?(file_path) || windows_document_path?(@root_dir)

        path = Rubik::Platform.expand_path(file_path, @root_dir)
        Rubik::Platform.normalize_path(path)
      end

      def windows_document_path?(path)
        path.to_s.match?(%r{\A[A-Za-z]:[\\/]}) || path.to_s.start_with?("\\\\")
      end

      def normalize_windows_document_path(file_path)
        raw = file_path.to_s.tr("\\", "/")
        root = @root_dir.to_s.tr("\\", "/")
        combined = if raw.match?(%r{\A[A-Za-z]:/}) || raw.start_with?("//")
                     raw
                   else
                     "#{root}/#{raw}"
                   end

        prefix = combined.match(%r{\A([A-Za-z]:|//[^/]+/[^/]+)})&.[](1)
        segments = combined.delete_prefix(prefix.to_s).split("/").each_with_object([]) do |segment, result|
          next if segment.empty? || segment == "."

          segment == ".." ? result.pop : result << segment
        end
        [prefix, *segments].compact.reject(&:empty?).join("/").downcase
      end

      def document_uri(file_path)
        Rubik::Platform.to_file_uri(normalized_document_path(file_path))
      end
    end
  end
end
