# frozen_string_literal: true

require_relative "../log"

module Rubik
  module Text
    # Internal content-block dialect (issue #889): message content is a
    # String or an Array of typed block hashes with string keys:
    #   {"type" => "text",     "text" => String}
    #   {"type" => "image",    "url" => String}
    #   {"type" => "image",    "data" => base64, "media_type" => "image/png"}
    #   {"type" => "document", "text" => String}
    #   {"type" => "document", "data" => base64, "media_type" => "application/pdf"}
    # Formatters translate per dialect at the wire edge; persisted history
    # rows keep this internal shape. to_blocks passes unknown types through
    # internally, but translate drops them (with a warn) at the wire edge.
    module ContentBlocks
      module_function

      def blocks?(content)
        content.is_a?(Array)
      end

      def empty?(content)
        return true if content.nil?
        return content.empty? if content.is_a?(Array)

        content.to_s.empty?
      end

      # Plain-text projection: text blocks (and bare String entries) joined,
      # other blocks/entries skipped. Non-String text values join via to_s.
      def text_of(content)
        return content.to_s unless content.is_a?(Array)

        content.filter_map do |entry|
          if entry.is_a?(Hash)
            entry["text"] || entry[:text]
          elsif entry.is_a?(String)
            entry
          end
        end.join("\n")
      end

      def stringify(block)
        return block unless block.is_a?(Hash)

        block.each_with_object({}) { |(k, v), h| h[k.to_s] = v }
      end

      # Normalize a String/Array content value into a blocks Array
      # (String -> one text block when non-empty).
      def to_blocks(content)
        return content.grep(Hash).map { |b| stringify(b) } if content.is_a?(Array)
        return [] if content.nil? || content.to_s.empty?

        [{ "type" => "text", "text" => content.to_s }]
      end

      # Wire-edge translation: entries are normalized first (Hashes as-is
      # with stringified keys, Strings wrapped as text blocks, everything
      # else dropped with a warn) so a malformed entry can never crash the
      # formatter or leak a raw value into a wire array. Unknown block
      # types and image/document blocks with neither url nor data are
      # likewise dropped here (to_blocks keeps its internal passthrough).
      def translate(content, dialect)
        return content unless content.is_a?(Array)

        normalized = normalize_wire_blocks(content)
        case dialect
        when :anthropic then normalized.filter_map { |b| anthropic_block(b) }
        when :ollama then text_of(normalized)
        else normalized.filter_map { |b| openai_block(b) }
        end
      end

      def normalize_wire_blocks(content)
        content.filter_map { |entry| wire_block(entry) }
      end

      def wire_block(entry)
        return stringify(entry) if entry.is_a?(Hash)
        return { "type" => "text", "text" => entry } if entry.is_a?(String)

        Rubik::Log.warn(:llm, "dropping non-hash content block (class=#{entry.class}) at the wire edge")
        nil
      end

      # "" is truthy in Ruby, so blank url/data must count as absent —
      # otherwise they reach the wire as empty-string payloads.
      def present?(value)
        !value.nil? && !value.to_s.strip.empty?
      end

      def data_uri(data, media_type, fallback)
        raw = data.to_s
        return raw if raw.start_with?("data:")

        "data:#{present?(media_type) ? media_type : fallback};base64,#{raw}"
      end

      def drop_block!(reason, block)
        type = block.is_a?(Hash) ? block["type"] : block.class
        Rubik::Log.warn(:llm, "dropping content block at the wire edge (#{reason}): type=#{type.inspect}")
        nil
      end

      def openai_block(block)
        b = wire_block(block)
        return nil if b.nil?

        case b["type"].to_s
        when "text"
          { "type" => "text", "text" => b["text"].to_s }
        when "image"
          if present?(b["url"])
            { "type" => "image_url", "image_url" => { "url" => b["url"].to_s } }
          elsif present?(b["data"])
            { "type" => "image_url", "image_url" => { "url" => data_uri(b["data"], b["media_type"], "image/png") } }
          else
            drop_block!("image block has neither url nor data", b)
          end
        when "document"
          if present?(b["text"])
            { "type" => "text", "text" => b["text"].to_s }
          elsif present?(b["data"])
            { "type" => "file", "file" => { "file_data" => data_uri(b["data"], b["media_type"], "application/pdf") } }
          else
            drop_block!("document block has neither text nor data", b)
          end
        else
          drop_block!("unknown block type", b)
        end
      end

      def anthropic_block(block)
        b = wire_block(block)
        return nil if b.nil?

        case b["type"].to_s
        when "text"
          { "type" => "text", "text" => b["text"].to_s }
        when "image"
          if present?(b["url"])
            { "type" => "image", "source" => { "type" => "url", "url" => b["url"].to_s } }
          elsif present?(b["data"])
            source = { "type" => "base64", "media_type" => b["media_type"] || "image/png", "data" => b["data"].to_s }
            { "type" => "image", "source" => source }
          else
            drop_block!("image block has neither url nor data", b)
          end
        when "document"
          if present?(b["text"])
            source = { "type" => "text", "media_type" => "text/plain", "data" => b["text"].to_s }
            { "type" => "document", "source" => source }
          elsif present?(b["data"])
            source = { "type" => "base64", "media_type" => b["media_type"] || "application/pdf", "data" => b["data"].to_s }
            { "type" => "document", "source" => source }
          else
            drop_block!("document block has neither text nor data", b)
          end
        else
          drop_block!("unknown block type", b)
        end
      end
    end
  end
end
