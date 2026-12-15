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
      # Rejects empty / dot-only path segments and traversal through a typed
      # leaf or an existing scalar node. `root_hash` (the current layer) is
      # optional: without it only the structural segment checks run.
      def self.valid_config_key_path!(key, root_hash = nil)
        str = key.to_s
        segments = str.split(".", -1)
        # "" splits to [], "ui." keeps its trailing empty only with limit -1.
        raise ArgumentError, "invalid config key #{str.inspect}: empty path segments are not allowed" if segments.empty? || segments.any?(&:empty?)

        # Issue #991 (minor note A): an edge-padded segment ("security\u00A0")
        # would write an inert shadow key no exact fetch can ever read —
        # reject it at the write boundary instead of planting it. Invalid
        # UTF-8 segments (leaf nil) are rejected the same way. Interior
        # spaces ("my provider") stay legal: only edges are checked.
        segments.each do |segment|
          trimmed = Rubik::LLM::ToolCallId.trim_unicode_whitespace(segment)
          if trimmed.nil? || trimmed != segment
            raise ArgumentError, "invalid config key #{str.inspect}: path segment #{segment.inspect} " \
                                 "must not have leading/trailing whitespace or invalid encoding"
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
    end
  end
end
