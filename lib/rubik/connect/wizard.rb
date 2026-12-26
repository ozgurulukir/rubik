# frozen_string_literal: true

require_relative "models_dev"
require_relative "probes"
require_relative "../ui/frame"
require_relative "wizard/provider_selector"
require_relative "wizard/model_menu"
require_relative "wizard/committer"

module Rubik
  module Connect
    # The provider connect wizard: one flow shared by `!connect` (REPL),
    # `rubik connect` (CLI) and the boot offer. Gathers a provider binding
    # as an in-memory plan, live-validates it, and only then commits —
    # through the existing Config verbs, so SecretPolicy routes the
    # credential into the OS keyring and cancellation before the confirm
    # step is a zero-write event.
    #
    # Commit ordering: provider spec first (one atomic Hash write carrying
    # the full models array), then role specs. An interrupt mid-commit
    # leaves an inert-but-valid provider; roles re-attach with `!model set`.
    class Wizard
      CUSTOM_LABEL = ProviderSelector::CUSTOM_LABEL
      MANUAL_MODEL_LABEL = ModelMenu::MANUAL_MODEL_LABEL
      S_PROVIDER = ProviderSelector::S_PROVIDER
      S_ALL_CATALOG = ProviderSelector::S_ALL_CATALOG
      S_ENDPOINT = "Endpoint:"
      S_SESSION_HEADER = "Does the gateway require a session header? (e.g. x-opencode-session)"
      S_AUTH = "Authentication:"
      S_MODEL = ModelMenu::S_MODEL
      S_ROLES = "Roles:"
      MAX_PROBE_ATTEMPTS = 5

      ROLE_DEFAULT = "default only"
      ROLE_DEFAULT_FAST = "default + fast"
      ROLE_ALL = "default + fast + advanced"
      ROLE_NONE = "no role binding"
      ROLE_MENU = [ROLE_DEFAULT, ROLE_DEFAULT_FAST, ROLE_ALL, ROLE_NONE].freeze

      AUTH_KEY = "I'll enter an API key"
      AUTH_ENV = "I'll use an environment variable"
      AUTH_SKIP = "Skip for now"

      SESSION_HEADER_NO = "No — not required"
      SESSION_HEADER_YES = "Yes — I'll enter one"

      def initialize(config:, ui:, io:, scope: :global, refresh: nil, catalog_loader: nil, probe: nil)
        @config = config
        @ui = ui # prompt port: questions + live-terminal notices
        # @io is the transcript sink (REPL TeeIO capture / CLI stdout):
        # header, summary and result lines land in the session record too.
        @io = io
        @scope = scope
        @refresh = refresh
        @catalog_loader = catalog_loader || -> { ModelsDev.load(home_dir: @config.home_dir) }
        @probe = probe || Probes
        @catalog = {}
        @notes = []
        @write_started = false
      end

      # -> {ok: true, provider:, model:, roles:, scope:, notes: []}
      #  | {ok: false, reason: :cancelled|:non_interactive|:write_failed,
      #     error:, provider:, notes: []}
      def run
        return { ok: false, reason: :non_interactive, error: nil, provider: nil, notes: [] } unless @ui.interactive?

        run_flow
      rescue Interrupt
        # Ctrl-C inside a spinner bypasses PromptUI's sentinel funnel (the
        # spinner only guarantees spin.stop). Route both prompt-path and
        # spinner-path interrupts through the same honest cleanup.
        finish_abort(:cancelled)
      end

      private

      def run_flow
        render_header
        load_catalog
        plan = select_provider
        plan = ask_endpoint(plan) if plan.is_a?(Hash)
        plan = ask_session_header(plan) if plan.is_a?(Hash)
        plan = ask_credential(plan) if plan.is_a?(Hash)
        plan = ask_model(plan) if plan.is_a?(Hash)
        roles = ask_roles if plan.is_a?(Hash)
        return finish_abort(:cancelled) unless plan.is_a?(Hash) && roles.is_a?(Array)

        plan[:roles] = roles
        return finish_abort(:cancelled) unless confirm(plan)

        commit(plan)
      end

      def finish_abort(reason)
        message = if @write_started
                    "Wizard interrupted during save — provider may be partially saved; verify with `!provider list`."
                  else
                    "Wizard cancelled — nothing was written."
                  end
        @ui.puts @ui.paint(message, :dim)
        { ok: false, reason: reason, error: nil, provider: nil, notes: @notes }
      end

      def render_header
        @io.puts Rubik::UI::Frame.draw(
          [@ui.paint("Add a provider, validate its key, bind a model", :bold)],
          theme: @ui.theme, width: 78,
          title: @ui.paint("⚙ CONNECT WIZARD", :accent)
        )
      end

      def load_catalog
        result = @ui.spinner("Fetching model catalog…") { @catalog_loader.call }
        @catalog = result[:catalog].is_a?(Hash) ? result[:catalog] : {}
        case result[:source]
        when :stale
          note("showing a stale cached catalog")
        when :none
          note("catalog unavailable — manual mode")
        end
      end

      def note(text)
        @notes << text
      end

      # ── Step 1: provider ──────────────────────────────────────────────
      def select_provider
        ProviderSelector.new(ui: @ui, catalog: @catalog).select_provider
      end

      # ── Step 2: endpoint ─────────────────────────────────────────────
      def ask_endpoint(plan)
        # Anthropic stays on the public endpoint in the wizard — asking
        # would invite a gateway URL most users do not need; hand-written
        # config endpoints are honored (issue #884), and custom gateways
        # belong to the custom/openai_compatible branch.
        return plan if plan[:type] == "anthropic"

        default = plan[:base_url] || (plan[:type] == "ollama" ? "http://localhost:11434" : "")
        until (answer = request_endpoint(default)).is_a?(String) && valid_endpoint?(answer)
          return :cancelled unless answer.is_a?(String)

          @ui.puts @ui.paint("⚠ Endpoint must start with http:// or https://", :error)
        end

        plan[:base_url] = answer.strip
        plan
      end

      def request_endpoint(default)
        answer = @ui.ask(S_ENDPOINT, default: default)
        answer.is_a?(String) ? answer.strip : answer
      end

      def valid_endpoint?(answer)
        answer.to_s.start_with?("http://", "https://")
      end

      # ── Step 2b: session header ──────────────────────────────────────
      # Gateways like opencode's Go endpoint hard-400 every POST without a
      # session header (MissingSessionID) while the GET probe below passes —
      # so the failure would otherwise surface only on the first real turn.
      # The name lands in providers.<key>.session_header (LLM::SessionHeader
      # injects a derived per-conversation id on every request). Only the
      # openai_compatible family is asked: anthropic/ollama know no such knob.
      def ask_session_header(plan)
        return plan unless plan[:type] == "openai_compatible"

        # Presets that KNOW the gateway contract (opencode Go) pre-answer the
        # question: zero extra prompts, one honest notice instead.
        if plan[:session_header].is_a?(String) && !plan[:session_header].strip.empty?
          @ui.puts @ui.paint("Session header from preset: #{plan[:session_header]} (applied automatically)", :dim)
          return plan
        end

        choice = @ui.select(S_SESSION_HEADER, [SESSION_HEADER_NO, SESSION_HEADER_YES], default: SESSION_HEADER_NO)
        return :cancelled unless choice.is_a?(String)

        return plan if choice == SESSION_HEADER_NO

        until (name = request_session_header_name).is_a?(String) && valid_session_header_name?(name)
          return :cancelled unless name.is_a?(String)

          @ui.puts @ui.paint("⚠ Header name must contain only letters, digits or dashes", :error)
        end

        plan[:session_header] = name.strip
        plan
      end

      def request_session_header_name
        answer = @ui.ask("Session header name:")
        answer.is_a?(String) ? answer.strip : answer
      end

      def valid_session_header_name?(name)
        name.to_s.match?(/\A[A-Za-z0-9-]+\z/)
      end

      # ── Step 3: credential + live validation ─────────────────────────
      def ask_credential(plan)
        return plan if plan[:type] == "ollama"

        choice = @ui.select(S_AUTH, [AUTH_KEY, AUTH_ENV, AUTH_SKIP], default: AUTH_KEY)
        return :cancelled unless choice.is_a?(String)

        if choice == AUTH_ENV
          env = @ui.ask("Environment variable name:")
          return :cancelled unless env.is_a?(String) && !env.strip.empty?

          plan[:api_key_env] = env.strip
        elsif choice == AUTH_SKIP
          note("key deferred — validation skipped")
        else
          key = key_with_validation(plan)
          return :cancelled if key == :cancelled
          return plan if key.nil? # deferred — the note is already recorded

          plan[:api_key] = key
        end
        plan
      end

      # Probe → menu loop for auth failures / unreachable endpoints.
      # Terminates by: storing a validated key, storing unvalidated (user
      # chose save-anyway), deferring (empty entry), cancelling, or burning
      # MAX_PROBE_ATTEMPTS (save last key with a note).
      def key_with_validation(plan)
        last_key = nil
        attempts = 0
        while attempts < MAX_PROBE_ATTEMPTS
          key = @ui.secret("#{plan[:label]} API key:")
          return :cancelled unless key.is_a?(String) # interrupt / prompt failure

          if key.strip.empty? # empty entry = defer, same as AUTH_SKIP
            note("key deferred — validation skipped")
            return nil
          end

          last_key = key
          attempts += 1
          result = @ui.spinner("Validating…") { probe_plan(plan, key) }
          if result[:ok]
            plan[:live_models] = result[:models] if result[:models].any?
            return key
          end

          note(result[:note]) if result[:note]

          action = @ui.select(failure_question(result), failure_menu(result))
          return :cancelled unless action.is_a?(String)

          return last_key if action.start_with?("Save without validation", "Save anyway")
          return :cancelled if action.start_with?("Cancel")
        end
        note("validation attempts exhausted — saving unvalidated")
        last_key
      end

      def probe_plan(plan, key)
        if plan[:type] == "anthropic"
          @probe.anthropic(api_key: key)
        else
          @probe.openai_compatible(plan[:base_url], api_key: key)
        end
      end

      def failure_question(result)
        if result[:auth_failed]
          "Key rejected (#{result[:note]}). What now?"
        else
          "Could not validate the endpoint (#{result[:note]}). What now?"
        end
      end

      def failure_menu(result)
        if result[:auth_failed]
          ["Re-enter key", "Save without validation", "Cancel"]
        else
          ["Re-enter key", "Save anyway", "Cancel"]
        end
      end

      # ── Step 4: model ────────────────────────────────────────────────
      def ask_model(plan)
        ModelMenu.new(ui: @ui, probe: @probe, catalog: @catalog, note: method(:note)).ask_model(plan)
      end

      # ── Step 5: roles ────────────────────────────────────────────────
      def ask_roles
        chosen = @ui.select(S_ROLES, ROLE_MENU, default: ROLE_DEFAULT)
        return :cancelled unless chosen.is_a?(String)

        case chosen
        when ROLE_DEFAULT then ["default"]
        when ROLE_DEFAULT_FAST then ["default", "fast"]
        when ROLE_ALL then ["default", "fast", "advanced"]
        else []
        end
      end

      # ── Step 6: confirm + commit ─────────────────────────────────────
      def confirm(plan)
        committer.confirm(plan)
      end

      def commit(plan)
        committer.commit(plan)
      end

      def spec_endpoint(plan)
        committer.spec_endpoint(plan)
      end

      def committer
        Committer.new(
          config: @config,
          ui: @ui,
          io: @io,
          scope: @scope,
          refresh: @refresh,
          notes: @notes,
          note: method(:note),
          on_write_start: -> { @write_started = true }
        )
      end
    end
  end
end
