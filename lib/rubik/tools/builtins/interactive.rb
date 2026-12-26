# frozen_string_literal: true

require_relative "../base"
require_relative "../output"
require_relative "../../coeffects"

module Rubik
  module Tools
    # Prompts the human operator with structured questions to resolve ambiguity,
    # clarify design decisions, or choose between implementation paths (Plan 92).
    # Subagent plane: when the SUBAGENT_QUESTION_ASKER coeffect is satisfied on
    # the runtime context (supervisor#spawn provides the instance into its child
    # context), the question routes to the maestro instead of a human dialog — the
    # caller blocks until the maestro answers via send_message or the question times
    # out. No REQUIRES constant on purpose: the root agent must keep the tool.
    class AskQuestionTool < BaseTool
      attr_reader :shell, :dialog

      DECLARATION = Declaration.new(
        name: "ask_question", aliases: ["ask", "question"],
        description: "Ask a structured question with selectable options — either to the human operator, " \
                     "or, from a subagent, to the maestro supervisor (blocks until answered).",
        risk: :read, archetypes: [:research, :coder],
        params_schema: {
          type: "object",
          properties: {
            "questions" => {
              type: "array",
              description: "List of questions to ask the operator.",
              items: {
                type: "object",
                properties: {
                  "question" => { type: "string", description: "The clear question text to display." },
                  "options" => {
                    type: "array",
                    items: { type: "string" },
                    minItems: 2,
                    description: "List of selectable answer options (at least 2). Recommended option should be prefixed with '(Recommended)'."
                  },
                  "is_multi_select" => { type: "boolean", description: "True if multiple options can be chosen simultaneously." }
                },
                required: ["question", "options"]
              }
            }
          },
          required: ["questions"]
        }
      )
      ANSI_ESCAPE_RE = %r{
        \e\][^\a\e]*(?:\a|\e\\|\z|(?=\e))
        | \u009d[^\a\u009c]*(?:\a|\u009c|\z)
        | (?:\e[PX^_]|\u0090|\u0098|\u009e|\u009f)[^\e\u009c]*(?:\e\\|\u009c|\z)
        | (?:\e\[|\u009b)[0-?]*[ -/]*[@-~]
        | \e[()*+-][\x20-\x7e]
        | \e[0-~]
        | [\e\u0080-\u009f]
      }x
      CONTROL_CHARS_RE = /[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]/

      def initialize(shell: nil, dialog: nil, runtime_context: nil)
        super(DECLARATION)
        @shell = shell
        @dialog = dialog
        @runtime_context = runtime_context
      end

      # Subagent-plane rebind (ScopedRegistry delegate): a worker never pops a
      # HUMAN dialog — it asks the maestro supervisor through the child ctx.
      def rebind_to(ctx)
        self.class.new(shell: nil, runtime_context: ctx)
      end

      def execute(args = {})
        raw_questions = args["questions"] || args[:questions]
        raw_questions = [args] if raw_questions.nil? && (args["question"] || args[:question])
        return ToolOutput.error("Missing required parameter: questions (must be a non-empty array of question objects).") unless raw_questions.is_a?(Array) && raw_questions.any?

        asker = init0_asker
        return ask_init0(asker, raw_questions) if asker

        active_dialog = resolved_dialog
        unless active_dialog
          return ToolOutput.error(
            "Cannot ask human operator because no UI dialog is available in this runtime context. " \
            "Provide the '#{Rubik::Coeffects::UI_DIALOG}' coeffect or pass dialog: to AskQuestionTool.new."
          )
        end

        results = []
        raw_questions.each_with_index do |q_data, idx|
          res = process_single_question(q_data, index: idx + 1, dialog: active_dialog)
          return res if res.is_a?(ToolOutput) && res.error?

          results << res[:text]
          break if res[:cancelled]
        end

        ToolOutput.ok(results.join("\n\n"))
      rescue StandardError => e
        ToolOutput.error("ask_question failed: #{e.message}")
      end

      private

      # The subagent plane: resolves ONLY when this tool instance was bound to
      # a subagent child context (ScopedRegistry rebind); the root-context
      # instance stays nil here and keeps the human-dialog behavior.
      def init0_asker
        service(:subagent_question_asker)
      end

      # One blocking round-trip for the whole batch: the maestro answers once and
      # the reply covers every numbered question — N sequential blocks would
      # burn the subagent's wall-clock budget for one interaction.
      def ask_init0(asker, raw_questions)
        validated = raw_questions.each_with_index.map do |q_data, idx|
          res = validate_question(q_data, index: idx + 1)
          return res if res.is_a?(ToolOutput)

          res
        end
        combined = validated.each_with_index.map do |res, idx|
          validated.size == 1 ? res[:question] : "#{idx + 1}. #{res[:question]}"
        end.join("\n")

        answer = asker.ask_init0(combined, options: validated.flat_map { |res| res[:options] }.uniq)
        if answer == :unavailable
          ToolOutput.ok("[Question routing unavailable (no supervisor channel) — proceed autonomously. Question: #{combined}]")
        elsif answer.nil?
          ToolOutput.ok("[No answer from the maestro within the question timeout — proceed with your best judgment. Question: #{combined}]")
        else
          ToolOutput.ok("Question: #{combined}\nMaestro answered: #{answer}")
        end
      end

      def resolved_dialog
        @dialog || service(:ui_dialog)
      end

      def process_single_question(q_data, index:, dialog:)
        parsed = validate_question(q_data, index: index)
        return parsed if parsed.is_a?(ToolOutput)

        if dialog.interactive?
          ask_interactively(parsed[:question], parsed[:options], parsed[:is_multi], dialog: dialog)
        else
          { text: auto_select_fallback(parsed[:question], parsed[:options], parsed[:is_multi]), cancelled: false }
        end
      end

      # Shared validation for both planes; returns a question Hash or a
      # ToolOutput error.
      def validate_question(q_data, index:)
        return ToolOutput.error("Invalid question #{index}: item must be an object with 'question' and 'options' properties.") unless q_data.is_a?(Hash)

        # Question text and options are model-controlled; strip CSI/OSC
        # escapes (issue #592) so prompt-injected sequences cannot reach the
        # raw terminal through the dialog card or the echoed response.
        q_text = strip_ansi((q_data["question"] || q_data[:question]).to_s.strip)
        raw_options = q_data["options"] || q_data[:options]
        raw_multi = q_data.key?("is_multi_select") ? q_data["is_multi_select"] : q_data[:is_multi_select]
        is_multi = raw_multi.nil? ? false : raw_multi
        return ToolOutput.error("Invalid question #{index}: is_multi_select must be true or false.") unless [true, false].include?(is_multi)

        return ToolOutput.error("Invalid question #{index}: question text cannot be blank.") if q_text.empty?
        return ToolOutput.error("Invalid question #{index}: must provide an array of selectable options.") unless raw_options.is_a?(Array)

        options = raw_options.map { |o| strip_ansi(o.to_s.strip) }.reject(&:empty?).uniq
        return ToolOutput.error("Invalid question #{index}: must provide at least 2 distinct non-empty selectable options.") if options.size < 2

        { question: q_text, options: options, is_multi: is_multi }
      end

      def strip_ansi(str)
        return Rubik::UI::Capability.strip_ansi(str) if defined?(Rubik::UI::Capability)

        cleaned = str.encoding == Encoding::UTF_8 && str.valid_encoding? ? str : str.dup.force_encoding(Encoding::UTF_8).scrub
        cleaned.gsub(ANSI_ESCAPE_RE, "").gsub(CONTROL_CHARS_RE, "")
      end

      def ask_interactively(q_text, options, is_multi, dialog:)
        if is_multi
          ans = dialog.ask_multi(q_text, options)
          if ans == :cancelled
            { text: "User cancelled question prompt without selection: \"#{q_text}\"", cancelled: true }
          else
            { text: "Question: \"#{q_text}\"\nUser response: #{Array(ans).inspect}", cancelled: false }
          end
        else
          ans = dialog.ask_single(q_text, options)
          if ans == :cancelled
            { text: "User cancelled question prompt without selection: \"#{q_text}\"", cancelled: true }
          elsif ans.to_s.start_with?("Other (write-in): ")
            clean_ans = ans.to_s.sub(/\AOther \(write-in\):\s*/, "")
            { text: "Question: \"#{q_text}\"\nUser response (custom write-in): #{clean_ans}", cancelled: false }
          elsif ans.to_s.start_with?("Other (")
            { text: "Question: \"#{q_text}\"\nUser response (custom write-in): #{ans}", cancelled: false }
          else
            { text: "Question: \"#{q_text}\"\nUser response: #{ans}", cancelled: false }
          end
        end
      end

      def auto_select_fallback(q_text, options, is_multi)
        recommended = options.find { |opt| opt =~ /\A\s*\(recommended\)/i } || options.first
        selection = is_multi ? [recommended] : recommended
        selection_label = is_multi ? selection.inspect : selection

        "[Non-interactive session: automatically selected '#{selection_label}' for question: \"#{q_text}\"]"
      end
    end
  end
end
