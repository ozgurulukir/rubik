# frozen_string_literal: true

require_relative "../test_helper"
require_relative "../../dev/tools_doc_parser"

# TOOLS.md drift guard (architecture review 2026-10-01, decision D2; shared
# fence-aware parser issue #1112): the summary table's mechanical cells
# (name / aliases / risk) must equal the tool declarations.
class TestToolsCatalogSync < Minitest::Test
  # Declarations that predate the detail-section drift guard (issue #1112).
  # New tools must add a `#### \`tool\`` section in TOOLS.md rather than
  # extending this allowlist.
  MISSING_DETAIL_SECTIONS = [
    "exec_repl_command", "finish", "git_status", "inspect_runtime", "list_files",
    "lsp_definition", "lsp_hover", "lsp_references", "provide_service",
    "prune_context", "repair_runtime_service", "skill", "unsynthesize",
    "update_goal_ledger"
  ].freeze

  def test_tools_md_table_covers_exactly_the_registered_builtin_tools
    expected = (Rubik::Tools::Catalog.names + Rubik::Tools::Catalog.dynamic_declarations.map(&:name)).sort
    assert_equal expected, rows.keys.sort,
                 "TOOLS.md summary table row set drifted — run `rake tools:doc` to regenerate"
  end

  def test_tools_md_alias_cells_match_the_declared_aliases_for_every_tool
    rows # parse once; failures below carry the fix pointer
    (Rubik::Tools::Catalog.declarations + Rubik::Tools::Catalog.dynamic_declarations).each do |d|
      assert_equal aliases_cell(d), rows[d.name][0],
                   "TOOLS.md alias cell for '#{d.name}' drifted — run `rake tools:doc`"
    end
  end

  def test_tools_md_risk_cells_match_the_declared_risk_for_every_tool
    (Rubik::Tools::Catalog.declarations + Rubik::Tools::Catalog.dynamic_declarations).each do |d|
      assert_equal ":#{d.risk}", rows[d.name][1],
                   "TOOLS.md risk cell for '#{d.name}' drifted — run `rake tools:doc`"
    end
  end

  def test_tools_md_detail_sections_match_declared_param_schemas
    errors = RubikToolsDocParser.validate_detail_sections(detail_sections, catalog: Rubik::Tools::Catalog)
    assert_empty errors, errors.join("\n")
  end

  def test_missing_detail_sections_do_not_grow
    all = (Rubik::Tools::Catalog.names + Rubik::Tools::Catalog.dynamic_declarations.map(&:name)).sort
    missing = (all - detail_sections.keys).sort
    assert_equal MISSING_DETAIL_SECTIONS, missing,
                 "TOOLS.md missing detail sections changed — document new tools in TOOLS.md"
  end

  def test_parser_skips_fenced_blocks_and_rejects_duplicate_headings
    sample = <<~MD
      #### `alpha`
      - `x` *(string, required)*

      ```markdown
      #### `alpha`
      #### `fake_in_fence`
      ```
    MD
    parsed = RubikToolsDocParser.parse_detail_sections(sample)
    assert_equal ["alpha"], parsed.keys

    dup = "#### `alpha`\n\n#### `alpha`\n"
    assert_raises(RubikToolsDocParser::DuplicateHeadingError) do
      RubikToolsDocParser.parse_detail_sections(dup)
    end
  end

  def test_ast_tools_have_detail_sections_and_search_symbols_has_no_kind_param
    sections = detail_sections
    ["search_symbols", "get_outline", "find_references", "get_symbol"].each do |name|
      assert sections.key?(name), "TOOLS.md must have a detail section for '#{name}'"
    end
    search_params = sections.fetch("search_symbols").map { |param_name, _desc| param_name }
    refute_includes search_params, "kind", "search_symbols detail section must not document the stale `kind` param"
  end

  def test_one_of_schema_without_scalar_type_is_supported
    declaration = Rubik::Tools::Catalog["repair_runtime_service"]
    property = declaration.params_schema.dig(:properties, :proposed_command)
    assert property, "repair_runtime_service must declare proposed_command"
    assert_nil property[:type], "proposed_command remains polymorphic (no scalar :type)"
    branch_types = property[:oneOf].filter_map { |branch| branch[:type] || branch["type"] }
    assert_equal ["string", "object", "array"], branch_types
  end

  def test_docs_report_the_actual_builtin_tool_count
    count = Rubik::Tools::Catalog.declarations.size
    architecture = File.read(File.expand_path("../../docs/explanation/architecture.md", __dir__))
    assert_includes architecture, "#{count} built-in tools", "architecture.md domain table count drifted"
    assert_includes architecture, "#{count} Built-in +", "architecture.md assembly diagram count drifted"
    assert_includes tools_md_text, "#{count} yerleşik", "TOOLS.md overview count drifted"
  end

  private

  def tools_md_text
    @tools_md_text ||= File.binread(File.expand_path("../../TOOLS.md", __dir__)).force_encoding("UTF-8")
  end

  def rows
    @rows ||= RubikToolsDocParser.parse_summary_rows(tools_md_text)
  end

  def aliases_cell(declaration)
    RubikToolsDocParser.aliases_cell(declaration)
  end

  def detail_sections
    @detail_sections ||= RubikToolsDocParser.parse_detail_sections(tools_md_text)
  end
end
