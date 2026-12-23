# frozen_string_literal: true

require "json"
require_relative "../security/redactor"

module Rubik
  module LLM
    class Chunk
      # Issue #881/#908: under the default merge polarity a genuinely second
      # same-index call is silently concatenated into the first. Surface a
      # diagnostic (observability only — dispatch still merges, first
      # id/tool win) when the incoming call looks new: changed id with a
      # different tool, a fresh "{" after the slot's args already parse as a
      # complete object, or a wholesale args hash overwriting a non-empty
      # slot. Fires once per slot; legit rotation (same tool, incomplete
      # args) stays silent. Extracted from Chunk::Assembler to keep the
      # assembler under the module hygiene cap.
      class SuspectedSecondCall
        def initialize(split_on_new_id:, on_suspected_second_call: nil)
          @split_on_new_id = split_on_new_id == true
          @on_suspected_second_call = on_suspected_second_call
          @noted = {}
        end

        def notify(key, slot, new_id, new_tool, args_delta:, wholesale:)
          return if @split_on_new_id
          return unless slot && !@noted[key]
          return unless slot["id"] || slot["tool"] || slot["args"] || !slot["args_json"].to_s.strip.empty?

          present = ->(value) { !value.nil? && !value.to_s.empty? }
          changed_tool = present.call(new_id) && present.call(slot["id"]) && slot["id"] != new_id &&
                         present.call(new_tool) && present.call(slot["tool"]) && slot["tool"] != new_tool
          # Same call echoed via a second channel (delta + raw both carrying
          # the same id/tool with complete args) is not a second call: gate
          # fresh/overwrite on not-same-call so the echo stays silent.
          # changed_tool already implies a different call.
          same_call = present.call(new_id) && present.call(slot["id"]) && slot["id"] == new_id &&
                      (!present.call(new_tool) || !present.call(slot["tool"]) || slot["tool"] == new_tool)
          fresh = !same_call && args_delta.lstrip.start_with?("{") && complete_json_object?(slot["args_json"])
          overwrite = !same_call && !wholesale.nil? && (slot["args"] || !slot["args_json"].to_s.strip.empty?)
          return unless changed_tool || fresh || overwrite

          @noted[key] = true
          report(slot["tool"] || new_tool, args_delta.empty? ? wholesale.to_s : args_delta)
        end

        private

        def report(tool, fragment)
          if @on_suspected_second_call
            begin
              @on_suspected_second_call.call(tool, fragment)
            rescue StandardError => e
              Rubik::Log.warn(:llm, "suspected-second-call callback failed: #{e.message}") if defined?(Rubik::Log)
            end
          elsif defined?(Rubik::Log)
            redacted = Rubik::Security::Redactor.redact(fragment.to_s)
            Rubik::Log.warn(:llm, "suspected second tool call merged at same stream index (tool=#{tool}); " \
                                  "arguments fragment: #{redacted[0, 200]}")
          end
        end

        def complete_json_object?(str)
          JSON.parse(str.to_s.strip).is_a?(Hash)
        rescue JSON::ParserError
          false
        end
      end
    end
  end
end
