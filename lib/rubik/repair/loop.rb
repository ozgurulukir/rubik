# frozen_string_literal: true

require "json"
require "tempfile"
require_relative "../llm/session_header"
require_relative "../orchestrator/provider_resolver"

module Rubik
  module Repair
    class Loop
      attr_reader :max_attempts, :attempts_made, :config

      def initialize(provider:, buffer_manager:, snapshot_store:, adapter_registry:, max_attempts: nil, config: nil,
                     session_key: nil)
        @provider = provider
        @buffer_manager = buffer_manager
        @snapshot_store = snapshot_store
        @adapter_registry = adapter_registry
        @config = config
        @session_key = session_key
        @max_attempts = (max_attempts || config&.fetch("repair.max_attempts", 3) || 3).to_i
        @attempts_made = 0
      end

      def repair(diagnostics, target_file, lang = :ruby)
        @attempts_made = 0
        current_diag = diagnostics
        baseline_recorded = false

        while @attempts_made < @max_attempts
          @attempts_made += 1

          # Capture the pre-repair state once so an aborted attempt restores
          # pending edits instead of an empty buffer (issue #544).
          unless baseline_recorded
            @snapshot_store.record_baseline(@buffer_manager)
            baseline_recorded = true
          end

          @snapshot_store.create_snapshot(@buffer_manager)

          begin
            prompt = build_repair_prompt(current_diag, target_file, @attempts_made)
            # Same per-provider session header as every other lane — repair is
            # auxiliary traffic on the SAME conversation for the gateway.
            header_opts = Rubik::LLM::SessionHeader.apply!(
              {},
              provider_key: Rubik::Orchestrator::ProviderResolver.new(provider: @provider, config: @config).registry_key,
              config: @config,
              session_key: @session_key
            )
            res = @provider.complete([{ role: "user", content: prompt }], header_opts)
            proposed_code = extract_code(res.text)

            if proposed_code.empty?
              @snapshot_store.undo(@buffer_manager)
              next
            end

            @buffer_manager.write(target_file, proposed_code)

            # Verify syntax against in-memory buffer via tempfile
            check_res = check_buffer_syntax(target_file, lang)

            return { ok: true, attempts: @attempts_made, code: proposed_code } if check_res[:ok]

            if check_res[:unverified]
              @snapshot_store.undo(@buffer_manager)
              return { ok: false, attempts: @attempts_made, unverified: true, error: check_res[:error] }
            end

            current_diag = Rubik::Diagnostics::Parser.parse(check_res[:output], lang)
            @snapshot_store.undo(@buffer_manager)
          rescue StandardError => e
            @snapshot_store.undo(@buffer_manager)
            return { ok: false, attempts: @attempts_made, error: "#{e.class}: #{e.message}" }
          end
        end

        { ok: false, attempts: @attempts_made, last_diagnostics: current_diag }
      end

      private

      def check_buffer_syntax(target_file, lang)
        adapter = @adapter_registry.get(lang.to_s)
        return { ok: false, unverified: true, error: "No adapter registered for #{lang}" } unless adapter
        if adapter.respond_to?(:verifies_file_path?) && !adapter.verifies_file_path?
          return { ok: false, unverified: true, error: "Adapter for #{lang} cannot verify a scratch file" }
        end

        content = @buffer_manager.read(target_file)
        ext = File.extname(target_file)

        Tempfile.create(["rubik_repair_", ext]) do |tmp|
          tmp.write(content)
          tmp.flush
          adapter.check_syntax(tmp.path)
        end
      end

      def build_repair_prompt(diagnostics, target_file, attempt_num)
        diag_str = diagnostics.map { |d| d.format_prompt_snippet(nil, @buffer_manager.root_dir, @buffer_manager) }.join("\n\n")
        current_content = @buffer_manager.read(target_file) || ""

        <<~PROMPT
          You are repairing code that failed with compiler/test errors.
          Attempt #{attempt_num} of #{@max_attempts}.

          Target File: #{target_file}
          Current Content:
          ```
          #{escape_fences(current_content)}
          ```

          Diagnostics:
          #{escape_fences(diag_str)}

          Output ONLY the corrected code for #{target_file} wrapped in ```code``` blocks.
        PROMPT
      end

      # A model often shows an illustrative snippet before the actual fix.
      # Use the largest well-formed fenced block, not the first one (#698).
      # The regex requires the opening fence to end with a newline, so inline
      # "```label```" fragments are not mistaken for blocks.
      def extract_code(text)
        return text.strip unless text.include?("```")

        blocks = []
        cursor = 0
        while (open = text.index("```", cursor))
          newline = text.index("\n", open + 3)
          break unless newline

          close = text.index("```", newline + 1)
          break unless close

          blocks << text[(newline + 1)...close].strip
          cursor = close + 3
        end
        # An empty fenced response means "no code", not "use the fences".
        blocks.reject!(&:empty?)
        blocks.max_by(&:length) || ""
      end

      # Model-authored content must not be able to close the prompt's fences
      # early and inject instructions as ordinary text (issue #698).
      def escape_fences(text)
        text.to_s.gsub("```") { "\\`\\`\\`" }
      end
    end
  end
end
