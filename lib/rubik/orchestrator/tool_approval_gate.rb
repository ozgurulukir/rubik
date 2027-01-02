# frozen_string_literal: true

require_relative "../coeffects"
require_relative "../tools/result"

module Rubik
  module Orchestrator
    # Additive tool-call approval seam (issue #1375): when a headless core
    # provides Coeffects::API_APPROVAL, StepExecutor consults it before tool
    # dispatch. Unsatisfied in the REPL -> nil/no-op, byte-identical behaviour.
    module ToolApprovalGate
      module_function

      # Returns [allowed, effective_args]. Fail-closed to [false, args] on an
      # unexpected verdict shape.
      def resolve(ctx, tool_instance, tool_args, call_id: nil)
        handler = Rubik::Coeffects.get(ctx, Rubik::Coeffects::API_APPROVAL)
        return [true, tool_args] unless handler.respond_to?(:call)

        verdict = handler.call(tool: tool_instance.name, tool_name: tool_instance.name,
                               args: tool_args, risk: tool_instance.risk.to_s, call_id: call_id)
        return [true, tool_args] if verdict.nil? || verdict == true
        return [false, tool_args] unless verdict.is_a?(Hash)

        decision = (verdict["decision"] || verdict[:decision] || (verdict["allow"] ? "allow" : "deny")).to_s
        return [false, tool_args] unless ["allow", "allow_always"].include?(decision)

        edited = verdict["args"] || verdict[:args]
        [true, edited.is_a?(Hash) ? edited : tool_args]
      end

      # Headless pre-execution preflight: returns {allowed:, args:, breaker:,
      # blocked_by_circuit:} or nil when API_APPROVAL is unsatisfied (REPL).
      # Calls on_tool_call before consulting the approval gate so
      # approval_requested follows the tool_call event; a circuit-blocked call
      # skips approval entirely (no prompt for a tool that will not execute).
      def execution_preflight(ctx, tool_instance, tool_args, call_id:, breaker_factory:, on_tool_call:)
        return nil unless Rubik::Coeffects.get(ctx, Rubik::Coeffects::API_APPROVAL).respond_to?(:call)

        breaker = breaker_factory.call
        blocked = breaker && !breaker.allow?(tool_instance.name)
        on_tool_call.call
        allowed, effective_args = blocked ? [true, tool_args] : resolve(ctx, tool_instance, tool_args, call_id: call_id)
        { allowed: allowed, args: effective_args, breaker: breaker, blocked_by_circuit: blocked }
      end

      def denied_result(tool_name, call_id)
        message = "Tool '#{tool_name}' denied by approval"
        Rubik::Tools::Result.new(tool_name: tool_name, call_id: call_id, status: :error,
                                 error: message, output: message, duration_ms: 0.0)
      end
    end
  end
end
