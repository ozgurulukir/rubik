# frozen_string_literal: true

require_relative "../test_helper"
require_relative "../support/scripted_connect_prompt"
require "rubik/connect"
require "rubik/config"

class TestConnectWizard < Minitest::Test
  def setup
    @root = Dir.mktmpdir("rubik_wiz_root")
    @home = Dir.mktmpdir("rubik_wiz_home")
    @config = Rubik::Config.new(root_dir: @root, home_dir: @home)
    @catalog = {
      "openai" => { "api" => "https://api.openai.com/v1", "name" => "OpenAI",
                    "models" => { "gpt-x" => { "limit" => { "context" => 400_000 }, "tool_call" => true } } },
      "anthropic" => { "api" => nil, "name" => "Anthropic",
                       "models" => { "claude-x" => { "limit" => { "context" => 200_000 }, "tool_call" => true } } }
    }
    @probe = WizardProbeStub.new
    @out_io = StringIO.new
  end

  def teardown
    begin
      FileUtils.remove_entry(@root)
    rescue
      nil
    end
    begin
      FileUtils.remove_entry(@home)
    rescue
      nil
    end
  end

  # Probes stub: the wizard must never touch the network in tests.
  class WizardProbeStub
    attr_reader :calls

    def initialize
      @calls = []
      @results = []
    end

    def queue(result)
      @results << result
    end

    def openai_compatible(_base, api_key: nil, **_kwargs)
      @calls << [:openai_compatible, api_key]
      @results.shift || { ok: true, auth_failed: false, reachable: true, models: ["model-a", "model-b"] }
    end

    def anthropic(api_key: nil, **_kwargs)
      @calls << [:anthropic, api_key]
      @results.shift || { ok: true, auth_failed: false, reachable: true, models: ["claude-x"] }
    end

    def ollama(_host, **_kwargs)
      @calls << [:ollama]
      @results.shift || { ok: true, auth_failed: false, reachable: true, models: ["qwen:7b"] }
    end
  end

  def wizard(ui, io: StringIO.new, scope: :global)
    Rubik::Connect::Wizard.new(config: @config, ui: ui, io: io, scope: scope,
                               catalog_loader: -> { { catalog: @catalog, source: :cache } },
                               probe: @probe)
  end

  def pick(matcher)
    ->(_kind, _q, choices, _default) { choices.find { |c| c.include?(matcher) } || choices.first }
  end

  def accept_default
    ->(_kind, _q, _choices, default) { default }
  end

  def literal(value)
    ->(*_args) { value }
  end

  # ── happy paths ──────────────────────────────────────────────────────

  def test_openai_compatible_happy_path_writes_provider_and_default_role
    ui = ScriptedConnectPrompt.new([
                                     pick("OpenAI"), # provider
                                     accept_default, # endpoint (catalog api accepted)
                                     pick("No"), # session header: not required
                                     pick("API key"), # auth: enter key
                                     literal("fake-key-value-1"), # secret
                                     pick("model-a"), # model (live list)
                                     pick("default only"), # roles
                                     literal(true) # confirm
                                   ])
    res = wizard(ui).run

    assert res[:ok], "expected ok, got #{res.inspect}"
    assert_equal "openai", res[:provider]
    assert_equal "model-a", res[:model]
    assert_equal ["default"], res[:roles]

    spec = @config.provider_spec("openai")
    refute_nil spec
    assert_equal "openai_compatible", spec["type"]
    assert_equal "openai", spec["dialect"] # issue #886: wizard writes the profile dialect
    assert_equal "https://api.openai.com/v1/chat/completions", spec["endpoint"]
    assert_equal [{ "name" => "model-a", "context_limit" => 32_768 }], spec["models"]
    # SecretPolicy routed the key into the OS secret store (file backend
    # under RUBIK_TEST); the config holds only the pointer.
    assert spec["api_key"].start_with?("rubik-secret:"), "expected pointer, got #{spec['api_key'].inspect}"
    refute_includes File.read(@config.global_config_path), "fake-key-value-1"

    role = @config.fetch("models.default")
    assert_equal "openai", role["provider"]
    assert_equal "model-a", role["name"]
    assert_equal "https://api.openai.com/v1", role["endpoint"]
  end

  def test_anthropic_happy_path
    # No endpoint question for anthropic: the wizard keeps it on the
    # public endpoint (a hand-written endpoint is honored, issue #884).
    ui = ScriptedConnectPrompt.new([
                                     pick("Anthropic"),
                                     pick("API key"),
                                     literal("fake-key-value-2"),
                                     pick("claude-x"),
                                     pick("default + fast + advanced"),
                                     literal(true)
                                   ])
    res = wizard(ui).run

    assert res[:ok]
    spec = @config.provider_spec("anthropic")
    assert_equal "anthropic", spec["type"]
    assert_equal "anthropic", spec["dialect"] # issue #886
    # The wizard never writes an anthropic endpoint (public endpoint by
    # design); hand-written config endpoints are honored (issue #884).
    refute spec.key?("endpoint"), "anthropic spec must not carry an endpoint from the wizard"
    assert_equal [{ "name" => "claude-x", "context_limit" => 200_000 }], spec["models"]
    role = @config.fetch("models.advanced")
    assert_equal "anthropic", role["provider"]
    assert_equal "claude-x", role["name"]
  end

  def test_anthropic_spec_endpoint_promotes_a_bare_proxy_base_to_the_messages_url
    wiz = wizard(ScriptedConnectPrompt.new([]))

    assert_equal "https://proxy.example.com/v1/messages",
                 wiz.send(:spec_endpoint, { type: "anthropic", base_url: "https://proxy.example.com" })
    assert_equal "https://proxy.example.com/v1/messages",
                 wiz.send(:spec_endpoint, { type: "anthropic", base_url: "https://proxy.example.com/v1" })
    assert_nil wiz.send(:spec_endpoint, { type: "anthropic", base_url: "https://api.anthropic.com" })
  end

  def test_ollama_happy_path_uses_live_tag_list_and_skips_key
    ui = ScriptedConnectPrompt.new([
                                     pick("Ollama"),
                                     accept_default, # endpoint
                                     # no auth question for ollama
                                     pick("qwen:7b"), # model from live /api/tags
                                     pick("default only"),
                                     literal(true)
                                   ])
    res = wizard(ui).run

    assert res[:ok]
    assert_equal [:ollama], @probe.calls.map(&:first)
    spec = @config.provider_spec("ollama")
    assert_equal "ollama", spec["type"]
    assert_equal "http://localhost:11434", spec["endpoint"]
    refute spec.key?("api_key")
    role = @config.fetch("models.default")
    assert_equal "ollama", role["provider"]
    assert_equal "qwen:7b", role["name"]
  end

  def test_custom_provider_manual_model_and_context
    ui = ScriptedConnectPrompt.new([
                                     pick("Custom endpoint"), # custom branch
                                     literal("My Gateway"),                        # provider name
                                     pick("openai_compatible"),                    # type
                                     literal("http://localhost:8000"),             # endpoint
                                     pick("No"), # session header: not required
                                     pick("Skip for now"), # auth: skip
                                     pick("✎ Enter manually"), # manual model
                                     literal("llama3"),                            # model name
                                     literal("16384"),                             # context limit
                                     pick("default only"),
                                     literal(true)
                                   ])
    res = wizard(ui, io: StringIO.new).run

    assert res[:ok], res.inspect
    spec = @config.provider_spec("my-gateway")
    refute_nil spec
    assert_equal "openai_compatible", spec["type"]
    assert_equal "http://localhost:8000/v1/chat/completions", spec["endpoint"]
    assert_equal [{ "name" => "llama3", "context_limit" => 16_384 }], spec["models"]
  end

  def test_all_catalog_submenu_picks_groq
    @catalog["groq"] = { "api" => "https://api.groq.com/openai/v1", "name" => "Groq",
                         "models" => { "llama-fast" => { "limit" => { "context" => 131_072 }, "tool_call" => true } } }
    ui = ScriptedConnectPrompt.new([
                                     pick("All catalog"), # all-catalog submenu
                                     pick("Groq"),             # inside submenu
                                     accept_default,           # endpoint
                                     pick("No"), # session header: not required
                                     pick("Skip for now"), # auth skip
                                     pick("llama-fast"), # catalog model (context-annotated label)
                                     pick("default only"),
                                     literal(true)
                                   ])
    res = wizard(ui).run

    assert res[:ok]
    spec = @config.provider_spec("groq")
    assert_equal "groq", spec["dialect"] # issue #886: catalog id has a built-in profile
    assert_equal "https://api.groq.com/openai/v1/chat/completions", spec["endpoint"]
    # context limit came from the catalog's limit.context
    assert_equal [{ "name" => "llama-fast", "context_limit" => 131_072 }], spec["models"]
  end

  # Issue #886: the catalog's per-model facts the wizard used to drop
  # (limit.output fetched at models_dev.rb, explicit tool_call:false)
  # land as explicit config — max_output_tokens on the model entry and
  # capabilities.tool_native:false on the provider — so they beat
  # built-in profile patterns deterministically.
  def test_catalog_output_limit_and_explicit_no_tool_call_land_in_the_spec
    @catalog["groq"] = { "api" => "https://api.groq.com/openai/v1", "name" => "Groq",
                         "models" => { "no-tools" => { "limit" => { "context" => 100_000, "output" => 4096 },
                                                       "tool_call" => false } } }
    ui = ScriptedConnectPrompt.new([
                                     pick("All catalog"),
                                     pick("Groq"),
                                     accept_default,
                                     pick("No"),
                                     pick("Skip for now"),
                                     pick("no-tools"),
                                     pick("default only"),
                                     literal(true)
                                   ])
    res = wizard(ui).run

    assert res[:ok], res.inspect
    spec = @config.provider_spec("groq")
    assert_equal [{ "name" => "no-tools", "context_limit" => 100_000, "max_output_tokens" => 4096 }], spec["models"]
    assert_equal({ "tool_native" => false }, spec["capabilities"])
  end

  # ── validation loop ──────────────────────────────────────────────────

  def test_auth_failure_reasks_then_saves
    @probe.queue({ ok: false, auth_failed: true, reachable: true, models: [], note: "HTTP 401 — key rejected" })
    ui = ScriptedConnectPrompt.new([
                                     pick("OpenAI"),
                                     accept_default,
                                     pick("No"),
                                     pick("API key"),
                                     literal("wrong-key"), # first attempt
                                     pick("Re-enter key"), # failure menu: re-enter
                                     literal("good-key"), # second attempt
                                     pick("model-a"),
                                     pick("default only"),
                                     literal(true)
                                   ])
    res = wizard(ui).run

    assert res[:ok]
    assert_equal 2, @probe.calls.size # probed twice, saved on the good key
  end

  def test_unreachable_endpoint_save_anyway
    @probe.queue({ ok: false, auth_failed: false, reachable: false, models: [], note: "connection refused" })
    ui = ScriptedConnectPrompt.new([
                                     pick("OpenAI"),
                                     accept_default,
                                     pick("No"),
                                     pick("API key"),
                                     literal("offline-key"),
                                     pick("Save"), # save without validation
                                     pick("gpt-x"),                                 # catalog menu (probe failed)
                                     pick("default only"),
                                     literal(true)
                                   ])
    res = wizard(ui).run

    assert res[:ok]
    assert(res[:notes].any? { |n| n.include?("connection refused") })
    spec = @config.provider_spec("openai")
    assert spec["api_key"].start_with?("rubik-secret:")
  end

  def test_empty_key_entry_defers_validation
    ui = ScriptedConnectPrompt.new([
                                     pick("OpenAI"),
                                     accept_default,
                                     pick("No"),
                                     pick("API key"),
                                     literal(""),                                   # empty = defer
                                     pick("gpt-x"),                                 # catalog menu (no probe ran)
                                     pick("default only"),
                                     literal(true)
                                   ])
    res = wizard(ui).run

    assert res[:ok]
    spec = @config.provider_spec("openai")
    refute spec.key?("api_key") # compact dropped the nil key
    assert(res[:notes].any? { |n| n.include?("key deferred") })
  end

  def test_probe_attempts_exhausted_saves_last_key
    5.times { @probe.queue({ ok: false, auth_failed: true, reachable: true, models: [], note: "HTTP 401" }) }
    answers = [pick("OpenAI"), accept_default, pick("No"), pick("API key")]
    5.times do
      answers << literal("retry-key")
      answers << pick("Re-enter key")
    end
    answers << pick("gpt-x") # catalog model menu (live list absent)
    answers << pick("default only")
    answers << literal(true)
    ui = ScriptedConnectPrompt.new(answers)
    res = wizard(ui).run

    assert res[:ok]
    assert_equal 5, @probe.calls.size
    assert(res[:notes].any? { |n| n.include?("attempts exhausted") })
  end

  # ── cancellation safety ─────────────────────────────────────────────

  def test_cancel_mid_flow_writes_nothing
    ui = ScriptedConnectPrompt.new([
                                     pick("OpenAI"),
                                     accept_default,
                                     pick("No"),
                                     pick("API key"),
                                     literal(:cancelled) # Ctrl+C at the key prompt
                                   ])
    res = wizard(ui).run

    refute res[:ok]
    assert_equal :cancelled, res[:reason]
    assert_nil @config.provider_spec("openai")
    assert_equal({ "provider" => "ollama", "name" => "qwen2.5-coder:7b", "endpoint" => "http://localhost:11434" },
                 @config.fetch("models.default"))
    assert(ui.printed.any? { |l| l.include?("nothing was written") })
  end

  def test_non_interactive_returns_before_any_question
    ui = ScriptedConnectPrompt.new([])
    ui.define_singleton_method(:interactive?) { false }
    res = wizard(ui).run

    refute res[:ok]
    assert_equal :non_interactive, res[:reason]
    assert_empty @probe.calls
    # nothing was printed — not even the header frame
    assert_empty ui.printed
  end

  # Issue #1025: a Ctrl-C raised inside a spinner bypasses PromptUI's
  # sentinel funnel (the spinner only guarantees spin.stop). Wizard#run must
  # still finish_abort so the cancellation notice and notes survive.
  def test_interrupt_inside_catalog_spinner_is_reported_as_cancelled
    ui = ScriptedConnectPrompt.new([])
    ui.define_singleton_method(:spinner) { |_message, &_block| raise Interrupt }

    res = wizard(ui).run

    refute res[:ok]
    assert_equal :cancelled, res[:reason]
    assert_empty res[:notes]
    assert_nil @config.provider_spec("openai")
    assert(ui.printed.any? { |l| l.include?("nothing was written") })
  end

  def test_interrupt_inside_validation_spinner_keeps_earlier_notes
    ui = ScriptedConnectPrompt.new([
                                     pick("OpenAI"),
                                     accept_default,
                                     pick("No"),
                                     pick("API key"),
                                     literal("some-key") # secret before the validation spinner
                                   ])
    spinner_calls = 0
    ui.define_singleton_method(:spinner) do |_message, &block|
      spinner_calls += 1
      raise Interrupt if spinner_calls == 2 # first spinner fetched the catalog

      block.call
    end
    wiz = Rubik::Connect::Wizard.new(config: @config, ui: ui, io: @out_io, scope: :global,
                                     catalog_loader: -> { { catalog: {}, source: :none } }, probe: @probe)

    res = wiz.run

    refute res[:ok]
    assert_equal :cancelled, res[:reason]
    assert_includes res[:notes], "catalog unavailable — manual mode"
    assert_nil @config.provider_spec("openai")
    assert(ui.printed.any? { |l| l.include?("nothing was written") })
  end

  # An interrupt arriving mid-commit must not claim "nothing was written":
  # the provider spec write is already underway, so the notice must point at
  # verification instead. Deterministic stub — no real key store or PTY.
  def test_interrupt_during_commit_reports_partial_save
    ui = ScriptedConnectPrompt.new([
                                     pick("OpenAI"),
                                     accept_default,
                                     pick("No"),
                                     pick("API key"),
                                     literal("fake-key-mid-commit"),
                                     pick("model-a"),
                                     pick("default only"),
                                     literal(true) # confirm -> commit
                                   ])
    @config.define_singleton_method(:set) do |*args, **kwargs|
      raise Interrupt if args.first.to_s.start_with?("providers.")

      super(*args, **kwargs)
    end

    res = wizard(ui).run

    refute res[:ok]
    assert_equal :cancelled, res[:reason]
    assert(ui.printed.any? { |l| l.include?("partially saved") })
    refute(ui.printed.any? { |l| l.include?("nothing was written") })
  end

  # ── scope + write failure ────────────────────────────────────────────

  def test_project_scope_write_refused_by_secret_policy
    ui = ScriptedConnectPrompt.new([
                                     pick("OpenAI"),
                                     accept_default,
                                     pick("No"),
                                     pick("API key"),
                                     literal("plaintext-for-project"),
                                     pick("model-a"),
                                     pick("default only"),
                                     literal(true)
                                   ])
    res = wizard(ui, scope: :project).run

    refute res[:ok]
    assert_equal :write_failed, res[:reason]
    assert res[:error].is_a?(String)
    # the honest failure names the escape hatches
    assert res[:error].include?("security.allow_project_secrets")
  end

  def test_session_scope_is_not_used_by_wizard_but_global_is_default
    ui = ScriptedConnectPrompt.new([
                                     pick("OpenAI"), accept_default, pick("No"), pick("API key"), literal("key-session"),
                                     pick("model-a"), pick("default only"), literal(true)
                                   ])
    res = wizard(ui, scope: :global).run

    assert res[:ok]
    assert_equal :global, res[:scope]
    assert File.exist?(@config.global_config_path)
  end

  def test_catalog_unavailable_manual_mode_still_works
    ui = ScriptedConnectPrompt.new([
                                     pick("OpenAI"), # pinned fallback base used (offline defaults)
                                     accept_default, # endpoint
                                     pick("No"), # session header: not required
                                     pick("Skip for now"), # auth skip
                                     pick("✎ Enter manually"), # manual model
                                     literal("manual-model"),
                                     literal("8192"),
                                     pick("default only"),
                                     literal(true)
                                   ])
    res = wizard(ui).run
    assert res[:ok]

    # now with a completely empty catalog + :none source
    empty_ui = ScriptedConnectPrompt.new([
                                           pick("Ollama"), accept_default, pick("qwen:7b"), pick("default only"), literal(true)
                                         ])
    io = StringIO.new
    wiz = Rubik::Connect::Wizard.new(config: @config, ui: empty_ui, io: io, scope: :global,
                                     catalog_loader: -> { { catalog: {}, source: :none } },
                                     probe: @probe)
    res2 = wiz.run
    assert res2[:ok]
    assert(res2[:notes].any? { |n| n.include?("manual mode") })
    assert_includes io.string, "manual mode"
  end

  def test_manual_context_limit_accepts_k_and_m_suffixes
    ui = ScriptedConnectPrompt.new([
                                     pick("OpenAI"), accept_default, pick("No"), pick("Skip for now"),
                                     pick("✎ Enter manually"),
                                     literal("manual-model"), # name
                                     literal("200k"),         # context limit with suffix
                                     pick("default only"),
                                     literal(true)
                                   ])
    res = wizard(ui).run

    assert res[:ok]
    assert_equal 200_000, @config.provider_spec("openai")["models"].first["context_limit"]
  end

  # ── session header (issue #533) ─────────────────────────────────────

  def test_session_header_collected_and_persisted_on_yes
    io = StringIO.new
    ui = ScriptedConnectPrompt.new([
                                     pick("Custom endpoint"), # custom branch
                                     literal("opencode"),                                          # provider name
                                     pick("openai_compatible"),                                    # type
                                     literal("https://opencode.ai/inference/go/openai/v1"),        # endpoint (Go gateway)
                                     pick("Yes"), # session header: yes
                                     literal("x-opencode-session"), # header name
                                     pick("API key"), # auth: enter key
                                     literal("fake-opencode-key"),                                 # secret
                                     pick("model-a"),                                              # model (live list)
                                     pick("default only"), # roles
                                     literal(true) # confirm
                                   ])
    res = wizard(ui, io: io).run

    assert res[:ok], res.inspect
    spec = @config.provider_spec("opencode")
    refute_nil spec
    assert_equal "x-opencode-session", spec["session_header"]
    # The Go gateway base carries the /v1 tail, so the spec spells the
    # POSTable /v1/chat/completions path.
    assert_equal "https://opencode.ai/inference/go/openai/v1/chat/completions", spec["endpoint"]
    # The confirm summary names the header before the user commits.
    assert_includes io.string, "Session header"
    assert_includes io.string, "x-opencode-session"
  end

  def test_session_header_no_path_keeps_key_absent
    ui = ScriptedConnectPrompt.new([
                                     pick("OpenAI"),
                                     accept_default,
                                     pick("No"), # session header: not required
                                     pick("API key"),
                                     literal("fake-no-header-key"),
                                     pick("model-a"),
                                     pick("default only"),
                                     literal(true)
                                   ])
    res = wizard(ui).run

    assert res[:ok]
    spec = @config.provider_spec("openai")
    refute spec.key?("session_header"), "expected no session_header key, got #{spec.inspect}"
  end

  def test_session_header_name_invalid_then_valid
    ui = ScriptedConnectPrompt.new([
                                     pick("OpenAI"),
                                     accept_default,
                                     pick("Yes"), # session header: yes
                                     literal("bad header!"),             # invalid: space + punctuation
                                     literal("x-opencode-session"),      # valid retry
                                     pick("API key"),
                                     literal("fake-retry-key"),
                                     pick("model-a"),
                                     pick("default only"),
                                     literal(true)
                                   ])
    res = wizard(ui).run

    assert res[:ok]
    assert_equal "x-opencode-session", @config.provider_spec("openai")["session_header"]
  end

  # The opencode preset KNOWS the Go gateway contract: the session-header
  # question is pre-answered — zero extra prompts, one notice line instead.
  def test_session_header_preset_applies_without_asking
    io = StringIO.new
    ui = ScriptedConnectPrompt.new([
                                     pick("opencode (Go)"), # preset carries session_header
                                     accept_default,        # endpoint (no session-header prompts follow)
                                     pick("API key"),
                                     literal("fake-opencode-key"),
                                     pick("model-a"),
                                     pick("default only"),
                                     literal(true)
                                   ])
    res = wizard(ui, io: io).run

    assert res[:ok], res.inspect
    spec = @config.provider_spec("opencode")
    assert_equal "x-opencode-session", spec["session_header"]
    assert_equal "https://opencode.ai/inference/go/openai/v1/chat/completions", spec["endpoint"]
    # Honest notice replaces the prompts (live-terminal surface), and the
    # confirm summary still names the header.
    assert ui.printed.any? { |l| l.include?("Session header from preset") }, ui.printed.inspect
    assert_includes io.string, "x-opencode-session"
  end

  def test_cancel_at_session_header_name_prompt_writes_nothing
    ui = ScriptedConnectPrompt.new([
                                     pick("OpenAI"),
                                     accept_default,
                                     pick("Yes"), # session header: yes
                                     literal(:cancelled) # Ctrl+C at the header-name prompt
                                   ])
    res = wizard(ui).run

    refute res[:ok]
    assert_equal :cancelled, res[:reason]
    assert_nil @config.provider_spec("openai")
  end

  def test_invalid_custom_provider_name_reasks_then_succeeds
    ui = ScriptedConnectPrompt.new([
                                     pick("Custom endpoint"),
                                     literal("!!!"),                # invalid: no letters/digits
                                     literal("My Gateway"),         # valid retry
                                     pick("openai_compatible"),
                                     literal("http://localhost:8000"),
                                     pick("No"),                    # session header
                                     pick("Skip for now"),          # auth
                                     pick("✎ Enter manually"),      # model
                                     literal("llama3"),
                                     literal("16384"),
                                     pick("default only"),          # roles
                                     literal(true)                  # confirm
                                   ])
    res = wizard(ui).run

    assert res[:ok], res.inspect
    assert_equal "my-gateway", res[:provider]
    assert(ui.printed.any? { |l| l.include?("Provider name must contain") })
  end

  def test_role_write_failure_still_attempts_later_roles_and_reports_honestly
    io = StringIO.new
    ui = ScriptedConnectPrompt.new([
                                     pick("OpenAI"),
                                     accept_default,
                                     pick("No"),
                                     pick("API key"),
                                     literal("fake-key-roles"),
                                     pick("model-a"),
                                     pick("default + fast + advanced"),
                                     literal(true)
                                   ])

    attempted = []
    original = @config.method(:set_model_spec)
    @config.define_singleton_method(:set_model_spec) do |role, **kwargs|
      attempted << role
      role == "fast" ? { ok: false, error: "boom" } : original.call(role, **kwargs)
    end

    res = wizard(ui, io: io).run

    assert res[:ok], res.inspect
    assert_equal ["default", "fast", "advanced"], attempted, "every role must be attempted"
    refute_nil @config.fetch("models.advanced"), "a later role must actually be written"
    assert_includes io.string, "roles: default, advanced"
    assert_includes io.string, "!model set fast"
  end
end
