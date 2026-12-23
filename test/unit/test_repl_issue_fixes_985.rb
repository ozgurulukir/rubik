# frozen_string_literal: true

require_relative "../test_helper"
require "stringio"
require "tmpdir"

# Focused regression coverage for issue #985: remaining REPL command
# tokens route through ProviderKey.normalize (Unicode trim + downcase,
# invalid counts as missing) instead of bare String#downcase/strip,
# which missed NBSP-padded spellings and raised on invalid UTF-8.
class TestReplIssueFixes985 < Minitest::Test
  FakeTTYInput = Object.new
  def FakeTTYInput.tty?
    true
  end

  QuietOutput = Object.new
  def QuietOutput.puts(*); end
  def QuietOutput.print(*); end

  def setup
    @root = Dir.mktmpdir("rubik-issue985-root-")
    @home = Dir.mktmpdir("rubik-issue985-home-")
    @out = StringIO.new
    @config = Rubik::Config.new(root_dir: @root, home_dir: @home)
    @shell = Rubik::REPL::Shell.new(config: @config, output: @out, root_dir: @root)
    @extra_shells = []
    @extra_dirs = []
  end

  def teardown
    @shell&.stop
    @extra_shells.each(&:stop)
    @extra_dirs.each { |d| remove_temp_dir(d) if d && File.directory?(d) }
    remove_temp_dir(@root) if @root && File.directory?(@root)
    remove_temp_dir(@home) if @home && File.directory?(@home)
  end

  def reset_out
    @out.truncate(0)
    @out.rewind
  end

  def padded(token)
    "\u00A0#{token}\u00A0"
  end

  def invalid_token(text)
    "#{text}\xFF".force_encoding("UTF-8")
  end

  def handler_for(name)
    @shell.commands[name][:handler]
  end

  def human_ctx
    @shell.agent_caller = false
    Rubik::REPL::CommandContext.new(@shell)
  end

  # --- NBSP acceptance via execute_input ----------------------------------

  def test_session_list_accepts_nbsp_padded_subcommand
    reset_out
    @shell.execute_input("!session \"#{padded('list')}\"")
    refute_includes @out.string, "Usage: !session <list", @out.string
    assert_includes @out.string, "Recorded Sessions"
  end

  def test_session_prune_padded_days_and_apply_flag
    old_file = File.join(@root, ".rubik", "sessions", "old-prune.jsonl")
    FileUtils.mkdir_p(File.dirname(old_file))
    File.write(old_file, "{}\n")
    old_time = Time.now - (40 * 86_400)
    File.utime(old_time, old_time, old_file)

    reset_out
    @shell.execute_input("!session prune \"#{padded('30')}\"")
    assert_includes @out.string, "Would delete 1 project session(s) older than 30d", @out.string
    assert_includes @out.string, "Dry run"
    assert File.exist?(old_file), "a dry run must not delete"

    reset_out
    @shell.execute_input("!session prune \"#{padded('30')}\" \"#{padded('--apply')}\"")
    assert_includes @out.string, "Deleted 1 project session(s) older than 30d", @out.string
    refute File.exist?(old_file), "padded --apply with padded 30 must delete >30d files, not default to 7d"
  end

  def test_session_save_trims_nbsp_padded_name_and_preserves_case
    reset_out
    @shell.execute_input("!session save \"#{padded('MySave')}\"")
    assert_includes @out.string, "Session saved to", @out.string
    assert File.exist?(File.join(@root, ".rubik", "sessions", "MySave.jsonl")), @out.string
    refute File.exist?(File.join(@root, ".rubik", "sessions", "#{padded('MySave')}.jsonl"))

    reset_out
    @shell.execute_input("!session save \"#{padded('')}\"")
    assert_includes @out.string, "Usage: !session save <name>", @out.string
  end

  def test_buffer_mcp_tasks_lsp_accept_nbsp_padded_status_and_list
    reset_out
    @shell.execute_input("!autoapply \"#{padded('status')}\"")
    assert_includes @out.string, "Buffer Auto-Apply Policy:", @out.string

    reset_out
    @shell.execute_input("!mcp \"#{padded('status')}\"")
    assert_includes @out.string, "Model Context Protocol (MCP) Servers", @out.string

    reset_out
    @shell.execute_input("!tasks \"#{padded('list')}\"")
    assert_includes @out.string, "No background tasks currently running or tracked.", @out.string

    reset_out
    @shell.execute_input("!lsp \"#{padded('status')}\"")
    assert_includes @out.string, "=== LSP Integration Status ===", @out.string
  end

  def test_sandbox_accepts_nbsp_padded_status_and_on
    reset_out
    @shell.execute_input("!sandbox \"#{padded('status')}\"")
    assert_includes @out.string, "=== Sandbox Status ===", @out.string

    reset_out
    @shell.execute_input("!sandbox \"#{padded('on')}\"")
    assert_includes @out.string, "[Sandbox] Enabled", @out.string
    assert_equal true, @config.fetch("sandbox.enabled")
  end

  def test_dmesg_padded_non_clear_token_does_not_clear
    reset_out
    @shell.execute_input("!dmesg \"#{padded('status')}\"")
    refute_includes @out.string, "cleared", @out.string
    assert_includes @out.string, "Kernel dmesg log buffer is empty.", @out.string
  end

  def test_system_help_and_runtime_accept_nbsp_padded_target
    reset_out
    @shell.execute_input("!help \"#{padded('!mcp')}\"")
    assert_includes @out.string, "!mcp: Manage MCP servers", @out.string

    reset_out
    @shell.execute_input("!runtime \"#{padded('all')}\"")
    assert_includes @out.string, "Rubik Spatiotemporal Runtime Diagnostics", @out.string
    assert_includes @out.string, "[Services / Coeffects Active", @out.string
  end

  def test_storage_doctor_refs_and_type_accept_nbsp_padded_tokens
    store_root = Dir.mktmpdir("rubik-issue985-store-")
    @extra_dirs << store_root
    store = Rubik::Storage::Store.new(root: store_root, project: "cmdproj")
    store.put(type: "note", title: "Padded note", body: "NOTE-BODY", ref: "padded-note")
    ctx = Struct.new(:out).new(@out)

    reset_out
    Rubik::REPL::Commands::Storage.dispatch([padded("doctor")], ctx, store)
    assert_includes @out.string, "# Storage doctor:", @out.string

    reset_out
    Rubik::REPL::Commands::Storage.dispatch([padded("refs")], ctx, store)
    assert_includes @out.string, "padded-note", @out.string

    reset_out
    Rubik::REPL::Commands::Storage.dispatch([padded("note")], ctx, store)
    assert_includes @out.string, "Padded note", @out.string

    reset_out
    Rubik::REPL::Commands::Storage.dispatch([padded("migrate")], ctx, store)
    assert_includes @out.string, "# Storage legacy migration (dry-run)", @out.string

    reset_out
    Rubik::REPL::Commands::Storage.dispatch([padded("migrate"), padded("--apply")], ctx, store)
    assert_includes @out.string, "# Storage legacy migration (apply)", @out.string
  end

  def test_secrets_backend_and_list_accept_nbsp_padded_subcommands
    reset_out
    @shell.execute_input("!secrets \"#{padded('backend')}\"")
    assert_includes @out.string, "Secret store backend:", @out.string

    reset_out
    @shell.execute_input("!secrets \"#{padded('list')}\"")
    assert_includes @out.string, "No providers configured.", @out.string

    reset_out
    @shell.execute_input("!secrets")
    assert_includes @out.string, "Secret store backend:", "bare !secrets keeps the backend default: #{@out.string}"
  end

  def test_subagents_and_plugins_accept_nbsp_padded_list
    reset_out
    @shell.execute_input("!subagents \"#{padded('list')}\"")
    assert_includes @out.string, "No subagents currently running or tracked.", @out.string

    reset_out
    @shell.execute_input("!plugin \"#{padded('list')}\"")
    assert_includes @out.string, "Plugins", @out.string
    assert_includes @out.string, "No plugins installed.", @out.string
  end

  # --- !goal (P0: padded resume/list must not execute a goal) -------------

  def with_goal_spies
    calls = Hash.new { |h, k| h[k] = [] }
    mod = Rubik::Orchestrator::GoalSession
    originals = {}
    [:execute_goal, :resume_suspended_goal, :list_suspended_goals].each do |name|
      originals[name] = mod.method(name)
      mod.define_singleton_method(name) { |*args| calls[name] << args }
    end
    yield calls
  ensure
    originals&.each do |name, orig|
      mod.define_singleton_method(name) { |*args, **kwargs| orig.call(*args, **kwargs) }
    end
  end

  def test_goal_padded_resume_and_list_do_not_execute_goal
    with_goal_spies do |calls|
      reset_out
      @shell.execute_input("!goal \"#{padded('resume')}\"")
      assert_equal 1, calls[:resume_suspended_goal].size, @out.string
      assert_empty calls[:execute_goal], "padded single-arg resume must not fall through to execute_goal"

      reset_out
      @shell.execute_input("!goal \"#{padded('list')}\"")
      assert_equal 1, calls[:list_suspended_goals].size, @out.string
      assert_empty calls[:execute_goal], "padded single-arg list must not fall through to execute_goal"

      reset_out
      @shell.execute_input("!goal \"#{padded('')}\"")
      assert_includes @out.string, "Usage: !goal", @out.string
      assert_empty calls[:execute_goal], "an NBSP-only goal is usage, not execute_goal(NBSP)"
    end
  end

  def test_goal_steps_flag_accepts_nbsp_padded_token
    parsed = Rubik::REPL::Commands::AgentExecution.send(:parse_goal_args, [padded("--steps=50"), "fix", "it"])
    assert_equal({ custom_steps: 50, goal_text: "fix it", valid: true }, parsed)

    parsed = Rubik::REPL::Commands::AgentExecution.send(:parse_goal_args, [padded("--steps"), padded("200"), "ship"])
    assert_equal({ custom_steps: 200, goal_text: "ship", valid: true }, parsed)

    parsed = Rubik::REPL::Commands::AgentExecution.send(:parse_goal_args, [padded("")])
    assert_equal "", parsed[:goal_text]
    assert parsed[:valid]
  end

  # --- !prune (direct handler: test env leaves the pruner unbound) --------

  def test_pruner_padded_status_now_and_blank_usage
    harness = Object.new
    harness.define_singleton_method(:status_text) { "PRUNER-STATUS" }
    harness.define_singleton_method(:prune) { |**_kwargs| "PRUNER-RAN" }
    context = Rubik::Runtime::Context.new
    context.provide(Rubik::Coeffects::PRUNER, harness)
    runtime_manager = Object.new
    runtime_manager.define_singleton_method(:context) { context }
    ctx = Struct.new(:out, :runtime_manager, :config).new(@out, runtime_manager, @config)
    handler = handler_for("prune")

    reset_out
    handler.call([padded("status")], ctx)
    assert_includes @out.string, "PRUNER-STATUS", @out.string

    reset_out
    handler.call([padded("now")], ctx)
    assert_includes @out.string, "PRUNER-RAN", @out.string

    reset_out
    handler.call([], ctx)
    assert_includes @out.string, "PRUNER-STATUS", "bare !prune keeps the status default: #{@out.string}"

    reset_out
    handler.call([padded("")], ctx)
    assert_includes @out.string, "Usage: !prune", @out.string
  end

  # --- Agent/broker gates: one normalized token feeds gate + dispatch -----

  def test_agent_gates_padded_read_only_ungated_and_mutating_gated
    @config.set("lsp.enabled", false, persist: :session)
    @shell.agent_caller = true
    begin
      reset_out
      @shell.execute_input("!mcp \"#{padded('status')}\"")
      assert_includes @out.string, "Model Context Protocol (MCP) Servers", @out.string
      refute_includes @out.string, "Security Error"

      reset_out
      @shell.execute_input("!mcp \"#{padded('add')}\" evil ruby x.rb")
      assert_includes @out.string, "Security Error: MCP server management ('add') is operator-only", @out.string
      assert_empty @shell.mcp_manager.servers

      reset_out
      @shell.execute_input("!lsp \"#{padded('status')}\"")
      assert_includes @out.string, "=== LSP Integration Status ===", @out.string
      refute_includes @out.string, "Security Error"

      reset_out
      @shell.execute_input("!lsp \"#{padded('on')}\"")
      assert_includes @out.string, "Security Error: LSP server management ('on') is operator-only", @out.string
      assert_equal false, @config.fetch("lsp.enabled"), "padded mutating !lsp on must stay gated"

      reset_out
      @shell.execute_input("!autoapply \"#{padded('status')}\"")
      assert_includes @out.string, "Buffer Auto-Apply Policy:", @out.string
      refute_includes @out.string, "Security Error"

      reset_out
      @shell.execute_input("!autoapply \"#{padded('always')}\"")
      assert_includes @out.string, "Security Error: buffer autoapply policy is operator-only", @out.string
      assert_equal "manual", @config.fetch("buffer.auto_apply"), "padded mutating !autoapply must stay gated"

      reset_out
      @shell.execute_input("!dmesg \"#{padded('clear')}\"")
      assert_includes @out.string, "Security Error: clearing the kernel dmesg ring is operator-only.", @out.string
      refute_includes @out.string, "cleared"
    ensure
      @shell.agent_caller = false
    end
  end

  # --- Blank-check strips (ids/prompts payloads untouched) -----------------

  def test_tasks_and_subagents_blank_id_checks_use_unicode_trim
    reset_out
    @shell.execute_input("!tasks status \"#{padded('')}\"")
    assert_includes @out.string, "Usage: !tasks status <task_id>", @out.string

    reset_out
    @shell.execute_input("!tasks kill \"#{padded('')}\"")
    assert_includes @out.string, "Usage: !tasks kill <task_id>", @out.string

    reset_out
    @shell.execute_input("!tasks logs \"#{padded('')}\"")
    assert_includes @out.string, "Usage: !tasks logs <task_id>", @out.string

    ["-5", "0", "abc", ""].each do |bad|
      reset_out
      @shell.execute_input("!tasks logs t1 --tail #{bad}".rstrip)
      assert_includes @out.string, "Invalid --tail value:", "tail=#{bad.inspect} must be rejected: #{@out.string}"
    end

    reset_out
    @shell.execute_input("!tasks logs t1 -n -1")
    assert_includes @out.string, "Invalid --tail value:", @out.string

    reset_out
    @shell.execute_input("!tasks logs t1 --tail 10")
    assert_includes @out.string, "Task 't1' not found.", @out.string
    refute_includes @out.string, "Invalid --tail value:", @out.string

    reset_out
    @shell.execute_input("!subagents status \"#{padded('')}\"")
    assert_includes @out.string, "Usage: !subagents status <subagent_id>", @out.string

    reset_out
    @shell.execute_input("!subagents kill \"#{padded('')}\"")
    assert_includes @out.string, "Usage: !subagents kill <subagent_id>", @out.string

    reset_out
    @shell.execute_input("!subagents extend \"#{padded('')}\"")
    assert_includes @out.string, "Usage: !subagents extend <subagent_id>", @out.string

    reset_out
    @shell.execute_input("!subagents resume \"#{padded('')}\"")
    assert_includes @out.string, "No paused subagents to resume.", @out.string

    reset_out
    @shell.execute_input("!subagents wait \"#{padded('1')}\"")
    assert_includes @out.string, "Waiting for subagents (timeout: 1s)...", @out.string
    assert_includes @out.string, "No active subagents tracked.", @out.string
  end

  # --- Present-but-blank falls to usage; absent keeps its default ----------

  def test_present_blank_subcommands_fall_to_usage
    {
      "!session \"#{padded('')}\"" => "Usage: !session <list",
      "!autoapply \"#{padded('')}\"" => "Usage: !autoapply",
      "!tasks \"#{padded('')}\"" => "Unknown !tasks subcommand:",
      "!secrets \"#{padded('')}\"" => "Usage: !secrets",
      "!subagents \"#{padded('')}\"" => "Unknown !subagents subcommand:",
      "!plugin \"#{padded('')}\"" => "Unknown command:",
      "!mcp \"#{padded('')}\"" => "Unknown !mcp action ''",
      "!lsp \"#{padded('')}\"" => "Usage: !lsp"
    }.each do |input, expected|
      reset_out
      @shell.execute_input(input)
      assert_includes @out.string, expected, "#{input}: #{@out.string}"
    end
  end

  def test_absent_subcommands_keep_their_defaults
    {
      "!session" => "Recorded Sessions",
      "!mcp" => "Model Context Protocol (MCP) Servers",
      "!lsp" => "=== LSP Integration Status ===",
      "!tasks" => "No background tasks currently running or tracked.",
      "!subagents" => "No subagents currently running or tracked.",
      "!plugin" => "No plugins installed.",
      "!sandbox" => "=== Sandbox Status ===",
      "!autoapply" => "Buffer Auto-Apply Policy:"
    }.each do |input, expected|
      reset_out
      @shell.execute_input(input)
      assert_includes @out.string, expected, "#{input}: #{@out.string}"
    end
  end

  # --- Invalid UTF-8 via direct handler calls (tokenizer is PR3's layer) ---

  def test_invalid_utf8_subcommands_refused_without_raising
    ctx = human_ctx

    reset_out
    handler_for("session").call([invalid_token("list")], ctx)
    assert_includes @out.string, "Usage: !session <list", @out.string

    reset_out
    handler_for("session").call(["save", invalid_token("name")], ctx)
    assert_includes @out.string, "Usage: !session save <name>", @out.string

    reset_out
    handler_for("autoapply").call([invalid_token("status")], ctx)
    assert_includes @out.string, "Usage: !autoapply", @out.string

    reset_out
    handler_for("mcp").call([invalid_token("status")], ctx)
    assert_includes @out.string, "Unknown !mcp action ''", @out.string

    reset_out
    handler_for("tasks").call([invalid_token("list")], ctx)
    assert_includes @out.string, "Unknown !tasks subcommand:", @out.string

    reset_out
    handler_for("lsp").call([invalid_token("status")], ctx)
    assert_includes @out.string, "Usage: !lsp", @out.string

    reset_out
    handler_for("secrets").call([invalid_token("backend")], ctx)
    assert_includes @out.string, "Usage: !secrets", @out.string

    reset_out
    handler_for("subagents").call([invalid_token("list")], ctx)
    assert_includes @out.string, "Unknown !subagents subcommand:", @out.string

    reset_out
    handler_for("plugin").call([invalid_token("list")], ctx)
    assert_includes @out.string, "Unknown command:", @out.string

    reset_out
    handler_for("help").call([invalid_token("mcp")], ctx)
    assert_includes @out.string, "No help found for !", @out.string

    reset_out
    handler_for("sandbox").call([invalid_token("on")], ctx)
    assert_includes @out.string, "Unknown subcommand or driver: ''", @out.string
    assert_equal false, @config.fetch("sandbox.enabled"), "an invalid sandbox token must not enable anything"
  end

  def test_invalid_utf8_goal_and_storage_tokens_refused_without_raising
    with_goal_spies do |calls|
      reset_out
      handler_for("goal").call([invalid_token("resume")], human_ctx)
      assert_includes @out.string, "Usage: !goal", @out.string
      assert_empty calls[:execute_goal]
      assert_empty calls[:resume_suspended_goal]
    end

    fake_store = Object.new
    fake_store.define_singleton_method(:refs) { {} }
    fake_store.define_singleton_method(:project) { "proj" }
    fake_store.define_singleton_method(:get) { |**_kwargs| nil }
    ctx = Struct.new(:out).new(@out)
    reset_out
    Rubik::REPL::Commands::Storage.dispatch([invalid_token("doctor")], ctx, fake_store)
    assert_includes @out.string, "Storage entity not found:", @out.string
  end

  # --- Plugins flags + yes/no gate ------------------------------------------

  def plugin_ctx(storage:, manager:, answer: "n")
    ctx = Struct.new(:out, :plugin_manager, :plugin_storage) do
      def runtime_manager = nil
    end.new(@out, manager, storage)
    ctx.define_singleton_method(:ask_yes_no) { |*_args, **_kwargs| answer }
    ctx
  end

  def test_plugins_padded_global_force_and_answer_gate
    removed = []
    storage = Object.new
    storage.define_singleton_method(:remove_plugin) do |name, scope:|
      removed << [name, scope]
      { ok: true }
    end
    storage.define_singleton_method(:discover_plugins) { [] }
    manager = Object.new
    manager.define_singleton_method(:unload_plugin) { |*_args, **_kwargs| false }
    manager.define_singleton_method(:registered_plugins) { [] }
    manager.define_singleton_method(:aliases) { {} }

    ctx = plugin_ctx(storage: storage, manager: manager)
    reset_out
    handler_for("plugin").call(["remove", "p", padded("--global"), padded("--force")], ctx)
    assert_equal [["p", :global]], removed, @out.string
    assert_includes @out.string, "deleted from disk (global)", @out.string

    removed.clear
    ctx_yes = plugin_ctx(storage: storage, manager: manager, answer: padded("yes"))
    reset_out
    handler_for("plugin").call(["remove", "p", padded("--global")], ctx_yes)
    assert_equal [["p", :global]], removed, "padded --global must not fall back to project scope: #{@out.string}"

    removed.clear
    ctx_bad = plugin_ctx(storage: storage, manager: manager, answer: invalid_token("yes"))
    reset_out
    handler_for("plugin").call(["remove", "p"], ctx_bad)
    assert_empty removed, "an invalid answer must cancel (fail-closed)"
    assert_includes @out.string, "Cancelled: plugin 'p' was not removed.", @out.string
  end

  def test_plugins_add_padded_global_flag_uses_global_scope
    added = []
    storage = Object.new
    storage.define_singleton_method(:add_plugin) do |path, scope:|
      added << [path, scope]
      { ok: true, name: "p", path: "/tmp/p.rb", type: :file }
    end
    manager = Object.new
    manager.define_singleton_method(:load_plugin_file) { |*_args, **_kwargs| false }
    ctx = plugin_ctx(storage: storage, manager: manager)

    reset_out
    handler_for("plugin").call(["add", "/tmp/p.rb", padded("--global")], ctx)
    assert_equal [["/tmp/p.rb", :global]], added, @out.string
    assert_includes @out.string, "added successfully", @out.string
  end

  # --- Base.parse_scope -----------------------------------------------------

  def test_parse_scope_accepts_nbsp_padded_leading_and_trailing_flags
    scope, rest = Rubik::REPL::Commands::Base.parse_scope([padded("--project"), "x"])
    assert_equal :project, scope
    assert_equal ["x"], rest

    scope, rest = Rubik::REPL::Commands::Base.parse_scope(["x", padded("--global")])
    assert_equal :global, scope
    assert_equal ["x"], rest, "the padded trailing flag must be popped, not left as an argument"

    scope, rest = Rubik::REPL::Commands::Base.parse_scope(["x", "-g", "-p"])
    assert_equal :project, scope
    assert_equal ["x", "-g"], rest, "exactly one trailing flag is consumed (#689)"

    scope, rest = Rubik::REPL::Commands::Base.parse_scope([invalid_token("--global")])
    assert_equal :session, scope
    assert_equal 1, rest.size

    scope, rest = Rubik::REPL::Commands::Base.parse_scope([])
    assert_equal :session, scope
    assert_equal [], rest
  end

  # --- Confirmations (the leaf behind plugins/plan/lifecycle prompts) -------

  def build_yes_no_shell(reline)
    cfg_dir = Dir.mktmpdir("rubik_985_yn")
    home = Dir.mktmpdir("rubik_985_yn_home")
    @extra_dirs.push(cfg_dir, home)
    shell = Rubik::REPL::Shell.new(
      config: Rubik::Config.new(root_dir: cfg_dir, home_dir: home),
      output: QuietOutput, input: FakeTTYInput, reline: reline, root_dir: cfg_dir
    )
    @extra_shells << shell
    shell
  end

  def with_env(key, value)
    old = ENV.fetch(key, nil)
    value ? ENV[key] = value : ENV.delete(key)
    yield
  ensure
    old ? ENV[key] = old : ENV.delete(key)
  end

  def test_confirmations_accept_nbsp_padded_yes_and_invalid_falls_to_default
    answers = [padded("yes"), padded("YES"), invalid_token("yes"), padded("")]
    fake_reline = Object.new
    fake_reline.define_singleton_method(:readline) { |*_args| answers.shift }
    shell = build_yes_no_shell(fake_reline)

    with_env("RUBIK_TEST", nil) do
      assert_equal "yes", shell.ask_yes_no("Devam?", default: "n")
      assert_equal "yes", shell.ask_yes_no("Devam?", default: "n")
      assert_equal "n", shell.ask_yes_no("Devam?", default: "n"), "invalid answer -> default, no raise"
      assert_equal "n", shell.ask_yes_no("Devam?", default: "n"), "NBSP-only answer -> default"
    end
  end

  def test_confirmations_trim_padded_default_and_keep_interrupt_default
    fake_reline = Object.new
    fake_reline.define_singleton_method(:readline) { |*_args| "\n" }
    shell = build_yes_no_shell(fake_reline)
    with_env("RUBIK_TEST", nil) do
      assert_equal "y", shell.ask_yes_no("Plan?", default: padded("Y"))
    end

    interrupting = Object.new
    interrupting.define_singleton_method(:readline) { |*_args| raise Interrupt }
    shell = build_yes_no_shell(interrupting)
    with_env("RUBIK_TEST", nil) do
      assert_equal "n", shell.ask_yes_no("Plan?", default: "n")
    end
  end

  def test_dmesg_parse_args_accepts_padded_flags_and_ignores_invalid_tokens
    opts = Rubik::REPL::Commands::Dmesg.parse_args([padded("-n5"), padded("-lWARN"), invalid_token("-s")])
    assert_equal 5, opts[:limit]
    assert_equal "WARN", opts[:level], "combined -l payload keeps raw case"
    assert_nil opts[:subsystem], "invalid token is ignored, not raised on"

    opts = Rubik::REPL::Commands::Dmesg.parse_args([invalid_token("bogus")])
    assert_equal 50, opts[:limit]
  end

  def test_storage_invalid_selector_is_not_found_without_raising
    store_root = Dir.mktmpdir("rubik-issue985-store-")
    @extra_dirs << store_root
    store = Rubik::Storage::Store.new(root: store_root, project: "cmdproj")
    store.put(type: "note", title: "Padded note", body: "NOTE-BODY", ref: "padded-note")
    ctx = Struct.new(:out).new(@out)

    reset_out
    Rubik::REPL::Commands::Storage.dispatch([invalid_token("note")], ctx, store)
    assert_includes @out.string, "not found", @out.string
  end
end
