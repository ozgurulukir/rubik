# frozen_string_literal: true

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

        private

        def extract_subagent_specs(args)
          list = args["subagents"] || args[:subagents]
          return list.map { |item| normalize_spec(symbolize_keys(item)) } if list.is_a?(Array) && !list.empty?

          role = args["role"] || args[:role]
          prompt = args["prompt"] || args[:prompt]
          return [] unless role && prompt

          [normalize_spec(
            type_name: args["type_name"] || args[:type_name], role: role, prompt: prompt,
            system_prompt: args["system_prompt"] || args[:system_prompt], workspace: args["workspace"] || args[:workspace] || "inherit",
            model: args["model"] || args[:model] || "inherit", max_steps: args["max_steps"] || args[:max_steps],
            detach: args["detach"] || args[:detach],
            depends_on: args["depends_on"] || args[:depends_on]
          )]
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
