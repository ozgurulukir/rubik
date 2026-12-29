# frozen_string_literal: true

require_relative "../test_helper"
require "rubik/buffer/manager"
require "rubik/runtime/context"
require "rubik/tools/builtins/lsp"
require "rubik/tools/registry"

class TestLSPReferencesTool < Minitest::Test
  class FakeLSPManager
    attr_accessor :enabled, :references_response, :last_refs_args, :context

    def initialize(enabled: true, context: nil)
      @enabled = enabled
      @context = context
      @references_response = {
        ok: true,
        result: [
          { "uri" => "file:///app/lib/foo.rb", "range" => { "start" => { "line" => 9, "character" => 2 } } },
          { "uri" => "file:///app/lib/bar.rb", "range" => { "start" => { "line" => 19, "character" => 4 } } }
        ]
      }
      @last_refs_args = nil
    end

    def enabled?
      @enabled
    end

    def sync_buffer_file_if_needed(path, buffer_mgr); end

    def references(path, line, char)
      @last_refs_args = [path, line, char]
      @references_response
    end
  end

  def setup
    @temp_dir = Dir.mktmpdir("rubik_lsp_refs_test")
    @buffer_manager = Rubik::Buffer::Manager.new(root_dir: @temp_dir)
    @manager = FakeLSPManager.new
  end

  def teardown
    FileUtils.remove_entry(@temp_dir) if File.directory?(@temp_dir)
  end

  def test_coeffects_and_archetypes_declaration
    assert_equal [Rubik::Coeffects::LSP_MANAGER], Rubik::Tools::LSPReferencesTool::REQUIRES
    [
      Rubik::Tools::LSPDiagnosticsTool,
      Rubik::Tools::LSPHoverTool,
      Rubik::Tools::LSPDefinitionTool,
      Rubik::Tools::LSPReferencesTool
    ].each do |tool_class|
      assert_equal [Rubik::Coeffects::LSP_MANAGER], tool_class.requires, "#{tool_class} must inherit BaseLSPTool::REQUIRES"
    end
    assert_includes Rubik::Tools::LSPReferencesTool::DECLARATION.archetypes, :research
    refute_includes Rubik::Tools::LSPReferencesTool::DECLARATION.archetypes, :coder
    refute_includes Rubik::Tools::LSPHoverTool::DECLARATION.archetypes, :coder
    refute_includes Rubik::Tools::LSPDefinitionTool::DECLARATION.archetypes, :coder
  end

  def test_requires_ignores_top_level_requires_constant
    had_top_level = Object.const_defined?(:REQUIRES, false)
    previous = Object.const_get(:REQUIRES, false) if had_top_level
    Object.send(:remove_const, :REQUIRES) if had_top_level
    Object.const_set(:REQUIRES, [:unrelated_top_level].freeze)

    plain_tool = Class.new(Rubik::Tools::BaseTool)
    assert_equal [], Rubik::Tools::BaseTool.requires
    assert_equal [], plain_tool.requires
  ensure
    Object.send(:remove_const, :REQUIRES) if Object.const_defined?(:REQUIRES, false)
    Object.const_set(:REQUIRES, previous) if had_top_level
  end

  def test_registry_hides_lsp_tools_when_lsp_manager_absent
    lsp_tools = [
      Rubik::Tools::LSPDiagnosticsTool.new,
      Rubik::Tools::LSPHoverTool.new,
      Rubik::Tools::LSPDefinitionTool.new,
      Rubik::Tools::LSPReferencesTool.new
    ]
    lsp_names = lsp_tools.map(&:name)

    ctx_without_lsp = Rubik::Runtime::Context.new
    hidden_registry = Rubik::Tools::Registry.new(coeffect_ctx: ctx_without_lsp)
    lsp_tools.each { |t| hidden_registry.register(t) }
    hidden_names = hidden_registry.schemas.map { |s| s[:name] || s["name"] }
    lsp_names.each do |name|
      refute_includes hidden_names, name, "#{name} must be hidden when LSP_MANAGER is absent"
    end

    ctx_with_lsp = Rubik::Runtime::Context.new
    ctx_with_lsp.provide(Rubik::Coeffects::LSP_MANAGER, @manager)
    visible_registry = Rubik::Tools::Registry.new(coeffect_ctx: ctx_with_lsp)
    lsp_tools.each { |t| visible_registry.register(t) }
    visible_names = visible_registry.schemas.map { |s| s[:name] || s["name"] }
    lsp_names.each do |name|
      assert_includes visible_names, name, "#{name} must be advertised when LSP_MANAGER is provided"
    end

    plain_registry = Rubik::Tools::Registry.new(coeffect_ctx: nil)
    lsp_tools.each { |t| plain_registry.register(t) }
    plain_names = plain_registry.schemas.map { |s| s[:name] || s["name"] }
    lsp_names.each do |name|
      assert_includes plain_names, name, "plain registry without coeffect_ctx must keep advertising #{name}"
    end
  end

  def test_references_manager_nil_or_disabled
    nil_tool = Rubik::Tools::LSPReferencesTool.new(nil)
    res_nil = nil_tool.execute("file_path" => "lib/app.rb", "line" => 1, "character" => 1)
    assert_includes res_nil, "LSP manager is not connected."

    disabled_manager = FakeLSPManager.new(enabled: false)
    disabled_tool = Rubik::Tools::LSPReferencesTool.new(disabled_manager)
    res_disabled = disabled_tool.execute("file_path" => "lib/app.rb", "line" => 1, "character" => 1)
    assert_includes res_disabled, "LSP is currently disabled"
  end

  def test_references_argument_validation
    tool = Rubik::Tools::LSPReferencesTool.new(@manager)

    res_no_path = tool.execute("file_path" => "", "line" => 1, "character" => 1)
    assert_includes res_no_path, "File path is required."

    res_bad_line = tool.execute("file_path" => "lib/app.rb", "line" => 0, "character" => 1)
    assert_includes res_bad_line, "Line number must be >= 1."
  end

  def test_references_coordinate_conversion
    tool = Rubik::Tools::LSPReferencesTool.new(@manager)

    tool.execute("file_path" => "lib/app.rb", "line" => 10, "character" => 5)
    assert_equal ["lib/app.rb", 9, 4], @manager.last_refs_args

    tool.execute("file_path" => "lib/app.rb", "line" => "3", "col" => "8")
    assert_equal ["lib/app.rb", 2, 7], @manager.last_refs_args
  end

  def test_references_formatting_and_windows_uri_handling
    tool = Rubik::Tools::LSPReferencesTool.new(@manager)

    @manager.references_response = {
      ok: true,
      result: [
        { "uri" => "file:///C:/project/app.rb", "range" => { "start" => { "line" => 14, "character" => 3 } } }
      ]
    }
    output = tool.execute("file_path" => "app.rb", "line" => 1, "character" => 1)
    assert_includes output, "Found 1 reference location(s):"
    refute_includes output, "/C:/project/app.rb", "Leading slash on drive letter must be stripped"
    assert_includes output, "C:/project/app.rb:15:4"
  end

  def test_references_empty_result_and_buffer_tip
    tool = Rubik::Tools::LSPReferencesTool.new(@manager, buffer_manager: @buffer_manager)
    @manager.references_response = { ok: true, result: [] }

    res_clean = tool.execute("file_path" => "lib/app.rb", "line" => 5, "character" => 5)
    assert_includes res_clean, "No references found for symbol at lib/app.rb:5:5"
    refute_includes res_clean, "💡 Tip:"

    @buffer_manager.write("lib/app.rb", "class App; end")
    res_dirty = tool.execute("file_path" => "lib/app.rb", "line" => 5, "character" => 5)
    assert_includes res_dirty, "No references found for symbol at lib/app.rb:5:5"
    assert_includes res_dirty, "💡 Tip: 'lib/app.rb' has unapplied in-memory buffer modifications."
  end
end
