# frozen_string_literal: true

module Rubik
  module LLM
    # Internal content-block dialect (issue #889): message content is a
    # String or an Array of typed block hashes with string keys:
    #   {"type" => "text",     "text" => String}
    #   {"type" => "image",    "url" => String}
    #   {"type" => "image",    "data" => base64, "media_type" => "image/png"}
    #   {"type" => "document", "text" => String}
    #   {"type" => "document", "data" => base64, "media_type" => "application/pdf"}
    # Formatters translate per dialect at the wire edge; persisted history
    # rows keep this internal shape. Unknown block types pass through with
    # stringified keys so nothing is silently dropped at this layer.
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

      # Plain-text projection: text blocks joined, other blocks skipped.
      def text_of(content)
        return content.to_s unless content.is_a?(Array)

        content.grep(Hash).filter_map { |b| b["text"] || b[:text] }.join("\n")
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

      def translate(content, dialect)
        return content unless content.is_a?(Array)

        case dialect
        when :anthropic then content.map { |b| anthropic_block(b) }
        when :ollama then text_of(content)
        else content.map { |b| openai_block(b) }
        end
      end

      def openai_block(block)
        b = stringify(block)
        case b["type"]
        when "text"
          { "type" => "text", "text" => b["text"].to_s }
        when "image"
          url = b["url"] || (b["data"] ? "data:#{b['media_type'] || 'image/png'};base64,#{b['data']}" : nil)
          { "type" => "image_url", "image_url" => { "url" => url.to_s } }
        when "document"
          if b["text"]
            { "type" => "text", "text" => b["text"].to_s }
          else
            { "type" => "file", "file" => { "file_data" => b["data"].to_s } }
          end
        else
          b
        end
      end

      def anthropic_block(block)
        b = stringify(block)
        case b["type"]
        when "text"
          { "type" => "text", "text" => b["text"].to_s }
        when "image"
          source = if b["url"]
                     { "type" => "url", "url" => b["url"].to_s }
                   else
                     { "type" => "base64", "media_type" => b["media_type"] || "image/png", "data" => b["data"].to_s }
                   end
          { "type" => "image", "source" => source }
        when "document"
          source = if b["text"]
                     { "type" => "text", "data" => b["text"].to_s }
                   else
                     { "type" => "base64", "media_type" => b["media_type"] || "application/pdf", "data" => b["data"].to_s }
                   end
          { "type" => "document", "source" => source }
        else
          b
        end
      end
    end
  end
end
