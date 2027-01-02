# frozen_string_literal: true

require_relative "../api"
require_relative "../log"

module Rubik
  module API
    # ctx-scoped approval suspension (issue #1375). Turns park on a per-approval
    # Thread::Queue instead of a console prompt; front-ends resolve by
    # approval_id. Dispose wakes every waiter with a deny verdict so no turn
    # thread can be stranded after core teardown.
    class ApprovalGate
      attr_reader :pending

      def initialize(event_stream:)
        @events = event_stream
        @pending = {}
        @always_allowed = {}
        # Session-scoped cache of approved (tool, canonical args) pairs. A
        # nested UI_APPROVAL confirmation for the same tool call (e.g.
        # run_command's CommandGate) is suppressed after API_APPROVAL allow;
        # denies and timeouts are never cached.
        @approved_keys = {}
        @next_id = 0
        @mutex = Mutex.new
        @disposed = false
      end

      # Provided as Coeffects::API_APPROVAL. Returns a verdict Hash
      # ({"decision" => "allow"|"deny"|"allow_always", "args" => ...}) or
      # :denied; StepExecutor consumes the decision and edited args.
      def tool_handler(policy: :risky)
        lambda do |tool:, args:, risk:, **_rest|
          # Clear the thread's approval marker for this call: a second tool
          # call that did not pass API_APPROVAL must not inherit the previous
          # call's UI_APPROVAL suppression.
          Thread.current[:rubik_api_approved_key] = nil
          return { "decision" => "allow" } unless needs_approval?(tool, risk, policy)

          verdict = request(tool: tool.to_s, args: args, risk: risk.to_s,
                            turn_id: Thread.current[:rubik_api_turn_id])
          verdict == :denied ? { "decision" => "deny" } : verdict
        end
      end

      # Provided as Coeffects::UI_APPROVAL for Security::ApprovalBroker /
      # ApprovalFlow (the existing confirmation seam). Returns "y"/"n".
      def ui_approval_handler
        lambda do |question, default: "n"|
          key = Thread.current[:rubik_api_approved_key]
          return "y" if key && @mutex.synchronize { @approved_keys.key?(key) }

          verdict = request(tool: "confirmation", args: { "question" => question.to_s },
                            risk: "confirmation", question: question.to_s,
                            turn_id: Thread.current[:rubik_api_turn_id])
          return "n" if verdict == :denied

          ["allow", "allow_always"].include?(verdict["decision"]) ? "y" : default.to_s
        end
      end

      def request(tool:, args: {}, risk: "unknown", turn_id: nil, question: nil)
        entry = nil
        @mutex.synchronize do
          if @disposed == false && @always_allowed.key?(tool.to_s)
            key = approval_key(tool, args)
            @approved_keys[key] = true
            Thread.current[:rubik_api_approved_key] = key
            return { "decision" => "allow_always" }
          end
          return :denied if @disposed

          @next_id += 1
          approval_id = "appr-#{@next_id}"
          entry = { "approval_id" => approval_id, "tool" => tool.to_s, "args" => Rubik::API.json_safe(args),
                    "risk" => risk.to_s, "turn_id" => turn_id&.to_s, "question" => question,
                    "queue" => Thread::Queue.new, "resolved" => false }
          @pending[approval_id] = entry
        end

        @events.emit("approval_requested", turn_id: turn_id, approval_id: entry["approval_id"],
                                           tool: entry["tool"], args: entry["args"], risk: entry["risk"],
                                           question: entry["question"])
        verdict = nil
        begin
          verdict = entry["queue"].pop
        ensure
          # A cancelled/interrupted turn never reaches resolve; delete the
          # pending entry and emit a cancellation denial so snapshots do not
          # retain ghost approvals. A normal resolve marks entry["resolved"]
          # before pushing the verdict, so this branch is a no-op there.
          cleaned = false
          @mutex.synchronize do
            next if entry["resolved"]

            entry["resolved"] = true
            @pending.delete(entry["approval_id"])
            cleaned = true
          end
          if cleaned
            begin
              @events.emit("approval_resolved", turn_id: entry["turn_id"], approval_id: entry["approval_id"],
                                                tool: entry["tool"], decision: "deny", reason: "cancelled")
            rescue StandardError => e
              Rubik::Log.warn(:api, "approval cancellation emit failed: #{e.class}: #{e.message}")
            end
          end
        end
        Thread.current[:rubik_api_approved_key] = approval_key(tool, args) if verdict.is_a?(Hash) && ["allow", "allow_always"].include?(verdict["decision"])
        verdict || { "decision" => "deny" }
      end

      def resolve(approval_id, decision, args: nil)
        normalized = Rubik::API.validate_decision!(decision)
        Rubik::API.validate_json_safe_bounds!(args) if args.is_a?(Hash)
        entry = nil
        @mutex.synchronize do
          entry = @pending[approval_id.to_s]
          return false unless entry && !entry["resolved"]

          entry["resolved"] = true
          @always_allowed[entry["tool"]] = true if normalized == "allow_always"
          @approved_keys[approval_key(entry["tool"], entry["args"])] = true if ["allow", "allow_always"].include?(normalized)
          @pending.delete(approval_id.to_s)
        end

        verdict = { "decision" => normalized }
        verdict["args"] = Rubik::API.json_safe(args) if args.is_a?(Hash)
        resolution_payload = { turn_id: entry["turn_id"], approval_id: entry["approval_id"],
                               tool: entry["tool"], decision: normalized }
        resolution_payload[:args] = verdict["args"] if verdict.key?("args")
        @events.emit("approval_resolved", **resolution_payload)
        entry["queue"].push(verdict)
        true
      rescue ClosedQueueError
        false
      end

      def snapshot
        @mutex.synchronize do
          @pending.values.reject { |e| e["resolved"] }.map do |e|
            { "approval_id" => e["approval_id"], "tool" => e["tool"], "args" => e["args"],
              "risk" => e["risk"], "turn_id" => e["turn_id"] }
          end
        end
      end

      # ctx.on_dispose inverse: fail-closed release of every parked turn.
      def dispose
        entries = @mutex.synchronize do
          @disposed = true
          taken = @pending.values
          taken.each { |e| e["resolved"] = true }
          @pending.clear
          @approved_keys.clear
          taken
        end
        entries.each do |entry|
          @events.emit("approval_resolved", turn_id: entry["turn_id"], approval_id: entry["approval_id"],
                                            tool: entry["tool"], decision: "deny", reason: "core_disposed")
          begin
            entry["queue"].push({ "decision" => "deny" })
          rescue ClosedQueueError
            nil
          end
        end
        entries.size
      end

      private

      def approval_key(tool, args)
        [tool.to_s, Rubik::API.json_safe(args || {})]
      end

      def needs_approval?(tool, risk, policy)
        return false if @always_allowed.key?(tool.to_s)
        return true if policy == :all
        return false if policy == :none
        return policy.call(tool: tool.to_s, risk: risk.to_s) if policy.respond_to?(:call)

        ["write", "execute"].include?(risk.to_s)
      end
    end
  end
end
