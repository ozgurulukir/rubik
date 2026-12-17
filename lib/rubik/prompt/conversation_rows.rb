# frozen_string_literal: true

require_relative "../llm/message_shapes"

module Rubik
  module Prompt
    # Single owner of the conversation-row wire dialect (Candidate 7, arch-deepening 2026-10-08).
    # History rows arrive in two dialects: symbol-keyed ({ role:, content: } — everything this
    # runtime pushes) and string-keyed (restored sessions, external providers). Every probe below
    # is pure; append_notice! is the only mutator (bang = in-place, explicit per side-effect policy).
    module ConversationRows
      module_function

      # The runtime emits orientation rows itself (issue #340) and Orientation.orientation_message?
      # recognizes the tag pair AND this hint literally — including its `<2-3 terms>` placeholder.
      # Escaping such a restored row hides it and suppresses the once-per-session injection, so a
      # genuine orientation row is passed through untouched.
      ORIENTATION_OPEN_TAG = "<vakanuvis_orientation>"
      ORIENTATION_DEPTH_HINT = "Ask `vakanuvis(action: 'recall', query: '<2-3 terms>')` for depth."
      # Issue #1034: only the full generated shape (open tag + topic header +
      # close tag) is exempt from escaping; a forged marker pair is not.
      ORIENTATION_TOPIC_HEADER = "Recorded topics ("
      ORIENTATION_CLOSE_TAG = "</vakanuvis_orientation>"

      # Row guard: nils and non-hash junk rows appear from restored sessions and test doubles.
      def row?(row) = row.is_a?(Hash)

      # Raw read in both dialects (no type coercion — callers keep their own nil/to_s handling).
      def value_of(row, key) = row[key] || row[key.to_s]

      # Role read, both dialects, stringified (the `(row[:role] || row["role"]).to_s` idiom).
      def role_of(row) = value_of(row, :role).to_s

      # Content read, both dialects. Returns the raw value (may be nil) — callers keep .to_s logic.
      def content_of(row) = value_of(row, :content)

      # Key resolution for WRITES: a row carrying the symbol key is written back on the symbol;
      # anything else (string-keyed, or missing the key) uses the STRING key. Load-bearing asymmetry.
      def resolve_key(row, key)
        sym = key.to_sym
        row.key?(sym) ? sym : key.to_s
      end

      def content_key_of(row) = resolve_key(row, :content)

      # Merge-policy predicate. Deliberately NOT role_of-based: exact string equality
      # (a Symbol :user role must NOT match), preserving current behavior bit-for-bit.
      def user_row?(row) = row[:role] == "user" || row["role"] == "user"

      # Dialogue turn sanitizer for prior history and session restoration. Defends against
      # unauthorized role injection (e.g. injected "system" role) and unescaped pin tags.
      def sanitize_dialogue_turn(turn)
        return nil unless row?(turn)

        role = role_of(turn).strip.downcase
        return nil unless ["user", "assistant", "tool"].include?(role)

        raw_content = content_of(turn)
        tool_calls = Rubik::LLM::MessageShapes.history_tool_calls(value_of(turn, :tool_calls))
        tool_call_id = value_of(turn, :tool_call_id)
        tool_name = value_of(turn, :tool_name)

        empty_content = raw_content.nil? || (raw_content.is_a?(Array) ? raw_content.empty? : raw_content.to_s.strip.empty?)
        no_tools = tool_calls.empty? && tool_call_id.nil?
        return nil if empty_content && no_tools

        # Issue #889: block-array content passes through as blocks (never
        # to_s); user-row escaping touches only text values inside blocks.
        content = raw_content.is_a?(Array) ? raw_content : raw_content.to_s
        if role == "user"
          # Restored user rows may carry ANY structural tag; escape all (#698).
          probe = content.is_a?(Array) ? (content.grep(Hash).filter_map { |b| b["text"] || b[:text] } + content.grep(String)).join("\n") : content
          genuine_orientation = probe.include?(ORIENTATION_OPEN_TAG) && probe.include?(ORIENTATION_TOPIC_HEADER) && probe.include?(ORIENTATION_CLOSE_TAG)
          content = escape_user_content(content) unless genuine_orientation
        end

        sanitized = { role: role, content: content }
        sanitized[:tool_calls] = tool_calls unless tool_calls.empty?
        # Issue #888/#909: thinking and Responses reasoning items survive
        # restore; each formatter narrows to its own dialect on replay.
        blocks = Rubik::LLM::MessageShapes.restorable_reasoning_blocks(value_of(turn, :reasoning_blocks))
        sanitized[:reasoning_blocks] = blocks unless blocks.empty?
        sanitized[:tool_call_id] = tool_call_id.to_s if tool_call_id
        sanitized[:tool_name] = tool_name.to_s if tool_name
        sanitized
      end

      # Escape structural tags in user content (#698/#889): non-String text goes through to_s;
      # text blocks are rebuilt with stringified keys (no unescaped :text twin); String entries
      # become escaped text blocks and other non-Hash entries are dropped (nothing bypasses).
      def escape_user_content(content)
        return content.to_s.gsub("<", "&lt;").gsub(">", "&gt;") unless content.is_a?(Array)

        content.filter_map do |entry|
          next({ "type" => "text", "text" => entry.gsub("<", "&lt;").gsub(">", "&gt;") }) if entry.is_a?(String)
          next nil unless entry.is_a?(Hash)

          text = entry["text"] || entry[:text]
          text ? entry.transform_keys(&:to_s).merge("text" => text.to_s.gsub("<", "&lt;").gsub(">", "&gt;")) : entry
        end
      end

      # Notice-merge policy, previously duplicated in Orchestrator::Loop#merge_notice_block_into_history!
      # and Lifecycle#inject_subagent_notice_into_conversation_history!. Mutates history in place and
      # returns it (both call sites are statement-position and rely on the in-place mutation).
      # Semantics (byte-identical to both originals): empty history or non-user trailing row -> push
      # { role: "user", content: payload } with SYMBOL keys; trailing user row -> append on its existing
      # key dialect ("existing\n\npayload", or a new text block for Array content); empty/absent content
      # gets the payload directly (absent key resolves to the STRING "content" key — see resolve_key).
      def append_notice!(history, xml_payload)
        raise ArgumentError, "history must be an Array, got #{history.class}" unless history.is_a?(Array)

        last = history.last
        if last && user_row?(last)
          key = content_key_of(last)
          existing = last[key]
          last[key] = if existing.is_a?(Array)
                        existing + [{ "type" => "text", "text" => xml_payload }]
                      elsif existing.to_s.empty?
                        xml_payload
                      else
                        "#{existing}\n\n#{xml_payload}"
                      end
        else
          history << { role: "user", content: xml_payload }
        end
        history
      end
    end
  end
end
