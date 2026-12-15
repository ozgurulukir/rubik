# frozen_string_literal: true

require_relative "../llm/tool_call_id"

module Rubik
  class Config
    # Issue #774: a malformed dotted path cannot be addressed by fetch or
    # delete and corrupts the merged layer — set("ui.", 2) replaced the whole
    # ui section with an Integer (split drops the trailing empty segment),
    # set("agent.max_steps.y", 6) wrote through a typed leaf, set("", 1)
    # planted a nil key — and every later persisted save then failed with
    # persist_failed until the bad key was removed. One home validates such
    # keys at the write boundary, before any mutation.
    module KeyPath
      # Issue #997: strict UTF-8 transcode, or nil when the bytes cannot be
      # represented faithfully — invalid UTF-8 (`valid_encoding?` false),
      # BINARY bytes >= 0x80 (UndefinedConversionError on encode), or any
      # other undefined conversion. The shared trim leaf transcodes with
      # :replace, which silently rewrites such bytes; callers that must
      # pass invalid input through to keyed validation (Schema.coerce) or
      # reject it keyed (the segment check below) need the strict form.
      # Valid Latin-1 and BINARY-ASCII transcode cleanly and return UTF-8.
      def self.strict_transcode_utf8(text)
        return nil unless text.valid_encoding?

        text.encode(Encoding::UTF_8)
      rescue EncodingError, ArgumentError
        nil
      end

      # Rejects empty / dot-only path segments and traversal through a typed
      # leaf or an existing scalar node. `root_hash` (the current layer) is
      # optional: without it only the structural segment checks run.
      # `allow_edge_padded` (delete only, issue #997): a shadow segment
      # persisted before the edge check existed must stay removable —
      # delete cannot plant a shadow, so only the edge-whitespace/encoding
      # segment check is skipped; empty-segment structural checks still run.
      def self.valid_config_key_path!(key, root_hash = nil, allow_edge_padded: false)
        str = key.to_s
        # Issue #997: invalid UTF-8 raised a bare "invalid byte sequence"
        # from the split below; reject keyed first. BINARY/Latin-1 report
        # valid_encoding? true and are handled per-segment instead.
        raise ArgumentError, "invalid config key #{str.inspect}: invalid encoding" if !allow_edge_padded && !str.valid_encoding?

        segments = begin
          str.split(".", -1)
        rescue ArgumentError, EncodingError
          # Only reachable on the delete path (strict mode pre-checked
          # above): an unsplittable key has no segments to check and
          # delete callers pass no root_hash, so nothing else remains
          # to validate before removal.
          raise ArgumentError, "invalid config key #{str.inspect}: invalid encoding" unless allow_edge_padded

          nil
        end
        return str if segments.nil?
        # "" splits to [], "ui." keeps its trailing empty only with limit -1.
        raise ArgumentError, "invalid config key #{str.inspect}: empty path segments are not allowed" if segments.empty? || segments.any?(&:empty?)

        unless allow_edge_padded
          # Issue #991 (minor note A): an edge-padded segment ("security\u00A0")
          # would write an inert shadow key no exact fetch can ever read —
          # reject it at the write boundary instead of planting it. Invalid
          # UTF-8 segments (leaf nil) are rejected the same way. Interior
          # spaces ("my provider") stay legal: only edges are checked.
          # Issue #997: compare against the strictly transcoded segment so
          # valid Latin-1 segments ("s\xE9curity") pass while edge-padded
          # ones (Latin-1 0xA0 at an edge) still reject.
          segments.each do |segment|
            segment_utf8 = strict_transcode_utf8(segment)
            trimmed = segment_utf8 && Rubik::LLM::ToolCallId.trim_unicode_whitespace(segment_utf8)
            if trimmed.nil? || trimmed != segment_utf8
              raise ArgumentError, "invalid config key #{str.inspect}: path segment #{segment.inspect} " \
                                   "must not have leading/trailing whitespace or invalid encoding"
            end
          end
        end

        return unless root_hash.is_a?(Hash)

        node = root_hash
        traversed = []
        segments[0..-2].each do |segment|
          traversed << segment
          joined = traversed.join(".")
          if Rubik::Config::Schema::DEFINITIONS.key?(joined)
            raise ArgumentError, "invalid config key #{str.inspect}: '#{joined}' is a typed value; " \
                                 "it cannot be written through as a section"
          end

          child = node[segment]
          if !child.nil? && !child.is_a?(Hash)
            raise ArgumentError, "invalid config key #{str.inspect}: '#{joined}' holds a scalar; " \
                                 "write one of its leaf keys instead"
          end

          node = child.is_a?(Hash) ? child : {}
        end
        str
      end

      # Issue #997: whole-section Hash writes only ever validated the top
      # dotted key, so a padded nested key ("command_allowlist\u00A0")
      # planted an inert shadow no exact fetch can read. Validate every
      # nested key by its joined full dotted path (structural + edge
      # checks only, no root_hash): interior spaces stay legal,
      # edge-padded or invalid-encoding nested keys raise keyed. Hashes
      # inside Arrays are walked for completeness.
      def self.validate_nested_keys!(hash, prefix)
        return unless hash.is_a?(Hash)

        hash.each do |k, v|
          full = join_key_segment(prefix, k)
          valid_config_key_path!(full)
          validate_nested_value_keys!(v, full)
        end
      end

      def self.validate_nested_value_keys!(value, prefix)
        case value
        when Hash then validate_nested_keys!(value, prefix)
        when Array then value.each { |el| validate_nested_value_keys!(el, prefix) }
        end
      end

      def self.join_key_segment(prefix, key)
        prefix.empty? ? key.to_s : "#{prefix}.#{key}"
      rescue Encoding::CompatibilityError
        raise ArgumentError, "invalid config key #{prefix.inspect}.#{key.inspect}: incompatible encodings"
      end
    end
  end
end
