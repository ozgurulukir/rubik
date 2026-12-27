# frozen_string_literal: true

require_relative "../test_helper"
require "stringio"
require_relative "../../lib/rubik/repl/commands/agent_execution"
require_relative "../../lib/rubik/repl/commands/dmesg"
require_relative "../../lib/rubik/repl/commands/plugins"
require_relative "../../lib/rubik/repl/commands/subagents"
require_relative "../../lib/rubik/storage/store"
require_relative "../../lib/rubik/tools/builtins/exec"
require_relative "../../lib/rubik/tools/builtins/lsp"
require_relative "../../lib/rubik/tools/builtins/symbols"
require_relative "../../lib/rubik/security/guard"

# Issue #991 (payload slice): raw payload trims route through
# LLM::ToolCallId.trim_unicode_whitespace instead of ASCII String#strip,
# which raises Encoding::CompatibilityError/ArgumentError on invalid
# UTF-8. Invalid payloads must land on the existing required/usage/blank
# branches without raising; the optional diagnostics path refuses
# explicitly instead of falling through to the all-files branch.
class TestPayloadTrimIssue991 < Minitest::Test
  # Records register_command calls without wiring a real Shell (same
  # pattern as test_agent_execution_commands.rb).
  class RecordingShell
    attr_reader :commands

    def initialize
      @commands = {}
    end

    def register_command(name, description:, usage: nil, custom: false, audience: nil, **_opts, &handler)
      @commands[name.to_s] = { description: description, usage: usage, custom: custom, audience: audience, handler: handler }
      true
    end
  end

  class FakeLSPManager
    attr_reader :all_snapshots_calls, :hover_calls, :definition_calls, :references_calls

    def initialize
      @all_snapshots_calls = 0
      @hover_calls = []
      @definition_calls = []
      @references_calls = []
    end

    def enabled?
      true
    end

    def sync_buffer_file_if_needed(_path, _buffer_mgr); end

    def all_diagnostic_snapshots
      @all_snapshots_calls += 1
      {}
    end

    def diagnostics_snapshot_for(_path)
      { state: :fresh, diagnostics: [] }
    end

    def hover(path, line, char)
      @hover_calls << [path, line, char]
      { ok: true, result: { "contents" => "hover text" } }
    end

    def definition(path, line, char)
      @definition_calls << [path, line, char]
      { ok: true, result: [] }
    end

    def references(path, line, char)
      @references_calls << [path, line, char]
      { ok: true, result: [] }
    end
  end

  class RecordingSupervisor
    attr_reader :redeploy_calls

    def initialize
      @redeploy_calls = []
    end

    def redeploy(id, prompt:)
      @redeploy_calls << [id, prompt]
      Struct.new(:state).new(:finished)
    end
  end

  class RecordingRouter
    attr_reader :calls

    def initialize
      @calls = []
    end

    def route(**kwargs)
      @calls << kwargs
      {}
    end
  end

  class FakePluginManager
    def registered_plugins
      []
    end

    def aliases
      {}
    end
  end

  class FakePluginStorage
    def discover_plugins
      []
    end
  end

  # Records the lookup keys RunTestsTool asks for and always hands back
  # the same fake adapter (issue #996) — no real runner is synthesized.
  class RecordingAdapterRegistry
    attr_reader :get_keys

    def initialize(adapter)
      @adapter = adapter
      @get_keys = []
    end

    def get(key)
      @get_keys << key
      @adapter
    end

    def register(_key, _adapter); end
  end

  class FakeRunTestsAdapter
    attr_reader :calls

    def initialize
      @calls = []
    end

    def run_tests(root, path: nil, timeout: nil)
      @calls << { root: root, path: path, timeout: timeout }
      { ok: true, duration: 0.1, output: "ok" }
    end
  end

  class FakeRunner
    attr_reader :calls

    def initialize
      @calls = []
    end

    def run(cmd, **_kwargs)
      @calls << cmd
      { ok: true, output: "hi", exit_code: 0 }
    end

    def config
      nil
    end
  end

  def setup
    @root = Dir.mktmpdir("rubik_payload_trim_991")
    @store = Rubik::Storage::Store.new(root: @root, project: "Demo Proj!")
  end

  def teardown
    remove_temp_dir(@root) if @root && File.directory?(@root)
  end

  def invalid_payload
    "x\xFF".dup.force_encoding("UTF-8")
  end

  # --- Symbols tools (required arguments) -----------------------------------

  def test_search_symbols_rejects_invalid_query_without_raising
    res = Rubik::Tools::SearchSymbolsTool.new(nil).execute({ "query" => invalid_payload })

    assert_kind_of Rubik::Tools::ToolOutput, res
    assert res.error?
    assert_includes res, "Query parameter is required."
  end

  def test_other_symbol_tools_reject_invalid_required_arguments_without_raising
    outline = Rubik::Tools::GetOutlineTool.new(nil).execute({ "file_path" => invalid_payload })
    assert_includes outline, "File path is required."

    references = Rubik::Tools::FindReferencesTool.new(nil).execute({ "symbol_name" => invalid_payload })
    assert_includes references, "Symbol name is required."

    symbol = Rubik::Tools::GetSymbolTool.new(nil).execute({ "symbol_name" => invalid_payload })
    assert_includes symbol, "Symbol name is required."
  end

  # --- LSP tools --------------------------------------------------------------

  def test_lsp_diagnostics_rejects_invalid_path_instead_of_all_files
    mgr = FakeLSPManager.new
    res = Rubik::Tools::LSPDiagnosticsTool.new(mgr).execute({ "file_path" => invalid_payload })

    assert_kind_of Rubik::Tools::ToolOutput, res
    assert res.error?
    assert_includes res, "invalid encoding"
    assert_equal 0, mgr.all_snapshots_calls, "invalid path must not fall through to the all-files branch"
  end

  def test_lsp_diagnostics_whitespace_path_still_means_all_files
    mgr = FakeLSPManager.new
    res = Rubik::Tools::LSPDiagnosticsTool.new(mgr).execute({ "file_path" => "  " })

    assert_equal 1, mgr.all_snapshots_calls
    assert_includes res, "No active LSP diagnostics have been published for open workspace documents."
  end

  def test_lsp_hover_rejects_invalid_path_without_raising
    mgr = FakeLSPManager.new
    res = Rubik::Tools::LSPHoverTool.new(mgr).execute({ "file_path" => invalid_payload, "line" => 1, "character" => 1 })

    assert_includes res, "File path is required."
    assert_empty mgr.hover_calls
  end

  def test_lsp_definition_and_references_reject_invalid_path_without_raising
    mgr = FakeLSPManager.new

    definition = Rubik::Tools::LSPDefinitionTool.new(mgr).execute({ "file_path" => invalid_payload, "line" => 1, "character" => 1 })
    assert_includes definition, "File path is required."
    assert_empty mgr.definition_calls

    references = Rubik::Tools::LSPReferencesTool.new(mgr).execute({ "file_path" => invalid_payload, "line" => 1, "character" => 1 })
    assert_includes references, "File path is required."
    assert_empty mgr.references_calls
  end

  # --- Subagent reuse ---------------------------------------------------------

  def test_subagent_reuse_with_invalid_prompt_prints_usage_and_never_redeploys
    out = StringIO.new
    ctx = Struct.new(:out, keyword_init: true).new(out: out)
    sup = RecordingSupervisor.new

    Rubik::REPL::Commands::Subagents.handle_reuse(ctx, sup, "agent-1", [invalid_payload])

    assert_includes out.string, "Usage: !subagents reuse <subagent_id> <new task prompt>"
    assert_empty sup.redeploy_calls
  end

  def test_subagent_reuse_with_valid_prompt_still_redeploys
    out = StringIO.new
    ctx = Struct.new(:out, keyword_init: true).new(out: out)
    sup = RecordingSupervisor.new

    Rubik::REPL::Commands::Subagents.handle_reuse(ctx, sup, "agent-1", ["do", "thing"])

    assert_equal [["agent-1", "do thing"]], sup.redeploy_calls
    assert_includes out.string, "Redeployed 'agent-1'"
  end

  # --- !plan --------------------------------------------------------------------

  def test_plan_with_invalid_task_prints_usage_and_never_routes
    shell = RecordingShell.new
    Rubik::REPL::Commands::AgentExecution.register(shell)
    out = StringIO.new
    router = RecordingRouter.new
    ctx = Struct.new(:out, :router, keyword_init: true).new(out: out, router: router)

    shell.commands["plan"][:handler].call([invalid_payload], ctx)

    assert_includes out.string, Rubik::REPL::Commands::AgentExecution::USAGE_PLAN
    assert_empty router.calls
  end

  # --- Storage tags -------------------------------------------------------------

  def test_storage_put_rejects_invalid_utf8_tag_with_argument_error
    error = assert_raises(ArgumentError) do
      @store.put(type: "memory", title: "t", tags: [invalid_payload])
    end

    assert_includes error.message, "valid UTF-8"
    assert_empty @store.list(type: "memory"), "failed put must not open a row"
  end

  def test_storage_put_preserves_valid_padded_tag_values
    record = @store.put(type: "memory", title: "t", tags: [" a ", ""])
    assert_equal [" a "], @store.get(type: "memory", id: record["id"])["tags"]

    nbsp_only = @store.put(type: "memory", title: "t2", tags: ["\u00A0"])
    assert_equal [], @store.get(type: "memory", id: nbsp_only["id"])["tags"]
  end

  # --- Plugins handler ------------------------------------------------------------

  def test_plugin_handler_with_invalid_string_args_defaults_to_list
    shell = RecordingShell.new
    Rubik::REPL::Commands::Plugins.register(shell)
    out = StringIO.new
    ctx = Struct.new(:out, :plugin_manager, :plugin_storage, :runtime_manager, keyword_init: true)
                .new(out: out, plugin_manager: FakePluginManager.new, plugin_storage: FakePluginStorage.new, runtime_manager: nil)

    shell.commands["plugin"][:handler].call(invalid_payload, ctx)

    assert_includes out.string, "No plugins installed."
  end

  def test_plugin_handler_with_valid_string_args_still_lists
    shell = RecordingShell.new
    Rubik::REPL::Commands::Plugins.register(shell)
    out = StringIO.new
    ctx = Struct.new(:out, :plugin_manager, :plugin_storage, :runtime_manager, keyword_init: true)
                .new(out: out, plugin_manager: FakePluginManager.new, plugin_storage: FakePluginStorage.new, runtime_manager: nil)

    shell.commands["plugin"][:handler].call("list", ctx)

    assert_includes out.string, "No plugins installed."
  end

  # --- !dmesg separate-arg flags ----------------------------------------------------

  def test_dmesg_separate_level_and_subsystem_args_trim_through_leaf
    parse = ->(args) { Rubik::REPL::Commands::Dmesg.parse_args(args) }

    assert_nil parse.call(["-l", "WARN\xFF".dup.force_encoding("UTF-8")])[:level]
    assert_nil parse.call(["-s", invalid_payload])[:subsystem]
    assert_equal "WARN", parse.call(["-l", " WARN "])[:level]
    assert_equal "kernel", parse.call(["--subsystem", " kernel "])[:subsystem]
    assert_nil parse.call(["-l", "\u00A0"])[:level]
    assert_nil parse.call(["-s", "\u00A0"])[:subsystem]
  end

  def test_dmesg_repeated_flag_with_invalid_value_clears_previous_filter
    parse = ->(args) { Rubik::REPL::Commands::Dmesg.parse_args(args) }

    assert_nil parse.call(["-l", "WARN", "-l", invalid_payload])[:level]
    assert_nil parse.call(["-l", "WARN", "-l", "\u00A0"])[:level]
    assert_nil parse.call(["-s", "kernel", "-s", invalid_payload])[:subsystem]
    assert_nil parse.call(["-s", "kernel", "-s", "\u00A0"])[:subsystem]
  end

  # --- RunTestsTool / RunCommandTool (issue #996) -----------------------------

  def test_run_tests_with_invalid_language_defaults_to_ruby_without_raising
    adapter = FakeRunTestsAdapter.new
    registry = RecordingAdapterRegistry.new(adapter)
    tool = Rubik::Tools::RunTestsTool.new(registry, root_dir: @root)

    res = tool.execute({ "language" => invalid_payload })

    assert_equal ["ruby"], registry.get_keys
    assert_includes res, "Test run [PASSED]"
  end

  def test_run_tests_with_invalid_path_passes_nil_path_to_adapter
    adapter = FakeRunTestsAdapter.new
    registry = RecordingAdapterRegistry.new(adapter)
    tool = Rubik::Tools::RunTestsTool.new(registry, root_dir: @root)

    res = tool.execute({ "language" => "ruby", "path" => invalid_payload })

    assert_includes res, "Test run [PASSED]"
    assert_equal 1, adapter.calls.size
    assert_nil adapter.calls.first[:path]
  end

  def test_run_tests_trims_padded_language_and_path
    adapter = FakeRunTestsAdapter.new
    registry = RecordingAdapterRegistry.new(adapter)
    tool = Rubik::Tools::RunTestsTool.new(registry, root_dir: @root)

    tool.execute({ "language" => " ruby ", "path" => " test/x.rb " })
    tool.execute({ "language" => "\u00A0ruby\u00A0" })

    assert_equal ["ruby", "ruby"], registry.get_keys
    assert_equal "test/x.rb", adapter.calls.first[:path]
  end

  def test_run_command_with_invalid_command_hits_required_branch
    runner = FakeRunner.new
    tool = Rubik::Tools::RunCommandTool.new(guard: Rubik::Security::Guard.new, runner: runner)

    res = tool.execute({ "command" => invalid_payload })

    assert_kind_of Rubik::Tools::ToolOutput, res
    assert res.error?
    assert_includes res, "`command` parameter is required"
    assert_empty runner.calls
  end
end
