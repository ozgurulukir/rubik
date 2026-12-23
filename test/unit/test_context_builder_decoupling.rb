# frozen_string_literal: true

require_relative "../test_helper"

# Tests for PR-F: ContextBuilder decoupled from REPL::Shell.
# The builders accept ONLY a `services:` view (a frozen Prompt::Services,
# lib/rubik/prompt/services.rb). Shell integration happens exactly once,
# in Services.from_shell at the composition boundary — the builders never
# see a shell.
class TestContextBuilderDecoupling < Minitest::Test
  # ---------- Explicit services views ----------

  def test_services_view_carries_config_and_commands
    services = Rubik::Prompt::Services.new(
      config: { "buffer.auto_apply" => "auto" },
      commands: { "list" => { description: "List things", custom: true } }
    )

    prompt = Rubik::Prompt::ContextBuilder.build_system_prompt(
      mode: :default, tool_schemas: [], services: services
    )
    assert_kind_of String, prompt
    assert_includes prompt, "auto"
    assert_includes prompt, "list"
  end

  def test_view_with_only_config_uses_auto_apply_from_config
    services = Rubik::Prompt::Services.new(config: { "buffer.auto_apply" => "auto" })
    prompt = Rubik::Prompt::ContextBuilder.build_system_prompt(mode: :default, services: services)
    assert_includes prompt, "auto"
  end

  def test_view_with_only_commands_renders_them
    services = Rubik::Prompt::Services.new(
      commands: { "deploy" => { description: "Deploy to prod", custom: true } }
    )
    prompt = Rubik::Prompt::ContextBuilder.build_system_prompt(mode: :default, services: services)
    assert_includes prompt, "deploy"
  end

  def test_prompt_renders_with_no_services_at_all
    services = Rubik::Prompt::Services.new
    prompt = Rubik::Prompt::ContextBuilder.build_system_prompt(mode: :default, services: services)
    assert_kind_of String, prompt
    # Default auto_apply is "manual"
    assert_includes prompt, "manual"
  end

  # ---------- Services.from_shell: the single shell-aware path ----------

  def test_from_shell_collects_public_readers
    shell = Object.new
    config = { "buffer.auto_apply" => "manual" }
    commands = { "test_cmd" => { description: "Run tests", custom: true } }
    shell.define_singleton_method(:config) { config }
    shell.define_singleton_method(:commands) { commands }

    services = Rubik::Prompt::Services.from_shell(shell)
    prompt = Rubik::Prompt::ContextBuilder.build_system_prompt(mode: :default, services: services)
    assert_includes prompt, "test_cmd"
  end

  def test_from_shell_with_only_config_reader
    shell = Object.new
    shell.define_singleton_method(:config) { { "buffer.auto_apply" => "auto" } }
    # No commands reader

    services = Rubik::Prompt::Services.from_shell(shell)
    prompt = Rubik::Prompt::ContextBuilder.build_system_prompt(mode: :default, services: services)
    assert_includes prompt, "auto"
  end

  def test_from_shell_overrides_beat_shell_readers
    shell = Object.new
    shell.define_singleton_method(:config) { { "buffer.auto_apply" => "manual" } }
    shell.define_singleton_method(:commands) { {} }

    services = Rubik::Prompt::Services.from_shell(
      shell,
      config: { "buffer.auto_apply" => "auto" }
    )
    prompt = Rubik::Prompt::ContextBuilder.build_system_prompt(mode: :default, services: services)
    assert_includes prompt, "auto", "the override must win over the shell reader"
  end

  # ---------- lsp_manager: public readers are the only shell path ----------
  # (Prompt policy seam Phase 3: the historical @lsp_manager /
  # @subagent_supervisor ivar reach-ins are gone. A reader-less duck type
  # now degrades to an omitted section — same nil-tolerance as an
  # unsatisfied slot, instead of reaching into another object's state.)

  # A minimal LSP stub. The real Rubik::LSP::* has #enabled? and friends;
  # we only need methods the ContextBuilder calls.
  def fake_lsp_manager(enabled: true)
    Class.new do
      define_method(:enabled?) { enabled }
      define_method(:running?) { enabled }
      define_method(:servers) { [] }
      define_method(:status_summary) { { servers: {}, running_count: 0, total_diagnostics: 0 } }
      define_method(:all_diagnostics) { {} }
    end.new
  end

  def lsp_shell(lsp)
    shell = Object.new
    shell.define_singleton_method(:config) { {} }
    shell.define_singleton_method(:commands) { {} }
    shell.define_singleton_method(:lsp_manager) { lsp }
    shell
  end

  def test_from_shell_reader_supplies_lsp_section
    services = Rubik::Prompt::Services.from_shell(lsp_shell(fake_lsp_manager(enabled: true)))
    prompt = Rubik::Prompt::ContextBuilder.build_system_prompt(mode: :default, services: services)
    assert_includes prompt, "<lsp_status"
  end

  def test_from_shell_override_wins_over_shell_reader
    services = Rubik::Prompt::Services.from_shell(
      lsp_shell(fake_lsp_manager(enabled: false)),
      lsp_manager: fake_lsp_manager(enabled: true)
    )
    prompt = Rubik::Prompt::ContextBuilder.build_system_prompt(mode: :default, services: services)
    assert_includes prompt, "<lsp_status", "the override manager must win over the shell reader"
  end

  # ---------- ast_graph: shell reader, override, and <ast_status> ----------

  def test_from_shell_collects_ast_graph_from_shell_reader
    graph = Rubik::AST::Graph.new
    shell = Object.new
    shell.define_singleton_method(:config) { {} }
    shell.define_singleton_method(:commands) { {} }
    shell.define_singleton_method(:ast_graph) { graph }

    services = Rubik::Prompt::Services.from_shell(shell)
    assert_same graph, services.ast_graph
    prompt = Rubik::Prompt::ContextBuilder.build_system_context(services: services)
    assert_includes prompt, "<ast_status"
  end

  def test_from_shell_ast_graph_override_beats_shell_reader
    shell_graph = Rubik::AST::Graph.new
    override_graph = Rubik::AST::Graph.new
    shell = Object.new
    shell.define_singleton_method(:config) { {} }
    shell.define_singleton_method(:commands) { {} }
    shell.define_singleton_method(:ast_graph) { shell_graph }

    services = Rubik::Prompt::Services.from_shell(shell, ast_graph: override_graph)
    assert_same override_graph, services.ast_graph, "the override graph must win over the shell reader"
  end

  def test_build_system_context_renders_warming_ast_status_from_real_graph
    require "tmpdir"
    temp_dir = Dir.mktmpdir("rubik_ast_status_test_")
    begin
      path = File.join(temp_dir, "calculator.rb")
      File.binwrite(path, "class Calculator\n  def total\n    42\n  end\nend\n")
      graph = Rubik::AST::Graph.new
      graph.index_file(path)
      generation = graph.begin_warmup(total: 5)
      graph.update_warmup(generation, indexed: 2, total: 5)

      services = Rubik::Prompt::Services.new(ast_graph: graph, root_dir: temp_dir)
      prompt = Rubik::Prompt::ContextBuilder.build_system_context(services: services)
      assert_includes prompt, "<ast_status state=\"warming\""
      assert_includes prompt, "indexed=\"2\""
      assert_includes prompt, "total=\"5\""
      symbols_attr = prompt[/<ast_status[^>]*symbols="(\d+)"/, 1]
      refute_nil symbols_attr, "ast_status must carry a symbols count"
      assert_operator symbols_attr.to_i, :>=, 1
    ensure
      remove_temp_dir(temp_dir) if temp_dir && File.exist?(temp_dir)
    end
  end

  def test_services_without_ast_graph_render_no_ast_status
    services = Rubik::Prompt::Services.new
    prompt = Rubik::Prompt::ContextBuilder.build_system_context(services: services)
    refute_includes prompt, "<ast_status"
  end

  def test_ast_status_drops_negative_and_float_counts
    graph = Object.new
    graph.define_singleton_method(:symbols) { [:a] }
    graph.define_singleton_method(:warmup_status) { { state: :warming, indexed: -3, total: 2.5 } }

    services = Rubik::Prompt::Services.new(ast_graph: graph)
    prompt = Rubik::Prompt::ContextBuilder.build_system_context(services: services)
    assert_includes prompt, "<ast_status state=\"warming\" symbols=\"1\""
    refute_includes prompt, "indexed="
    refute_includes prompt, "total="

    weird_symbols = Object.new
    weird_symbols.define_singleton_method(:size) { -3 }
    graph.define_singleton_method(:symbols) { weird_symbols }
    prompt = Rubik::Prompt::ContextBuilder.build_system_context(services: services)
    assert_includes prompt, "symbols=\"0\""
  end

  def test_reader_less_shell_degrades_to_omitted_lsp_section
    shell = Object.new
    shell.define_singleton_method(:config) { {} }
    shell.define_singleton_method(:commands) { {} }
    # An ivar WITHOUT a reader is deliberately invisible to the prompt
    # layer — no reach-ins, ever again.
    shell.instance_variable_set(:@lsp_manager, fake_lsp_manager(enabled: true))

    services = Rubik::Prompt::Services.from_shell(shell)
    prompt = Rubik::Prompt::ContextBuilder.build_system_prompt(mode: :default, services: services)
    refute_includes prompt, "<lsp_status"
    refute_includes prompt, "<lsp_diagnostics"
  end
end
