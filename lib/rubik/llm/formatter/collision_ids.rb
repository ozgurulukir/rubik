# frozen_string_literal: true

module Rubik
  module LLM
    class BaseFormatter
      # Collision-identity helpers for formatter wire ids (issue #935):
      # seeded seen-id sets, positional fallbacks suffixed until unique,
      # and FIFO pairing of id-less tool-result rows. Stateless — the
      # seen set is a local passed around by the formatters — so these
      # stay protected instance methods mixed into BaseFormatter.
      module CollisionIds
        protected

        # Wire id for a tool-result row (issue #885): an explicit id wins and
        # consumes its pending entry; an id-less row pairs FIFO with the
        # nearest preceding unanswered call; with none pending, a positional
        # fallback suffixed via unique_fallback_id until unique against every
        # id already seen in this history (issue #929).
        def resolve_tool_result_id(message, pending_call_ids, message_index, seen_call_ids)
          explicit = extract_call_id(message)
          if explicit
            idx = pending_call_ids.index(explicit)
            pending_call_ids.delete_at(idx) if idx
            seen_call_ids << explicit
            explicit
          else
            pending = pending_call_ids.shift
            return pending if pending

            unique_fallback_id("call_fmt_#{message_index}_0", seen_call_ids).tap { |id| seen_call_ids << id }
          end
        end

        # Every explicit call/tool-result id in the history, seeded before
        # formatting so a positional fallback cannot collide with a real id
        # anywhere in the history — earlier, already-answered, or later
        # (issue #929).
        def seeded_seen_call_ids(messages)
          seen = Set.new
          history_rows(messages).each do |m|
            next unless m.is_a?(Hash)

            if extract_role(m) == "tool"
              id = extract_call_id(m)
              seen << id if id
            else
              tcs = extract_tool_calls(m)
              next unless tcs.is_a?(Array)

              tcs.each do |tc|
                next unless tc.is_a?(Hash)

                id = extract_call_id(tc)
                seen << id if id
              end
            end
          end
          seen
        end

        # Wire id for one assistant tool call (issue #929): an explicit id
        # wins; a positional fallback is suffixed until it collides with
        # nothing already emitted in this history. The chosen id is
        # registered in +seen_call_ids+ either way.
        def wire_call_id(tool_call, fallback_base, seen_call_ids)
          call_id = extract_call_id(tool_call) || unique_fallback_id(fallback_base, seen_call_ids)
          seen_call_ids << call_id
          call_id
        end

        def unique_fallback_id(base, seen_call_ids)
          candidate = base
          counter = 1
          while seen_call_ids.include?(candidate)
            counter += 1
            candidate = "#{base}_#{counter}"
          end
          candidate
        end
      end
    end
  end
end
