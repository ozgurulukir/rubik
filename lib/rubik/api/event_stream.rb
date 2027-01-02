# frozen_string_literal: true

require_relative "../api"
require_relative "../log"
require_relative "../platform"

module Rubik
  module API
    # Thread-safe, transport-neutral event delivery: monotonic seq, bounded
    # ring for late joiners, filtered subscriber callbacks / Thread::Queues,
    # and diagnostic mirroring into Kernel::Dmesg + Rubik::Log.
    #
    # Delivery is serialized by @delivery_mutex held across seq assignment,
    # ring append and subscriber delivery (lock order: @delivery_mutex ->
    # @mutex everywhere, never the inverse), so callback subscribers always
    # observe strictly increasing seq even across concurrent emitters.
    # Callbacks therefore MUST be fast and non-blocking (and must not call
    # #emit reentrantly); queue subscribers are recommended for slow clients.
    #
    # Subscriptions are ctx-scoped by the owner via on_dispose inverses.
    class EventStream
      RING_SIZE = 200
      SUMMARY_CAP = 160

      attr_reader :session_id, :seq

      def initialize(session_id:, dmesg: nil, ring_size: RING_SIZE)
        @session_id = session_id.to_s
        @dmesg = dmesg
        @ring_size = [ring_size.to_i, 1].max
        @ring = []
        @seq = 0
        @subs = {}
        @next_id = 0
        @delivery_mutex = Mutex.new
        @mutex = Mutex.new
      end

      def emit(type, turn_id: nil, **payload)
        # Normalize/validate before acquiring locks so an unknown type or bad
        # payload never burns a seq number. build_event re-runs json_safe
        # idempotently on the already-safe values.
        raise Rubik::API::ContractError, "Unknown contract event type #{type.inspect}" unless Rubik::API::EVENTS.include?(type.to_s)

        safe_payload = payload.each_with_object({}) { |(k, v), out| out[k.to_s] = Rubik::API.json_safe(v) }

        event = nil
        targets = nil
        @delivery_mutex.synchronize do
          @mutex.synchronize do
            @seq += 1
            event = Rubik::API.build_event(type, session_id: @session_id, turn_id: turn_id, seq: @seq, **safe_payload)
            canonical = copy_event(event)
            @ring << canonical
            @ring.shift while @ring.size > @ring_size
            targets = @subs.values.map(&:dup)
          end
          mirror(event)
          targets.each { |sub| deliver(sub, event) }
        end
        copy_event(event)
      end

      # Returns an opaque String handle. With a block, events are delivered to
      # the callback (error-isolated); without one, push onto the subscription's
      # Thread::Queue which the caller reads via #queue_for(handle).
      def subscribe(filter = nil, replay: false, &callback)
        Rubik::API.validate_filter!(filter)
        handle = nil
        snapshot = nil
        sub = nil
        @delivery_mutex.synchronize do
          @mutex.synchronize do
            @next_id += 1
            handle = "sub-#{@next_id}"
            queue = callback ? nil : Thread::Queue.new
            sub = { filter: filter, callback: callback, queue: queue }
            @subs[handle] = sub
            snapshot = @ring.dup if replay
          end
          Array(snapshot).each { |event| deliver(sub, event) }
        end
        handle
      end

      def unsubscribe(handle)
        removed = nil
        @mutex.synchronize { removed = @subs.delete(handle.to_s) }
        removed&.dig(:queue)&.close
        !removed.nil?
      end

      def queue_for(handle)
        @mutex.synchronize { @subs[handle.to_s]&.dig(:queue) }
      end

      def recent_events
        @mutex.synchronize { @ring.map { |event| copy_event(event) } }
      end

      # Inverse factory for ctx.on_dispose: detaches every subscription.
      def dispose
        handles = @mutex.synchronize { @subs.keys }
        handles.each { |handle| unsubscribe(handle) }
      end

      private

      # Isolated copy of a JSON-safe event for the ring and each subscriber,
      # so neither the ring nor sibling subscribers can be mutated by a
      # consumer (including nested payload hashes/arrays).
      def copy_event(value)
        case value
        when Hash then value.each_with_object({}) { |(k, v), out| out[k] = copy_event(v) }
        when Array then value.map { |v| copy_event(v) }
        when String then value.dup
        else value
        end
      end

      def deliver(sub, event)
        snapshot = copy_event(event)
        return unless Rubik::API.matches?(snapshot, sub[:filter])

        if sub[:callback]
          sub[:callback].call(snapshot)
        else
          begin
            sub[:queue]&.push(snapshot)
          rescue ClosedQueueError
            nil
          end
        end
      rescue StandardError => e
        Rubik::Log.warn(:api, "Contract event subscriber failed on #{event['type']}: #{e.class}: #{e.message}")
      end

      def mirror(event)
        summary = event.except(*Rubik::API::EVENT_FIELDS)
                       .map { |k, v| "#{k}=#{v.to_s.tr("\r\n", ' ')[0, SUMMARY_CAP]}" }
                       .join(" ")[0, SUMMARY_CAP * 2]
        level = event["type"] == "error" ? :err : :info
        @dmesg&.log(:api, level, "api_event:#{event['type']}",
                    facility_id: event["turn_id"] || "session",
                    seq: event["seq"], type: event["type"],
                    turn_id: event["turn_id"], detail: summary)
        Rubik::Log.info(:api, "event seq=#{event['seq']} type=#{event['type']} turn_id=#{event['turn_id']} #{summary}")
      rescue StandardError => e
        Rubik::Log.debug(:api, "event mirror failed: #{e.class}: #{e.message}")
      end
    end
  end
end
