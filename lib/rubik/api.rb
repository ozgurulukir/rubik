# frozen_string_literal: true

require_relative "errors"

# Rubik headless-core command/event contract (issue #1375).
#
# This entrypoint is deliberately lightweight: it defines the versioned wire
# vocabulary, payload builders/validators and the error family only. Loading it
# must not pull orchestrator, tools, runtime, repl/, ui/ or the line editor. The
# implementation lives in `rubik/api/core` (autoloaded on first HeadlessCore
# reference, or required explicitly by a headless client).
module Rubik
  module API
    API_VERSION = "1.0"

    COMMANDS = [
      "submit_prompt", "cancel", "resolve_approval", "run_command", "subscribe", "unsubscribe", "snapshot", "notify"
    ].freeze

    EVENTS = [
      "turn_started", "turn_finished", "assistant_delta", "assistant_message",
      "tool_call", "tool_result", "approval_requested", "approval_resolved",
      "notice", "buffer_changed", "error"
    ].freeze

    TURN_KINDS = ["completed", "cancelled", "error"].freeze
    APPROVAL_DECISIONS = ["allow", "deny", "allow_always"].freeze
    NOTICE_KINDS = ["info", "warning", "wake"].freeze

    EVENT_FIELDS = ["v", "seq", "ts", "session_id", "turn_id", "type"].freeze
    FILTER_FIELDS = ["types", "session_id", "turn_id"].freeze
    MAX_JSON_ARRAY_ITEMS = 200
    MAX_JSON_DEPTH = 8

    # Contract violation (bad command name, decision, filter or payload).
    class Error < Rubik::Error; end
    class ContractError < Error; end

    autoload :HeadlessCore, "rubik/api/core"

    module_function

    # Builds a JSON-serializable event hash. String keys throughout; all nested
    # values are normalized through json_safe so no Symbol or Ruby object can
    # leak to a front-end transport.
    def build_event(type, session_id:, turn_id: nil, seq: nil, timestamp: nil, **payload)
      type_str = type.to_s
      raise ContractError, "Unknown contract event type #{type.inspect}" unless EVENTS.include?(type_str)

      event = {
        "v" => API_VERSION,
        "seq" => seq.to_i,
        "ts" => (timestamp || Time.now.utc.iso8601(3)).to_s,
        "session_id" => session_id.to_s,
        "turn_id" => turn_id&.to_s,
        "type" => type_str
      }
      payload.each { |key, value| event[key.to_s] = json_safe(value) unless EVENT_FIELDS.include?(key.to_s) }
      event
    end

    def valid_event?(event)
      return false unless event.is_a?(Hash)

      EVENTS.include?(event["type"]) && event["seq"].is_a?(Integer) &&
        event["session_id"].is_a?(String) && event["ts"].is_a?(String) &&
        event["v"] == API_VERSION && (event["turn_id"].nil? || event["turn_id"].is_a?(String))
    end

    # Filter shape: nil (all events) or Hash with optional types / session_id /
    # turn_id. nil or absent values are wildcards. Unknown keys or event types
    # are contract violations, caught eagerly at subscribe time.
    def validate_filter!(filter)
      return filter if filter.nil?

      raise ContractError, "Subscription filter must be a Hash or nil (got #{filter.class})" unless filter.is_a?(Hash)

      unknown = filter.keys.map(&:to_s) - FILTER_FIELDS
      raise ContractError, "Unknown subscription filter key(s): #{unknown.join(', ')}; allowed: #{FILTER_FIELDS.join(', ')}" unless unknown.empty?

      types = filter["types"] || filter[:types]
      unless types.nil?
        bad = Array(types).map(&:to_s) - EVENTS
        raise ContractError, "Unknown event type(s) in subscription filter: #{bad.join(', ')}" unless bad.empty?
      end
      filter
    end

    def matches?(event, filter)
      return true if filter.nil?

      validate_filter!(filter)
      types = filter["types"] || filter[:types]
      if types
        wanted = Array(types).map(&:to_s)
        return false unless wanted.include?(event["type"])
      end
      ["session_id", "turn_id"].each do |field|
        wanted = filter[field] || filter[field.to_sym]
        return false unless wanted.nil? || wanted.to_s == event[field]
      end
      true
    end

    # Recursive JSON-shape normalizer: primitives pass through, Hash keys and
    # Symbol values become Strings, anything else becomes its String form.
    # Non-finite Floats become their String form ("NaN"/"Infinity") so
    # JSON.generate never fails on a contract event.
    def json_safe(value, depth: 0)
      return nil if value.nil?
      return value if value == true || value == false || value.is_a?(String) || value.is_a?(Integer)
      return value.to_s if value.is_a?(Float) && !value.finite?
      return value if value.is_a?(Float)
      return "..." if depth >= MAX_JSON_DEPTH

      case value
      when Hash
        value.each_with_object({}) { |(k, v), out| out[k.to_s] = json_safe(v, depth: depth + 1) }
      when Array
        value.first(MAX_JSON_ARRAY_ITEMS).map { |v| json_safe(v, depth: depth + 1) }
      else
        value.to_s
      end
    end

    # Raises before json_safe runs when a payload would be silently truncated
    # (critical paths such as edited approval args must not lose data).
    def validate_json_safe_bounds!(value, depth: 0)
      case value
      when Hash, Array
        raise ContractError, "Payload nesting exceeds depth limit of #{MAX_JSON_DEPTH}" if depth >= MAX_JSON_DEPTH
      end
      case value
      when Hash
        value.each_value { |v| validate_json_safe_bounds!(v, depth: depth + 1) }
      when Array
        raise ContractError, "Payload array exceeds #{MAX_JSON_ARRAY_ITEMS}-element limit" if value.size > MAX_JSON_ARRAY_ITEMS

        value.each { |v| validate_json_safe_bounds!(v, depth: depth + 1) }
      end
    end

    def validate_decision!(decision)
      normalized = decision.to_s
      return normalized if APPROVAL_DECISIONS.include?(normalized)

      raise ContractError, "Invalid approval decision #{decision.inspect}; expected one of #{APPROVAL_DECISIONS.join(', ')}"
    end

    def validate_command!(command)
      normalized = command.to_s.strip.delete_prefix("!").downcase
      return normalized unless normalized.empty?

      raise ContractError, "Bang command line must not be blank"
    end
  end
end
