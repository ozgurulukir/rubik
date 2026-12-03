# frozen_string_literal: true

module Rubik
  module Orchestrator
    module Subagent
      # Model args -> spawn specs. Pure and tool-agnostic, so the builtin
      # tool page stays under its hygiene cap. Sets :type_inferred when the
      # tier is guessed (issue #722) so the caller sees the choice.
      module SpecNormalizer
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
          "#{role} #{prompt}".match?(/\b(fix|patch|implement|refactor|write|create|modify|edit|debug)\b/i)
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
