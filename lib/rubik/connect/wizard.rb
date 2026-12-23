# frozen_string_literal: true

require_relative "models_dev"
require_relative "probes"
require_relative "../llm/openai_compatible"
require_relative "../llm/anthropic"
require_relative "../llm/profiles"
require_relative "../ui/frame"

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
      CUSTOM_LABEL = "Custom endpoint"
      MANUAL_MODEL_LABEL = "✎ Enter manually"
      S_PROVIDER = "Choose a provider:"
      S_ALL_CATALOG = "All catalog providers:"
      S_ENDPOINT = "Endpoint:"
      S_SESSION_HEADER = "Does the gateway require a session header? (e.g. x-opencode-session)"
      S_AUTH = "Authentication:"
      S_MODEL = "Pick a model (recommended first):"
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
        choices = []
        lookup = {}
        ModelsDev::PINNED.each do |pin|
          entry = @catalog[pin[:catalog_id]].is_a?(Hash) ? @catalog[pin[:catalog_id]] : nil
          api = catalog_api_for(pin, entry)
          label = "#{pin[:label]}  ·  #{host_of(api)}"
          choices << label
          lookup[label] = { id: pin[:id], label: pin[:label], type: pin[:type], base_url: api,
                            catalog_id: pin[:catalog_id], catalog_entry: entry,
                            dialect: pin[:dialect], session_header: pin[:session_header] }.compact
        end
        choices << CUSTOM_LABEL
        lookup[CUSTOM_LABEL] = :custom

        compatible = ModelsDev.compatible_providers(@catalog)
        all_label = "All catalog (#{compatible.size})"
        if compatible.any?
          choices << all_label
          lookup[all_label] = :all
        end

        chosen = @ui.select(S_PROVIDER, choices, default: choices.first)
        return :cancelled unless chosen.is_a?(String)

        case lookup[chosen]
        when :custom then ask_custom_provider
        when :all then pick_from_catalog(compatible)
        else lookup[chosen]
        end
      end

      # Online runs prefer the catalog's own api field (catalog updates win
      # over hardcoded bases); PINNED carries the offline fallback. Google's
      # catalog api is the native Gemini API rubik cannot speak, so that
      # pinned row opts out via use_catalog_api: false.
      def catalog_api_for(pin, entry)
        return pin[:api] if pin[:use_catalog_api] == false

        api = entry.is_a?(Hash) ? entry["api"] : nil
        api.is_a?(String) && !api.empty? ? api : pin[:api]
      end

      def ask_custom_provider
        # Re-ask on an unusable name like the other validated fields instead
        # of aborting the whole wizard with a misleading "cancelled" (#559).
        until (name = request_provider_name).is_a?(String) && !ModelsDev.provider_key(name).empty?
          return :cancelled unless name.is_a?(String)

          @ui.puts @ui.paint("⚠ Provider name must contain letters or digits", :error)
        end

        type = @ui.select("Type:", ["openai_compatible", "anthropic", "ollama"], default: "openai_compatible")
        return :cancelled unless type.is_a?(String)

        { id: ModelsDev.provider_key(name), label: name.strip, type: type,
          base_url: nil, catalog_id: nil, catalog_entry: nil }
      end

      def request_provider_name
        answer = @ui.ask("Provider name:")
        answer.is_a?(String) ? answer.strip : answer
      end

      def pick_from_catalog(compatible)
        choices = compatible.map { |p| "#{p[:name]} (#{p[:id]})" }
        lookup = compatible.zip(choices).to_h { |p, label| [label, p] }
        chosen = @ui.select(S_ALL_CATALOG, choices)
        return :cancelled unless chosen.is_a?(String)

        picked = lookup[chosen]
        # Issue #886: catalog providers whose id has a built-in profile
        # get its dialect written into the spec; unknown providers get
        # none and resolve by host, then generic.
        { id: ModelsDev.provider_key(picked[:id]), label: picked[:name], type: "openai_compatible",
          base_url: picked[:api], catalog_id: picked[:id], catalog_entry: picked[:entry],
          dialect: Rubik::LLM::Profiles.dialect_for_catalog_id(picked[:id]) }.compact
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
        menu = build_model_menu(plan)
        chosen = @ui.select(S_MODEL, menu[:choices], default: menu[:default])
        return :cancelled unless chosen.is_a?(String)

        if chosen == MANUAL_MODEL_LABEL
          name = @ui.ask("Model name:")
          return :cancelled unless name.is_a?(String) && !name.strip.empty?

          limit = @ui.ask("Context limit (tokens):", default: ModelsDev::DEFAULT_CONTEXT_LIMIT.to_s)
          return :cancelled unless limit.is_a?(String)

          plan[:model] = { name: name.strip, context_limit: parse_limit(limit) || ModelsDev::DEFAULT_CONTEXT_LIMIT,
                           output_limit: nil, tool_call: nil }
        else
          picked = menu[:lookup][chosen]
          # Issue #886: carry the catalog's per-model facts (output limit,
          # explicit tool_call) into the plan; build_spec writes them as
          # max_output_tokens / capabilities.tool_native.
          plan[:model] = { name: picked[:id], context_limit: picked[:context_limit] || ModelsDev::DEFAULT_CONTEXT_LIMIT,
                           output_limit: picked[:output_limit], tool_call: picked[:tool_call] }
        end
        plan
      end

      # "200k" / "1M" suffixes are how users type context windows; bare
      # integers pass through, junk returns nil (caller falls back to the
      # default limit).
      def parse_limit(raw)
        match = raw.to_s.strip.downcase.match(/\A(\d+(?:\.\d+)?)\s*(k|m)?\z/)
        return nil unless match

        value = match[1].to_f
        value *= 1000 if match[2] == "k"
        value *= 1_000_000 if match[2] == "m"
        value.to_i.positive? ? value.to_i : nil
      end

      # Live model ids from the probes win (they are what the endpoint
      # actually serves); the catalog list is the fallback, annotated with
      # context limits and tool support. Manual entry is always available —
      # it is the whole flow when catalog AND live listing are absent. For
      # ollama the /api/tags listing doubles as the liveness probe and is
      # fetched here (there is no credential step to hang it on).
      def build_model_menu(plan)
        lookup = {}
        fetch_live_models(plan)
        live = plan[:live_models].is_a?(Array) && plan[:live_models].any?
        catalog_models = ModelsDev.models_for(@catalog, plan[:catalog_id])
        if live
          by_id = catalog_models.to_h { |m| [m[:id], m] }
          live_entries = plan[:live_models].map { |id| by_id[id.to_s] || { id: id.to_s, context_limit: nil, tool_call: nil } }
          live_entries.each do |m|
            safe_id = Rubik::UI::Capability.strip_ansi(m[:id].to_s)
            label = m[:context_limit] ? "#{safe_id} · #{compact_ctx(m[:context_limit])}#{' · tools' if m[:tool_call]}" : safe_id
            lookup[label] = m
          end
          recommended = ModelsDev.default_model(live_entries.select { |m| m[:context_limit] }) || live_entries.first
        else
          catalog_models.each do |m|
            safe_id = Rubik::UI::Capability.strip_ansi(m[:id].to_s)
            label = "#{safe_id} · #{compact_ctx(m[:context_limit])}#{' · tools' if m[:tool_call]}"
            lookup[label] = m
          end
          recommended = ModelsDev.default_model(catalog_models)
        end
        lookup[MANUAL_MODEL_LABEL] = nil
        # The pre-highlighted choice: best catalog-matched live model (or
        # first live id), or the catalog's recommended model mapped back to
        # its label.
        default_label = recommended && lookup.key(recommended) ? lookup.key(recommended).to_s : MANUAL_MODEL_LABEL
        { choices: lookup.keys, lookup: lookup, default: default_label }
      end

      def fetch_live_models(plan)
        return unless plan[:type] == "ollama"

        result = @ui.spinner("Fetching Ollama models…") { @probe.ollama(plan[:base_url]) }
        if result[:ok]
          plan[:live_models] = result[:models]
        else
          note(result[:note].to_s)
        end
      end

      def compact_ctx(limit)
        return "?" if limit.nil?

        "#{(limit.to_f / 1000).round}k"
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
        roles_desc = plan[:roles].empty? ? "—" : plan[:roles].join(", ")
        key_desc = if plan[:api_key_env]
                     "env: #{plan[:api_key_env]}"
                   elsif plan[:api_key].to_s.empty?
                     "none"
                   else
                     "stored via secret store"
                   end
        summary = [
          "#{@ui.paint('Provider', :bold)}       : #{plan[:id]} (#{plan[:type]})",
          "#{@ui.paint('Endpoint', :bold)}       : #{plan[:base_url]}"
        ]
        summary << "#{@ui.paint('Session header', :bold)} : #{plan[:session_header]}" if plan[:session_header]
        summary += [
          "#{@ui.paint('Model', :bold)}           : #{plan[:model][:name]} (#{compact_ctx(plan[:model][:context_limit])} ctx)",
          "#{@ui.paint('Roles', :bold)}           : #{roles_desc}",
          "#{@ui.paint('Key', :bold)}             : #{key_desc}",
          "#{@ui.paint('Scope', :bold)}           : #{scope_persist_label}"
        ]
        @io.puts Rubik::UI::Frame.draw(summary, theme: @ui.theme, width: 78,
                                                title: @ui.paint("⚙ CONNECTION SUMMARY", :accent))
        @ui.yes?("Save?", default: true) == true
      end

      def commit(plan)
        @write_started = true
        res = @config.set("providers.#{plan[:id]}", build_spec(plan), persist: @scope)
        unless res[:ok]
          @ui.puts @ui.paint("Could not save: #{res[:error]}", :error)
          return { ok: false, reason: :write_failed, error: res[:error], provider: plan[:id], notes: @notes }
        end

        role_failures = bind_roles(plan)
        @refresh&.call
        render_success(plan, res, role_failures)

        { ok: true, provider: plan[:id], model: plan[:model][:name], roles: plan[:roles],
          scope: @scope, notes: @notes }
      end

      # Same storage shape !provider add writes; openai_compatible endpoints
      # get the same normalization (the registry re-normalizes on build, the
      # probe stays on the raw base). Compacted: ollama carries no api_key.
      def build_spec(plan)
        # Issue #886: the catalog's per-model facts land as explicit
        # config (max_output_tokens; an explicit tool_call:false as
        # capabilities.tool_native:false) so they beat built-in profile
        # patterns deterministically. The dialect names the built-in
        # profile for providers that have one.
        model_entry = {
          "name" => plan[:model][:name],
          "context_limit" => plan[:model][:context_limit],
          "max_output_tokens" => plan[:model][:output_limit]
        }.compact
        {
          "type" => plan[:type],
          "endpoint" => spec_endpoint(plan),
          "api_key" => plan[:api_key].to_s.empty? ? nil : plan[:api_key],
          "api_key_env" => plan[:api_key_env],
          "session_header" => plan[:session_header],
          "dialect" => plan[:dialect],
          "capabilities" => ({ "tool_native" => false } if plan[:model][:tool_call] == false),
          "default_model" => plan[:model][:name],
          "models" => [model_entry]
        }.compact
      end

      def spec_endpoint(plan)
        if plan[:type] == "anthropic"
          # Issue #886: write the endpoint only when it differs from the
          # public default (the wizard never asks for one, so the base
          # is the preset/catalog api). A differing base is promoted to
          # the full Messages URL, which AnthropicProvider uses verbatim.
          base = plan[:base_url].to_s.strip.chomp("/")
          default_base = Rubik::LLM::AnthropicProvider::DEFAULT_ENDPOINT.delete_suffix("/v1/messages")
          return nil if base.empty? || base == default_base || base == Rubik::LLM::AnthropicProvider::DEFAULT_ENDPOINT
          return base if base.end_with?("/v1/messages")
          return "#{base}/messages" if base.end_with?("/v1")

          return "#{base}/v1/messages"
        end

        if plan[:type] == "openai_compatible"
          Rubik::LLM::OpenAICompatibleProvider.normalize_endpoint(plan[:base_url])
        else
          plan[:base_url]
        end
      end

      # An interrupt between the provider write and a failed role write
      # leaves an inert-but-valid provider; the note carries the exact
      # repair command. Role writes are the only routing-affecting
      # mutations, so they run last.
      def bind_roles(plan)
        failures = []
        plan[:roles].each do |role|
          res = @config.set_model_spec(role, provider: plan[:id], name: plan[:model][:name],
                                             endpoint: plan[:base_url], persist: @scope)
          next if res[:ok]

          failures << role
          note("role write failed — complete it with `!model set #{role} #{plan[:id]}/#{plan[:model][:name]}`")
          # Attempt every role: stopping at the first failure makes
          # render_success report never-written roles as bound (#559).
        end
        failures
      end

      def render_success(plan, res, role_failures)
        bound = plan[:roles] - role_failures
        bound_desc = bound.empty? ? "—" : bound.join(", ")
        @io.puts @ui.paint("✔ #{plan[:id]}/#{plan[:model][:name]} connected · roles: #{bound_desc} " \
                           "[#{scope_persist_label}]", :success)

        info = res[:secret]
        if info
          if info[:stored]
            @io.puts "  API key stored via #{info[:backend]} secret store; the config file holds only a reference."
          elsif info[:warning]
            @io.puts "  Warning: #{info[:warning]}"
          end
        end
        @notes.each { |n| @io.puts "  Note: #{n}" }
      end

      def scope_persist_label
        @scope == :project ? "Project level (.rubik/config.yml)" : "System level (~/.rubik/config.yml)"
      end

      def host_of(url)
        URI.parse(url.to_s).host.to_s
      rescue URI::Error
        url.to_s
      end
    end
  end
end
