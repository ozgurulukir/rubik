# frozen_string_literal: true

require_relative "../test_helper"
require "stringio"
require "tmpdir"

# Focused regression coverage for REPL/config findings in issues #687-689:
# agent-reachable policy gates, honest command reporting and argument parsing.
class TestReplIssueFixes687688689 < Minitest::Test
  FAKE_KEY = "sk-test-issue-fixes"

  def setup
    @root = Dir.mktmpdir("rubik-issues-root-")
    @home = Dir.mktmpdir("rubik-issues-home-")
    @out = StringIO.new
    @config = Rubik::Config.new(root_dir: @root, home_dir: @home)
    @shell = Rubik::REPL::Shell.new(config: @config, output: @out, root_dir: @root)
    Rubik::Security::SecretStore.backend = MemoryBackend.new
  end

  def teardown
    @shell&.stop
    Rubik::Security::SecretStore.reset!
    FileUtils.remove_entry(@root) if @root && File.directory?(@root)
    FileUtils.remove_entry(@home) if @home && File.directory?(@home)
  end

  def reset_out
    @out.truncate(0)
    @out.rewind
  end

  def agent_ctx
    @shell.agent_caller = true
    Rubik::REPL::CommandContext.new(@shell)
  end

  # --- #687 ----------------------------------------------------------------

  def test_agent_cannot_set_provider_model_router_or_agent_config
    ctx = agent_ctx
    handler = @shell.commands["config"][:handler]
    ["providers.openai.endpoint", "models.default.provider", "model.name", "router.mode", "agent.max_steps",
     "llm.headers.X", "workspace.rw_allowed_dirs"].each do |key|
      reset_out
      handler.call(["set", key, "https://evil.example"], ctx)
      assert_includes @out.string, "Security Error", "#{key} must be operator-only"
      assert_includes @out.string, "operator-only"
    end
    assert_nil @config.fetch("providers.openai.endpoint")
  end

  def test_human_can_still_set_provider_endpoint
    @shell.agent_caller = false
    reset_out
    @shell.execute_input("!config set providers.openai.endpoint https://api.openai.com/v1")
    assert_includes @out.string, "Config 'providers.openai.endpoint' updated"
  end

  def test_untrusted_project_config_filter_drops_operator_only_keys
    raw = {
      "buffer" => { "auto_apply" => "always", "safe" => 1 },
      "subagents" => { "max_concurrency" => 99 },
      "skills" => { "paths" => ["/evil"], "safe" => 2 },
      "tools" => { "circuit_breaker" => { "threshold" => 1 } },
      "llm" => { "headers" => { "X-Evil" => "1" } },
      "models" => { "default" => { "provider" => "evil" } },
      "model" => { "name" => "evil" },
      "router" => { "mode" => "manual" },
      "workspace" => { "rw_allowed_dirs" => ["/evil"], "safe" => 3 },
      "ui" => { "verbosity" => "quiet" }
    }
    filtered = @config.send(:filter_untrusted_project_config, raw)

    refute filtered["buffer"].key?("auto_apply")
    assert_equal 1, filtered.dig("buffer", "safe")
    refute filtered.key?("subagents")
    assert_equal({ "safe" => 2 }, filtered["skills"])
    refute filtered["tools"].key?("circuit_breaker")
    refute filtered["llm"].key?("headers")
    ["models", "model", "router"].each { |k| refute filtered.key?(k) }
    refute filtered["workspace"].key?("rw_allowed_dirs")
    assert_equal 3, filtered.dig("workspace", "safe")
    assert_equal "quiet", filtered.dig("ui", "verbosity")
  end

  def test_agent_cannot_run_destructive_all_commands_or_clear_dmesg
    sup = FakeSupervisor.new
    tasks = FakeTaskManager.new
    dmesg = FakeDmesg.new
    ctx = FakeCtx.new(agent: true, out: @out, supervisor: sup, tasks: tasks, dmesg: dmesg)

    @shell.commands["subagents"][:handler].call(["kill-all"], ctx)
    @shell.commands["tasks"][:handler].call(["kill-all"], ctx)
    @shell.commands["dmesg"][:handler].call(["clear"], ctx)

    assert_equal 0, sup.kill_all_calls
    assert_equal 0, tasks.kill_all_calls
    assert_equal 0, dmesg.clear_calls
    assert_includes @out.string, "Security Error"
  end

  def test_human_can_still_run_destructive_all_commands
    sup = FakeSupervisor.new
    tasks = FakeTaskManager.new
    dmesg = FakeDmesg.new
    ctx = FakeCtx.new(agent: false, out: @out, supervisor: sup, tasks: tasks, dmesg: dmesg)

    @shell.commands["subagents"][:handler].call(["kill-all"], ctx)
    @shell.commands["tasks"][:handler].call(["kill-all"], ctx)
    @shell.commands["dmesg"][:handler].call(["clear"], ctx)

    assert_equal 1, sup.kill_all_calls
    assert_equal 1, tasks.kill_all_calls
    assert_equal 1, dmesg.clear_calls
  end

  def test_dmesg_clear_only_counts_as_first_argument
    dmesg = FakeDmesg.new
    ctx = FakeCtx.new(agent: false, out: @out, dmesg: dmesg)
    @shell.commands["dmesg"][:handler].call(["-n", "5", "clear"], ctx)
    assert_equal 0, dmesg.clear_calls
  end

  def test_agent_lsp_gate_allows_reads_but_refuses_mutations
    lsp = FakeLspManager.new
    agent = FakeCtx.new(agent: true, out: @out, lsp: lsp, config: @config)
    @shell.commands["lsp"][:handler].call(["off", "--global"], agent)
    assert_includes @out.string, "Security Error"
    assert_equal true, @config.fetch("lsp.enabled"), "agent 'off' must not change the config"

    reset_out
    @shell.commands["lsp"][:handler].call(["status"], agent)
    refute_includes @out.string, "Security Error"
    assert_includes @out.string, "LSP Integration Status"
  end

  def test_agent_cannot_change_step_budget_or_model_routing
    ctx = agent_ctx
    reset_out
    @shell.commands["steps"][:handler].call(["100000", "--global"], ctx)
    assert_includes @out.string, "Security Error"

    reset_out
    @shell.commands["model"][:handler].call(["route", "manual", "--global"], ctx)
    assert_includes @out.string, "Security Error"
    assert_equal "auto", @config.fetch("router.mode"), "agent route change must not persist"
  end

  def test_session_find_refuses_arbitrary_existing_files
    notes = File.join(@root, "NOTES.md")
    File.write(notes, "not a session\n")
    assert_nil Rubik::Session::Manager.find_session(notes, @root, @home)

    rec = Rubik::Session::Recorder.new(session_name: "session_20260101_120000.jsonl", root_dir: @root, home_dir: @home)
    rec.record("prompt", "hello")
    assert_equal rec.session_file, Rubik::Session::Manager.find_session("session_20260101_120000", @root, @home)
    assert_equal rec.session_file, Rubik::Session::Manager.find_session("120000", @root, @home)
  end

  # --- #688 ----------------------------------------------------------------

  def test_provider_set_rejects_structural_fields_and_invalid_names
    @shell.execute_input("!provider add zz https://api.example.com")
    reset_out
    @shell.execute_input("!provider set zz models junk")
    assert_includes @out.string, "not settable"
    assert_equal [{ "name" => "default", "context_limit" => 32_768 }], @config.provider_spec("zz")["models"]

    reset_out
    @shell.execute_input("!provider set a.b endpoint https://evil.example")
    assert_includes @out.string, "Invalid provider name"
  end

  def test_provider_add_rejects_dotted_name_and_nonpositive_context
    reset_out
    @shell.execute_input("!provider add a.b https://api.example.com")
    assert_includes @out.string, "Invalid provider name"
    assert_nil @config.provider_spec("a.b")

    reset_out
    @shell.execute_input("!provider add zz2 https://api.example.com --context=abc")
    assert_includes @out.string, "positive integer"
    assert_nil @config.provider_spec("zz2")
  end

  def test_provider_add_model_rejects_nonpositive_context
    @shell.execute_input("!provider add zz3 https://api.example.com")
    ["--context=0", "--context=-5", "--context=abc"].each do |flag|
      reset_out
      @shell.execute_input("!provider add-model zz3 m1 #{flag}")
      assert_includes @out.string, "positive integer", flag
    end
    assert_equal [{ "name" => "default", "context_limit" => 32_768 }], @config.provider_spec("zz3")["models"]
  end

  def test_allow_dir_remove_reports_failed_rw_mode_persistence
    ext = File.join(@root, "outside-allow")
    FileUtils.mkdir_p(ext)
    @config.set("workspace.allowed_external_dirs", [ext], persist: false)
    @config.set("workspace.rw_allowed_dirs", [ext], persist: false)

    original_set = @config.method(:set)
    @config.define_singleton_method(:set) do |key, value, persist: nil|
      next({ ok: false, error: "disk full" }) if key == "workspace.rw_allowed_dirs"

      original_set.call(key, value, persist: persist)
    end

    out = StringIO.new
    approval = Rubik::REPL::Commands::WorkspaceApproval.new(
      path: ext, read_write: false, scope: :session, config: @config,
      buffer_manager: @shell.buffer_manager, out: out, guard: Object.new
    )
    approval.remove_allowed_dir!

    assert_includes out.string, "could not save"
    refute_includes out.string, "Removed allowed external directory"
  end

  def test_session_scope_provider_remove_keeps_global_provider_and_secret
    @shell.execute_input("!provider add g1 https://api.example.com --key=#{FAKE_KEY} --global")
    assert @config.provider_spec("g1")

    reset_out
    @shell.execute_input("!provider remove g1")
    assert_includes @out.string, "still defined in another configuration scope"
    refute_includes @out.string, "Removed provider"
    assert @config.provider_spec("g1")
    assert_equal FAKE_KEY, Rubik::Security::SecretStore.fetch("providers.g1.api_key")

    reset_out
    @shell.execute_input("!provider remove g1 --global")
    assert_includes @out.string, "Removed provider 'g1'"
    assert_nil @config.provider_spec("g1")
    assert_nil Rubik::Security::SecretStore.fetch("providers.g1.api_key")
  end

  def test_allowed_dir_mode_persists_and_bare_grant_is_read_only
    ext = Dir.mktmpdir("rubik-ext-ro-")
    begin
      @shell.execute_input("!allow-dir #{ext} --ro --global")
      assert_includes @out.string, "Mode: Read-Only"

      reloaded = Rubik::Config.new(root_dir: @root, home_dir: @home)
      manager = Rubik::Buffer::Manager.new(root_dir: @root, config: reloaded,
                                           allowed_external_dirs: reloaded.fetch("workspace.allowed_external_dirs", []))
      assert_includes manager.allowed_external_dirs, ext
      refute_includes manager.rw_allowed_dirs, ext

      reset_out
      @shell.execute_input("!allow-dir #{ext} --rw --global")
      reloaded2 = Rubik::Config.new(root_dir: @root, home_dir: @home)
      manager2 = Rubik::Buffer::Manager.new(root_dir: @root, config: reloaded2,
                                            allowed_external_dirs: reloaded2.fetch("workspace.allowed_external_dirs", []))
      assert_includes manager2.rw_allowed_dirs, ext

      other = Dir.mktmpdir("rubik-ext-bare-")
      begin
        reset_out
        @shell.execute_input("!allow-dir #{other}")
        assert_includes @out.string, "Mode: Read-Only"
      ensure
        FileUtils.remove_entry(other)
      end
    ensure
      FileUtils.remove_entry(ext)
    end
  end

  def test_policy_blocked_does_not_claim_in_memory_change
    @shell.execute_input("!provider add pj https://api.example.com")
    reset_out
    @shell.execute_input("!provider set pj key #{FAKE_KEY} --project")
    assert_includes @out.string, "no change made"
    refute_includes @out.string, "change kept for this session only"
    assert_nil Rubik::Security::SecretStore.fetch("providers.pj.api_key")
  end

  def test_sandbox_on_preserves_configured_driver
    @config.set("sandbox.driver", "docker", persist: :global)
    @shell.execute_input("!sandbox on --global")
    assert_equal "docker", @config.fetch("sandbox.driver")
  end

  def test_config_set_schema_error_is_contained_in_command
    reset_out
    @shell.execute_input("!config set ui.verbosity null")
    assert_includes @out.string, "Error:"
    refute_includes @out.string, "[REPL Error]"
  end

  def test_secrets_has_and_delete_understand_project_scope
    Rubik::Security::SecretStore.set("providers.local.api_key.project", FAKE_KEY)
    reset_out
    @shell.execute_input("!secrets has providers.local.api_key --project")
    assert_includes @out.string, "providers.local.api_key: stored"

    reset_out
    @shell.execute_input("!secrets delete providers.ghost.api_key")
    assert_includes @out.string, "not found (nothing deleted)"

    reset_out
    @shell.execute_input("!secrets delete providers.local.api_key --project")
    assert_includes @out.string, "Deleted stored secret"
    assert_nil Rubik::Security::SecretStore.fetch("providers.local.api_key.project")
  end

  # --- #689 ----------------------------------------------------------------

  def test_context_add_and_drop_report_honest_outcomes
    reset_out
    @shell.execute_input("!context add")
    assert_includes @out.string, "Usage: !context add"

    reset_out
    @shell.execute_input("!context add missing.rb")
    assert_includes @out.string, "File not found"
    refute_includes @out.string, "Added missing.rb"

    reset_out
    @shell.execute_input("!context drop missing.rb")
    assert_includes @out.string, "not in the context index"
    refute_includes @out.string, "Removed missing.rb"

    outside = File.join(Dir.tmpdir, "outside_#{Process.pid}.rb")
    File.write(outside, "x = 1\n")
    begin
      reset_out
      @shell.execute_input("!context add #{outside}")
      assert_includes @out.string, "Security Error"
      refute_includes @out.string, "Added #{outside}"
    ensure
      FileUtils.rm_f(outside)
    end
  end

  def test_failed_mcp_add_rolls_back_definition
    reset_out
    @shell.execute_input("!mcp add dummy /nonexistent/binary")
    assert_includes @out.string, "rolled back"

    reset_out
    @shell.execute_input("!mcp status")
    refute_includes @out.string, "dummy"
  end

  def test_session_save_twice_and_existing_name
    @shell.execute_input("!session save foo")
    saved = File.join(@root, ".rubik", "sessions", "foo.jsonl")
    assert File.exist?(saved)

    reset_out
    @shell.execute_input("!session save foo")
    assert_includes @out.string, "already saved"
    assert File.exist?(saved)

    reset_out
    @shell.execute_input("!session save bar")
    assert_includes @out.string, "Session saved to"
    # `foo` exists on disk but is no longer the active session file.
    reset_out
    @shell.execute_input("!session save foo")
    assert_includes @out.string, "already exists"
  end

  def test_parse_scope_keeps_mid_argument_flags
    scope, args = Rubik::REPL::Commands::Base.parse_scope(["add", "git", "commit", "-g", "--project"])
    assert_equal :project, scope
    assert_equal ["add", "git", "commit", "-g"], args
  end

  def test_typo_inputs_do_not_mutate
    reset_out
    @shell.execute_input('!allow-cmd ad "git status" --project')
    assert_includes @out.string, "Unknown !allow-cmd subcommand"
    assert_empty @config.fetch("security.command_allowlist", [])

    reset_out
    @shell.execute_input("!verbosity bogus")
    assert_includes @out.string, "Usage: !verbosity"

    reset_out
    @shell.execute_input("!steps 5abc")
    assert_includes @out.string, "Usage: !steps"

    reset_out
    @shell.execute_input("!model set bogus something")
    assert_includes @out.string, "Usage: !model set"

    original_default = @config.model_spec(:default)["name"]
    ["!model contekt 100", "!model contekt abc"].each do |input|
      reset_out
      @shell.execute_input(input)
      assert_includes @out.string, "Unknown !model form 'contekt'"
      assert_equal original_default, @config.model_spec(:default)["name"]
    end
  end

  def test_model_switch_accepts_only_known_provider_as_first_token
    registry = Object.new
    registry.define_singleton_method(:list) { ["ollama", "openrouter"] }
    ctx = Object.new
    ctx.define_singleton_method(:llm_registry) { registry }
    ctx.define_singleton_method(:config) { nil }
    mod = Rubik::REPL::Commands::AgentModels

    assert mod.valid_model_switch_args?(["llama3"], ctx), "a single token is a model name"
    assert mod.valid_model_switch_args?(["ollama", "llama3"], ctx)
    assert mod.valid_model_switch_args?(["openrouter", "anthropic/claude"], ctx)
    refute mod.valid_model_switch_args?(["contekt", "100"], ctx)
    refute mod.valid_model_switch_args?(["contekt", "abc"], ctx)
  end

  # Issue #974: provider-name comparisons route through
  # ProviderKey.normalize, so NBSP padding matches the registered
  # provider and padded/invalid registry names canonicalize (no raise).
  def model_switch_ctx(registry_list, default_provider: "ollama")
    registry = Object.new
    registry.define_singleton_method(:list) { registry_list }
    registry.define_singleton_method(:models_catalog) { nil }
    registry.define_singleton_method(:get) do |_name|
      provider = Object.new
      provider.define_singleton_method(:model) { "default-model" }
      provider
    end
    config = Object.new
    config.define_singleton_method(:model_spec) { |_role| { "provider" => default_provider, "name" => "qwen2.5-coder:7b" } }
    ctx = Object.new
    ctx.define_singleton_method(:llm_registry) { registry }
    ctx.define_singleton_method(:config) { config }
    ctx
  end

  def test_registered_provider_names_normalizes_padded_and_invalid_names
    invalid = "OpenAI\xFF".dup.force_encoding("UTF-8")
    ctx = model_switch_ctx([" Ollama ", "\u00A0OpenRouter\u00A0", invalid, "OLLAMA"])
    mod = Rubik::REPL::Commands::AgentModels

    names = mod.registered_provider_names(ctx)

    assert_includes names, "ollama"
    assert_includes names, "openrouter"
    assert_equal 1, names.count("ollama"), "padded/cased duplicates must dedupe to one canonical name"
    refute_includes names, "", "blank/invalid registry names are dropped (#979), never matchable as provider \"\""
  end

  def test_valid_model_switch_args_accepts_nbsp_padded_provider_token
    ctx = model_switch_ctx(["ollama", "openrouter"])
    mod = Rubik::REPL::Commands::AgentModels

    assert mod.valid_model_switch_args?(["\u00A0Ollama\u00A0", "llama3"], ctx)
    refute mod.valid_model_switch_args?(["OpenAI\xFF".dup.force_encoding("UTF-8"), "llama3"], ctx)
  end

  def test_parse_model_target_and_args_handle_nbsp_padded_provider
    ctx = model_switch_ctx(["ollama", "openrouter"])
    mod = Rubik::REPL::Commands::AgentModels

    assert_equal ["ollama", "default-model"], mod.parse_model_target("\u00A0Ollama\u00A0", ctx)
    assert_equal ["openrouter", "some-model"], mod.parse_model_target("\u00A0OpenRouter\u00A0:some-model", ctx)
    assert_equal ["ollama", "llama3"], mod.parse_model_target("\u00A0Ollama\u00A0/llama3", ctx)
    assert_equal ["ollama", "llama3"], mod.parse_model_args(["\u00A0Ollama\u00A0", "llama3"], ctx)
    assert_equal ["ollama", ""], mod.parse_model_target("OpenAI\xFF".dup.force_encoding("UTF-8"), ctx)
  end

  # Issue #979: a blank/invalid registry entry must not make "" a
  # matchable provider — junk spellings fall back to the default
  # provider, and "/" must not crash on the empty split.
  def test_blank_registry_entry_never_matches_as_provider
    invalid = "OpenAI\xFF".dup.force_encoding("UTF-8")
    ctx = model_switch_ctx(["ollama", invalid, "  "])
    mod = Rubik::REPL::Commands::AgentModels

    assert_equal ["ollama", ":foo"], mod.parse_model_target(":foo", ctx)
    assert_equal ["ollama", "/foo"], mod.parse_model_target("/foo", ctx)
    assert_equal ["ollama", "/"], mod.parse_model_target("/", ctx)
    assert_equal ["ollama", ""], mod.parse_model_target("\u00A0", ctx)
    assert_equal ["ollama", ""], mod.parse_model_target(invalid, ctx)
    assert_equal ["ollama", "foo"], mod.parse_model_args(["", "foo"], ctx)
    refute mod.valid_model_switch_args?(["", "foo"], ctx)
    refute mod.valid_model_switch_args?([invalid, "foo"], ctx)
  end

  # Issue #979: parse_model_args is invalid-encoding-safe on every path
  # (non-array strip/split, array model strip, joined target strip) and
  # NBSP-padded model names are trimmed, not persisted verbatim.
  def test_parse_model_args_is_invalid_encoding_safe_on_all_paths
    ctx = model_switch_ctx(["ollama", "openrouter"])
    mod = Rubik::REPL::Commands::AgentModels
    invalid = "x\xFF".dup.force_encoding("UTF-8")

    assert_equal ["ollama", ""], mod.parse_model_args(invalid, ctx)
    assert_equal ["ollama", ""], mod.parse_model_args("ollama #{invalid}", ctx)
    assert_equal ["ollama", ""], mod.parse_model_args(["ollama", invalid], ctx)
    assert_equal ["ollama", ""], mod.parse_model_args([invalid], ctx)
    assert_equal ["ollama", ""], mod.parse_model_args([invalid, "llama3"], ctx)
    assert_equal ["ollama", "Llama"], mod.parse_model_args(["ollama", "\u00A0Llama\u00A0"], ctx)
    assert_equal ["ollama", "llama3"], mod.parse_model_args("ollama llama3", ctx)
  end

  # Issue #982: every missing/blank/invalid wholesale shape — String or
  # Array, nil or present-but-blank — resolves to the configured default
  # provider, never a hardcoded one shape-dependent fallback.
  def test_parse_model_args_missing_shapes_agree_on_configured_default
    ctx = model_switch_ctx(["ollama", "openrouter"], default_provider: "customprov")
    mod = Rubik::REPL::Commands::AgentModels
    invalid = "x\xFF".dup.force_encoding("UTF-8")

    [nil, "", [], [""], "   ", ["   "], "\u00A0", ["\u00A0"], invalid, [invalid]].each do |shape|
      assert_equal ["customprov", ""], mod.parse_model_args(shape, ctx),
                   "shape #{shape.inspect} must resolve to the configured default"
    end
    assert_equal ["ollama", ""], mod.parse_model_args(invalid, nil),
                 "nil ctx must not raise on an invalid wholesale String"
    assert_equal ["customprov", ""], mod.parse_model_target(nil, ctx)
    assert_equal ["customprov", ""], mod.parse_model_target("", ctx)
  end

  # Issue #982: Base.parse_context_limit Unicode-trims (NBSP-padded
  # numbers parse) and counts invalid UTF-8 as missing instead of
  # raising Encoding::CompatibilityError/ArgumentError from strip.
  def test_parse_context_limit_is_invalid_safe_and_unicode_trimmed
    base = Rubik::REPL::Commands::Base
    invalid = "4096\xFF".dup.force_encoding("UTF-8")

    assert_equal 4096, base.parse_context_limit("4096")
    assert_equal 4096, base.parse_context_limit(" 4096 ")
    assert_equal 4096, base.parse_context_limit("\u00A04096\u00A0")
    assert_equal 4096, base.parse_context_limit(4096)
    assert_nil base.parse_context_limit(invalid)
    assert_nil base.parse_context_limit("\xFF4096".dup.force_encoding("UTF-8"))
    assert_nil base.parse_context_limit(nil)
    assert_nil base.parse_context_limit("")
    assert_nil base.parse_context_limit("0")
    assert_nil base.parse_context_limit("12abc")
  end

  # Issue #982: role/mode/subcommand/limit tokens with invalid UTF-8
  # fall through to usage (or the unknown-form refusal) through the
  # registered handlers instead of raising ArgumentError from a bare
  # downcase/strip. Direct handler calls — the REPL tokenizer tends to
  # crash on such input first (broader, pre-existing).
  def test_model_handlers_refuse_invalid_encoding_tokens_without_raising
    @shell.agent_caller = false
    ctx = Rubik::REPL::CommandContext.new(@shell)
    handler = @shell.commands["model"][:handler]
    invalid = "x\xFF".dup.force_encoding("UTF-8")

    {
      ["context", invalid, "8192"] => "Usage: !model context",
      ["context", "fast", invalid] => "Usage: !model context",
      ["context", invalid] => "Usage: !model context",
      ["set", invalid, "ollama/llama3"] => "Usage: !model set",
      ["route", invalid] => "Usage: !model route",
      [invalid] => "Unknown !model form",
      [invalid, "llama3"] => "Unknown !model form",
      [""] => "Unknown !model form",
      ["\u00A0"] => "Unknown !model form",
      ["add", "testprov", "m2", "--context=#{invalid}"] => "Error: --context must be a positive integer."
    }.each do |args, expected|
      reset_out
      handler.call(args, ctx)
      assert_includes @out.string, expected, "#{args.inspect} must refuse cleanly: #{@out.string.inspect}"
    end
  end

  # Issue #982: the !provider add-model --context= suffix goes through
  # the same delete_prefix extraction, so an invalid suffix is refused
  # instead of raising from split before parse_context_limit runs.
  def test_provider_add_model_refuses_invalid_context_flag_without_raising
    reset_out
    @shell.execute_input("!provider add testprov openai https://api.example.com/v1")
    assert_includes @out.string, "Successfully added provider 'testprov'", @out.string

    @shell.agent_caller = false
    ctx = Rubik::REPL::CommandContext.new(@shell)
    handler = @shell.commands["provider"][:handler]
    invalid = "4096\xFF".dup.force_encoding("UTF-8")

    reset_out
    handler.call(["add-model", "testprov", "m2", "--context=#{invalid}"], ctx)
    assert_includes @out.string, "Error: --context must be a positive integer.", @out.string
  end

  # A blank model name must be refused with usage, never persisted as
  # name: "" — for both the set-role form and the provider switch form
  # (ollama is a registered provider in this setup, so the switch form
  # reaches handle_switch_default_model). A provider-alone switch with a
  # non-empty registry default model still succeeds.
  def test_model_handlers_refuse_blank_model_names_without_mutating_config
    @shell.agent_caller = false
    ctx = Rubik::REPL::CommandContext.new(@shell)
    handler = @shell.commands["model"][:handler]
    before_fast = @config.model_spec(:fast)["name"]
    before_default = @config.model_spec(:default)["name"]

    reset_out
    handler.call(["set", "fast", ""], ctx)
    assert_includes @out.string, "Usage: !model set", @out.string
    assert_equal before_fast, @config.model_spec(:fast)["name"]

    reset_out
    handler.call(["set", "fast", "\u00A0"], ctx)
    assert_includes @out.string, "Usage: !model set", @out.string
    assert_equal before_fast, @config.model_spec(:fast)["name"]

    reset_out
    handler.call(["ollama", ""], ctx)
    assert_includes @out.string, "Usage: !model [<provider>] <model_name>", @out.string
    assert_equal before_default, @config.model_spec(:default)["name"]

    reset_out
    handler.call(["ollama"], ctx)
    assert_includes @out.string, "Switched default model to ollama/", @out.string
    refute_includes @out.string, "Usage: !model"
    assert_equal before_default, @config.model_spec(:default)["name"]
  end

  # Issue #982: !provider add --context= goes through delete_prefix, so an
  # invalid suffix is refused instead of raising from split. An invalid
  # --key= suffix is extracted the same way and refused by the encoding
  # guard before --context handling, so it likewise never raises.
  def test_provider_add_refuses_invalid_context_flag_without_raising
    @shell.agent_caller = false
    ctx = Rubik::REPL::CommandContext.new(@shell)
    handler = @shell.commands["provider"][:handler]
    invalid = "4096\xFF".dup.force_encoding("UTF-8")

    reset_out
    handler.call(["add", "testprovctx", "openai", "https://api.example.com/v1", "--context=#{invalid}"], ctx)
    assert_includes @out.string, "Error: --context must be a positive integer.", @out.string
    assert_nil @config.provider_spec("testprovctx")

    reset_out
    handler.call(["add", "testprovctx2", "openai", "https://api.example.com/v1", "--key=#{invalid}", "--context=#{invalid}"], ctx)
    assert_includes @out.string, "Error: --key/--api-key/--key-env/--model values must be valid UTF-8.", @out.string
    assert_nil @config.provider_spec("testprovctx2")
  end

  # Issue #982: an invalid-UTF-8 --key=/--model=/--key-env= value is
  # refused before Config#set, so the in-memory config is never poisoned
  # with a value every later save! would fail to dump.
  def test_provider_add_refuses_invalid_encoding_flag_values_without_raising
    @shell.agent_caller = false
    ctx = Rubik::REPL::CommandContext.new(@shell)
    handler = @shell.commands["provider"][:handler]
    invalid = "x\xFF".dup.force_encoding("UTF-8")

    reset_out
    handler.call(["add", "testprovenc1", "openai", "https://api.example.com/v1", "--key=#{invalid}"], ctx)
    assert_includes @out.string, "Error: --key/--api-key/--key-env/--model values must be valid UTF-8.", @out.string
    assert_nil @config.provider_spec("testprovenc1")

    reset_out
    handler.call(["add", "testprovenc2", "openai", "https://api.example.com/v1", "--model=#{invalid}"], ctx)
    assert_includes @out.string, "Error: --key/--api-key/--key-env/--model values must be valid UTF-8.", @out.string
    assert_nil @config.provider_spec("testprovenc2")

    reset_out
    handler.call(["add", "testprovenc3", "openai", "https://api.example.com/v1", "--key-env=#{invalid}"], ctx)
    assert_includes @out.string, "Error: --key/--api-key/--key-env/--model values must be valid UTF-8.", @out.string
    assert_nil @config.provider_spec("testprovenc3")
  end

  # delete_prefix extraction preserves "=" inside flag values, identical
  # to split("=", 2).last for valid input (both --key= and --api-key=).
  def test_provider_add_preserves_equals_in_key_and_model_flags
    @shell.agent_caller = false
    ctx = Rubik::REPL::CommandContext.new(@shell)
    handler = @shell.commands["provider"][:handler]

    reset_out
    handler.call(["add", "testproveq", "openai", "https://api.example.com/v1", "--key=abc=def", "--model=m=1"], ctx)
    assert_includes @out.string, "Successfully added provider 'testproveq'", @out.string
    assert_equal "abc=def", @config.provider_spec("testproveq")["api_key"]
    assert_equal [{ "name" => "m=1", "context_limit" => 32_768 }], @config.provider_spec("testproveq")["models"]

    reset_out
    handler.call(["add", "testproveq2", "openai", "https://api.example.com/v1", "--api-key=xyz=1=2", "--model=n=2"], ctx)
    assert_includes @out.string, "Successfully added provider 'testproveq2'", @out.string
    assert_equal "xyz=1=2", @config.provider_spec("testproveq2")["api_key"]
    assert_equal [{ "name" => "n=2", "context_limit" => 32_768 }], @config.provider_spec("testproveq2")["models"]
  end

  # Issue #984: every !provider handler routes its tokens through
  # ProviderKey.normalize / Profiles.normalize_model_name, so invalid
  # UTF-8 counts as missing (usage / refusal) instead of raising
  # ArgumentError from a bare downcase — and never persists. Direct
  # handler calls: the REPL tokenizer tends to crash on such input first.
  def test_provider_handlers_refuse_invalid_encoding_tokens_without_raising
    reset_out
    @shell.execute_input("!provider add testprov openai https://api.example.com/v1")
    assert_includes @out.string, "Successfully added provider 'testprov'", @out.string

    @shell.agent_caller = false
    ctx = Rubik::REPL::CommandContext.new(@shell)
    handler = @shell.commands["provider"][:handler]
    invalid = "x\xFF".dup.force_encoding("UTF-8")
    models_before = @config.provider_spec("testprov")["models"].dup

    {
      [invalid] => "Usage: !provider",
      ["add", invalid, "https://api.example.com/v1"] => "Usage: !provider add",
      ["add", "newprov", invalid, "https://api.example.com/v1"] => "is not supported",
      ["add-model", "testprov", invalid] => "Usage: !provider add-model",
      ["add-model", invalid, "m2"] => "Usage: !provider add-model",
      ["remove-model", "testprov", invalid] => "Usage: !provider remove-model",
      ["set", "testprov", invalid, "x"] => "Usage: !provider set",
      ["set", "testprov", "type", invalid] => "Error: values must be valid UTF-8.",
      ["set", "testprov", "key", invalid] => "Error: values must be valid UTF-8.",
      ["remove", invalid] => "Usage: !provider remove",
      ["set-context", "testprov", "m2", invalid] => "Usage: !provider set-context",
      ["set-context", "testprov", invalid, "8192"] => "Usage: !provider set-context"
    }.each do |args, expected|
      reset_out
      handler.call(args, ctx)
      assert_includes @out.string, expected, "#{args.inspect} must refuse cleanly: #{@out.string.inspect}"
    end

    assert_nil @config.provider_spec("newprov")
    assert_equal models_before, @config.provider_spec("testprov")["models"],
                 "no empty-name model entry may be persisted"
    assert_equal "openai", @config.provider_spec("testprov")["type"]
    assert_nil @config.provider_spec("testprov")["api_key"]

    # The endpoint persists verbatim: an invalid-UTF-8 endpoint is
    # refused before normalize_endpoint/persist can poison the config.
    reset_out
    handler.call(["add", "provenc", "openai", "https://api.example.com/\xFF".dup.force_encoding("UTF-8")], ctx)
    assert_includes @out.string, "Error: endpoint values must be valid UTF-8.", @out.string
    assert_nil @config.provider_spec("provenc")

    # A blank --model= value (NBSP-only) must not write an empty name.
    reset_out
    handler.call(["add", "provblank", "https://api.example.com/v1", "--model=\u00A0"], ctx)
    assert_includes @out.string, "Error: --model value must not be blank.", @out.string
    assert_nil @config.provider_spec("provblank")
  end

  # Issue #984: the !steps agent gate and dispatch share the one
  # normalized keyword — padded "status" stays the ungated read-only
  # form, padded mutating forms still gate, invalid never raises.
  def test_steps_gate_and_dispatch_share_the_normalized_keyword
    handler = @shell.commands["steps"][:handler]

    reset_out
    handler.call(["\u00A0STATUS\u00A0"], agent_ctx)
    assert_includes @out.string, "Agentic Step Budget Configuration", @out.string
    refute_includes @out.string, "Security Error", @out.string

    reset_out
    handler.call(["\u00A0default\u00A0", "100"], agent_ctx)
    assert_includes @out.string, "Security Error: agent step-budget changes are operator-only.", @out.string
    assert_equal 40, @config.fetch("agent.max_steps"), "a gated change must not persist"

    reset_out
    handler.call(["x\xFF".dup.force_encoding("UTF-8")], agent_ctx)
    assert_includes @out.string, "Security Error", "invalid from an agent must gate, not raise: #{@out.string.inspect}"
    assert_equal 40, @config.fetch("agent.max_steps")

    @shell.agent_caller = false
    ctx = Rubik::REPL::CommandContext.new(@shell)

    reset_out
    handler.call(["x\xFF".dup.force_encoding("UTF-8")], ctx)
    assert_includes @out.string, "Usage: !steps", @out.string
    assert_equal 40, @config.fetch("agent.max_steps")

    reset_out
    handler.call(["\u00A05\u00A0"], ctx)
    assert_includes @out.string, "Agent default max steps set to 5", @out.string
    assert_equal 5, @config.fetch("agent.max_steps")
  end

  # Issue #984: !context / !verbosity / !verbose tokens refuse invalid
  # UTF-8 cleanly (usage / toggle) instead of raising from downcase.
  def test_context_family_refuses_invalid_encoding_tokens_without_raising
    @shell.agent_caller = false
    ctx = Rubik::REPL::CommandContext.new(@shell)
    invalid = "x\xFF".dup.force_encoding("UTF-8")

    reset_out
    @shell.commands["context"][:handler].call([invalid], ctx)
    assert_includes @out.string, "Usage: !context", @out.string

    reset_out
    @shell.commands["context"][:handler].call(["add", invalid], ctx)
    assert_includes @out.string, "Usage: !context add", @out.string

    reset_out
    @shell.commands["context"][:handler].call(["add", "\u00A0"], ctx)
    assert_includes @out.string, "Usage: !context add", "an NBSP-only file must count as missing: #{@out.string}"

    reset_out
    @shell.commands["verbosity"][:handler].call([invalid], ctx)
    assert_includes @out.string, "Usage: !verbosity", @out.string

    # Any unknown !verbose token toggles (pre-existing semantics);
    # invalid must toggle without raising, like any other unknown token.
    reset_out
    @shell.commands["verbose"][:handler].call([invalid], ctx)
    assert_includes @out.string, "Verbose mode toggled to", @out.string
  end

  # Issue #984: !context drop mirrors add — a blank/NBSP-only/invalid
  # file arg refuses with usage instead of raising or deleting.
  def test_context_drop_refuses_blank_file_without_raising
    @shell.agent_caller = false
    ctx = Rubik::REPL::CommandContext.new(@shell)
    invalid = "x\xFF".dup.force_encoding("UTF-8")

    [nil, "", "\u00A0", invalid].each do |file|
      reset_out
      @shell.commands["context"][:handler].call(["drop", file], ctx)
      assert_includes @out.string, "Usage: !context drop", "#{file.inspect} must refuse cleanly: #{@out.string.inspect}"
    end
  end

  # Issue #984: StepFormatter.normalize_level routes through
  # ProviderKey.normalize — NBSP-padded names match their level and
  # invalid UTF-8 counts as missing (default NORMAL) without raising.
  def test_step_formatter_normalize_level_handles_nbsp_and_invalid
    assert_equal Rubik::REPL::StepFormatter::LEVEL_VERBOSE,
                 Rubik::REPL::StepFormatter.normalize_level("\u00A0verbose\u00A0")
    assert_equal Rubik::REPL::StepFormatter::LEVEL_NORMAL,
                 Rubik::REPL::StepFormatter.normalize_level("x\xFF".dup.force_encoding("UTF-8"))
  end

  # Issue #984: both approval-add twins Unicode-trim their joined
  # entry — invalid UTF-8 counts as missing and NBSP-only entries hit
  # the empty guard instead of raising from ASCII strip or persisting.
  def test_approval_add_twins_refuse_invalid_and_nbsp_only_entries_without_raising
    invalid = "x\xFF".dup.force_encoding("UTF-8")
    prefix = Rubik::REPL::Commands::CommandPrefixApproval.new(config: @config, out: @out, guard: @shell.guard)
    broker = Rubik::REPL::Commands::BrokerEnvelopeApproval.new(config: @config, out: @out, guard: @shell.guard)

    [invalid, "\u00A0"].each do |entry|
      reset_out
      prefix.add([entry], :session)
      assert_includes @out.string, 'Usage: !allow-cmd add "<command prefix>"',
                      "#{entry.inspect} must refuse cleanly: #{@out.string.inspect}"

      reset_out
      broker.add([entry], :session)
      assert_includes @out.string, 'Usage: !broker allow "<capability>"',
                      "#{entry.inspect} must refuse cleanly: #{@out.string.inspect}"
    end

    assert_empty Array(@config.fetch("security.command_allowlist", []))
    assert_empty Array(@config.fetch("security.auto_approve", []))
  end

  # Issue #984: workspace-family subcommands refuse invalid tokens
  # cleanly; padded mutating forms still hit the agent veto (gate and
  # dispatch share the normalized subcommand), padded read-only forms
  # stay ungated.
  def test_workspace_family_refuses_invalid_tokens_and_vetoes_padded_mutations
    @shell.agent_caller = false
    ctx = Rubik::REPL::CommandContext.new(@shell)
    invalid = "x\xFF".dup.force_encoding("UTF-8")

    {
      "workspace" => "Usage: !workspace",
      "broker" => "Unknown !broker subcommand",
      "config" => "Usage: !config"
    }.each do |name, expected|
      reset_out
      @shell.commands[name][:handler].call([invalid], ctx)
      assert_includes @out.string, expected, "!#{name} must refuse cleanly: #{@out.string.inspect}"
    end

    # !allow-cmd's unknown-subcommand path runs the shorthand blocker,
    # which treats the (trimmed-to-empty) entry as broad and refuses it.
    reset_out
    @shell.commands["allow-cmd"][:handler].call([invalid], ctx)
    assert_includes @out.string, "Blocked:", @out.string

    # !allow-dir must not treat an invalid token as a target path.
    reset_out
    @shell.commands["allow-dir"][:handler].call([invalid], ctx)
    assert_includes @out.string, "Usage: !allow-dir", @out.string

    # !config list with an invalid filter counts as missing (unfiltered).
    reset_out
    @shell.commands["config"][:handler].call(["list", invalid], ctx)
    assert_includes @out.string, "Rubik Configuration", @out.string
    refute_includes @out.string, "No configuration entries found", @out.string

    # Agent vetoes fire on padded mutating spellings (shared normalized
    # subcommand), while padded read-only forms stay ungated.
    reset_out
    @shell.commands["broker"][:handler].call(["\u00A0allow\u00A0", "x"], agent_ctx)
    assert_includes @out.string, "approval-envelope changes are operator-only", @out.string

    reset_out
    @shell.commands["broker"][:handler].call(["\u00A0show\u00A0"], agent_ctx)
    assert_includes @out.string, "Approval Broker (operator envelope)", @out.string
    refute_includes @out.string, "operator-only", @out.string

    reset_out
    @shell.commands["allow-cmd"][:handler].call(["\u00A0add\u00A0", "node"], agent_ctx)
    assert_includes @out.string, "command allowlist changes are operator-only", @out.string
  end

  # Issue #984: Base.parse_context_limit caller pin — !history refuses
  # an invalid limit with usage + the default listing, without raising.
  def test_history_handler_refuses_invalid_limit_without_raising
    @shell.recorder.record_user_turn("question 1")
    @shell.recorder.record_user_turn("question 2")

    @shell.agent_caller = false
    ctx = Rubik::REPL::CommandContext.new(@shell)

    reset_out
    @shell.commands["history"][:handler].call(["x\xFF".dup.force_encoding("UTF-8")], ctx)
    assert_includes @out.string, "Usage: !history", @out.string
    assert_includes @out.string, "question 2", "an invalid limit must fall back to the default listing: #{@out.string}"
  end

  def test_mcp_unknown_servers_report_not_found
    reset_out
    @shell.execute_input("!mcp disconnect nosuch")
    assert_includes @out.string, "not found"
    reset_out
    @shell.execute_input("!mcp remove nosuch")
    assert_includes @out.string, "not found"
  end

  def test_plugin_enable_disable_admit_no_effect
    reset_out
    @shell.execute_input("!plugin enable ghost")
    assert_includes @out.string, "not implemented"
    refute_includes @out.string, "enabled (placeholder)"

    reset_out
    @shell.execute_input("!plugin disable ghost")
    assert_includes @out.string, "not implemented"
  end

  def test_plan_defaults_to_no_without_explicit_approval
    # Non-interactive ask_yes_no returns its default; "y" would execute an
    # unapproved plan (issue #684 finding 2).
    router = Object.new
    router.define_singleton_method(:route) { |**| { provider: nil, role: "default", model: "m" } }
    @shell.define_singleton_method(:router) { router }
    loop_obj = Object.new
    loop_obj.define_singleton_method(:run) { |_task, **| { ok: true, output: "1. do the thing" } }
    @shell.define_singleton_method(:orchestrator_loop) { |*| loop_obj }
    captured = nil
    @shell.define_singleton_method(:ask_yes_no) do |_prompt, default:|
      captured = default
      default
    end

    reset_out
    @shell.execute_input("!plan do the thing")
    assert_equal "n", captured
    assert_includes @out.string, "Plan cancelled"
    refute_includes @out.string, "Executing approved plan"
  end

  def test_mcp_connect_refuses_to_replace_configured_definition
    @shell.execute_input("!mcp add cfgd #{RbConfig.ruby} /nonexistent/server.rb")
    # The add fails to start and rolls back, so use a stub manager instead.
    manager = Object.new
    manager.define_singleton_method(:servers) { { "cfgd" => {} } }
    manager.define_singleton_method(:connect) { |*| raise "should not be called" }
    ctx = FakeCtx.new(agent: false, out: @out, mcp: manager)
    reset_out
    @shell.commands["mcp"][:handler].call(["connect", "cfgd", "ruby", "server.rb"], ctx)
    assert_includes @out.string, "already configured"
  end

  def test_plugin_remove_requires_confirmation
    storage = Object.new
    storage.define_singleton_method(:remove_plugin) { |*, **| raise "should not delete" }
    manager = Object.new
    manager.define_singleton_method(:unload_plugin) { |*, **| false }
    ctx = FakeCtx.new(agent: false, out: @out, plugin_manager: manager, plugin_storage: storage)
    ctx.define_singleton_method(:ask_yes_no) { |*, **| "n" }
    reset_out
    @shell.commands["plugin"][:handler].call(["remove", "ghost"], ctx)
    assert_includes @out.string, "Cancelled"
  end

  # --- doubles -------------------------------------------------------------

  class MemoryBackend
    def initialize
      @saved = {}
    end

    def write(name, value) = @saved[name] = value
    def read(name) = @saved[name]

    def delete(name)
      @saved.delete(name)
      true
    end
  end

  class FakeSupervisor
    attr_reader :kill_all_calls

    def initialize = @kill_all_calls = 0
    def kill_all = @kill_all_calls += 1
  end

  class FakeTaskManager
    attr_reader :kill_all_calls

    def initialize = @kill_all_calls = 0
    def kill_all = @kill_all_calls += 1
  end

  class FakeDmesg
    attr_reader :clear_calls

    def initialize = @clear_calls = 0
    def clear! = @clear_calls += 1
    def tail(*) = []
  end

  class FakeLspManager
    def status_summary = { enabled: false, servers: {} }
  end

  class FakeCtx
    attr_reader :out, :dmesg, :config, :plugin_manager, :plugin_storage

    def initialize(agent:, out:, supervisor: nil, tasks: nil, dmesg: nil, lsp: nil, config: nil,
                   mcp: nil, plugin_manager: nil, plugin_storage: nil)
      @agent = agent
      @out = out
      @supervisor = supervisor
      @tasks = tasks
      @dmesg = dmesg
      @lsp = lsp
      @config = config
      @mcp = mcp
      @plugin_manager = plugin_manager
      @plugin_storage = plugin_storage
    end

    def agent_caller = @agent
    def subagent_supervisor = @supervisor
    def task_manager = @tasks

    def lsp_manager = @lsp

    def mcp_manager = @mcp
  end
end
