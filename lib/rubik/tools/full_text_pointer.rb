# frozen_string_literal: true

require_relative "../log"
require_relative "../platform"
require_relative "../security/redactor"
require_relative "../uris"

module Rubik
  module Tools
    # Truncated text shown to the model carries a pointer to the full copy in
    # rubik://storage so the agent can retrieve it in band. Redaction runs
    # before any durable write; raw tool output is never persisted. With no
    # store wired the seam is a no-op, so output stays byte-identical.
    module FullTextPointer
      ENTITY_TYPE = "note" # reuse Store::TYPES; no new entity type
      TAG = "truncated-full-text"
      MARKER = "[Rubik] Full text:"

      module_function

      # True when text already carries an in-band recovery pointer. A
      # pointer-bearing body must never be stored as another pointer's "full
      # copy" — that would nest pointers and orphan the original note.
      def self.marker?(text)
        text.to_s.include?(MARKER)
      end

      def attach(store:, full_text:, trunc:, title:)
        return nil unless trunc[:truncated] && store
        return nil if marker?(full_text)

        uri = persist(store, full_text, title)
        return nil unless uri

        "\n#{MARKER} #{uri} — read_file(path: ...) retrieves the full, redacted text."
      end

      def persist(store, full_text, title)
        redacted = Rubik::Security::Redactor.redact(full_text.to_s)
        record = store.put(type: ENTITY_TYPE, title: title.to_s, body: redacted, tags: [TAG])
        Rubik::Uris.storage_entity(project: record["project"], type: ENTITY_TYPE, id: record["id"])
      rescue StandardError => e
        Rubik::Log.warn(:tools, "[Rubik] full-text pointer not saved: #{e.class}: #{Rubik::Platform.safe_utf8(e.message)}")
        nil
      end
      private_class_method :persist
    end
  end
end
