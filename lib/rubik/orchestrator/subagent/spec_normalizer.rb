# frozen_string_literal: true

require_relative "../../workspace_mode"

module Rubik
  module Orchestrator
    module Subagent
      # Model args -> spawn specs. Pure and tool-agnostic, so the builtin
      # tool page stays under its hygiene cap. Sets :type_inferred when the
      # tier is guessed (issue #722) so the caller sees the choice.
      module SpecNormalizer
        # Read-only intent leads. A research request may mention an action
        # verb later ("Research how to create a plugin"), so only the lead
        # decides the tier — matching keywords anywhere grants write tools
        # the caller never asked for (issue #731).
        RESEARCH_LEAD = /
          \A(?:research|investigate|explore|explain|analy[sz]e|review|check|find|
              understand|summari[sz]e|survey|compare|evaluate|examine|inspect|
              assess|look|search|discover|audit|study|report)\b
        /ix

        # Imperative code-change leads are the only signal broad enough to
        # infer the coder tier (write/execute grants).
        CODE_CHANGE_LEAD = /
          \A(?:fix|patch|implement|refactor|write|create|modify|edit|debug|add|
              remove|rename|move|update|delete|replace|migrate|rewrite|adjust|
              change|introduce|extract|split|merge|wire|integrate|test)\b
        /ix

        # Conversational lead-ins are stripped before the first verb is
        # inspected, so "Please implement…" still reads as imperative.
        POLITE_PREFIX = /
          \A(?:(?:please|kindly|can\s+you|could\s+you|would\s+you|will\s+you|
                 i\s+want\s+you\s+to|i\s+need\s+you\s+to|i['’]d\s+like\s+you\s+to|
                 help\s+me(?:\s+to)?|go\s+ahead\s+and|your\s+(?:task|job)\s+is\s+to|
                 we\s+(?:should|need\s+to)|let['’]s)\b[\s,:]*)+
        /ix

        # The batch and single shapes are disjoint (#812). A blended call used
        # to drop the outer keys silently: outer role/prompt vanished (the
        # item's missing role then crashed validation) and — quieter, worse —
        # an outer type_name was discarded, turning a write-capable coder
        # request into a read-only research agent. Reject the blend instead.
        AMBIGUOUS_BATCH_MESSAGE = "Ambiguous invoke_subagent call: provide either `subagents:` (each item carries " \
                                  "its own role and prompt) or the single form (role + prompt [+ type_name]), not both."

        private

        def extract_subagent_specs(args)
          list = args["subagents"] || args[:subagents]

          if list.is_a?(Array) && !list.empty?
            return spec_contract_error(AMBIGUOUS_BATCH_MESSAGE) if blended_single_keys?(args)

            return normalize_batch_specs(list)
          end

          role = args["role"] || args[:role]
          prompt = args["prompt"] || args[:prompt]
          return [] unless role && prompt

          [normalize_spec(
            type_name: args["type_name"] || args[:type_name], role: role, prompt: prompt,
            system_prompt: args["system_prompt"] || args[:system_prompt],
            workspace: args["workspace"] || args[:workspace] || Rubik::WorkspaceMode::DEFAULT,
            model: args["model"] || args[:model] || "inherit", max_steps: args["max_steps"] || args[:max_steps],
            detach: args["detach"] || args[:detach],
            depends_on: args["depends_on"] || args[:depends_on]
          )]
        end

        # The batch and single shapes are disjoint (#812): see AMBIGUOUS_BATCH_MESSAGE.
        def blended_single_keys?(args)
          [:role, :prompt, :type_name].any? do |key|
            (args[key.to_s] || args[key]).to_s.strip != ""
          end
        end

        # Validate first, then normalize: valid input keeps returning the
        # Array contract (callers pin it), violations return a per-index
        # error naming the offending item.
        def normalize_batch_specs(list)
          list.each_with_index do |item, index|
            return spec_contract_error("subagents[#{index}] must be an object with `role` and `prompt`.") unless item.is_a?(Hash)

            spec = symbolize_keys(item)
            return spec_contract_error("subagents[#{index}].role is missing or empty (2-5 word job title).") if spec[:role].to_s.strip.empty?

            return spec_contract_error("subagents[#{index}].prompt is missing or empty.") if spec[:prompt].to_s.strip.empty?
          end
          list.map { |item| normalize_spec(symbolize_keys(item)) }
        end

        # Contract violations RETURN an error instead of raising (#812): the
        # call site (invoke_subagent) sits outside the tool's begin/rescue,
        # so a raise would escape as a step-executor exception instead of a
        # friendly tool error. The constant resolves lazily so this module
        # stays loadable standalone; without the tool plane, an error-shaped
        # Hash carries the same message.
        def spec_contract_error(message)
          if defined?(Rubik::Tools::ToolOutput)
            Rubik::Tools::ToolOutput.error(message)
          else
            { error: message }
          end
        end

        def normalize_spec(spec)
          spec[:type_name] = spec[:type_name].to_s.strip
          if spec[:type_name].empty?
            spec[:type_name] = code_modification_prompt?(spec[:role], spec[:prompt]) ? "coder" : "research"
            spec[:type_inferred] = true
          end
          # max_steps stays raw: Budget.normalize_max_steps is the single gate.
          spec
        end

        def code_modification_prompt?(role, prompt)
          text = prompt.to_s.strip.sub(POLITE_PREFIX, "")
          return false if text.match?(RESEARCH_LEAD)
          return true if text.match?(CODE_CHANGE_LEAD)

          # No imperative lead: default to read-only. The role only matters
          # when the caller omitted a prompt entirely.
          return false unless text.empty?

          role.to_s.match?(CODE_CHANGE_LEAD)
        end

        def inferred_tier_note(specs)
          tiers = specs.select { |s| s[:type_inferred] }.map { |s| s[:type_name] }.tally
          return nil if tiers.empty?

          detail = tiers.map { |tier, count| "#{tier}×#{count}" }.join(", ")
          "Type tier inferred for #{tiers.values.sum} subagent(s) with no type_name (#{detail}); " \
            "pass type_name explicitly to control the tool surface."
        end

        def symbolize_keys(hash)
          hash.is_a?(Hash) ? hash.transform_keys(&:to_sym) : {}
        end
      end
    end
  end
end
