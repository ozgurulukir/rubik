# frozen_string_literal: true

require_relative "../test_helper"

# TOOLS.md drift guard (architecture review 2026-10-01, decision D2): the
# summary table's mechanical cells (name / aliases / risk) must equal the
# tool declarations. Hand-editing ~32 rows has historically drifted (23 of 32
# alias cells were stale when the Catalog landed); this suite fails `rake
# test:fast`/CI on drift with a pointer at the fix: `rake tools:doc`.
class TestToolsCatalogSync < Minitest::Test
  ROW = /\A\| \*\*`([a-z0-9_]+)`\*\* \| (.+?) \| `:(read|write|execute)` \| /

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
    detail_sections.each do |name, params|
      declaration = Rubik::Tools::Catalog[name] ||
                    Rubik::Tools::Catalog.dynamic_declarations.find { |d| d.name == name }
      assert declaration, "TOOLS.md detail section '#{name}' matches no declaration"
      schema = declaration.params_schema || {}
      properties = schema[:properties] || {}
      required = (schema[:required] || []).map(&:to_s)
      doc_names = params.map { |param_name, _desc| param_name }
      schema_names = properties.keys.map(&:to_s)
      assert_equal schema_names.sort, doc_names.sort,
                   "TOOLS.md detail section '#{name}' param names drifted from the schema — fix the param bullets in TOOLS.md"
      params.each do |param_name, desc|
        tokens = desc.split(",").map(&:strip)
        property = properties[param_name.to_sym] || properties[param_name]
        schema_type = property && (property[:type] || property["type"])
        one_of = property && (property[:oneOf] || property["oneOf"])
        if one_of && !schema_type
          branch_types = one_of.filter_map { |branch| branch[:type] || branch["type"] }
          assert branch_types.any? && branch_types.any? { |t| tokens[0].to_s.include?(t) },
                 "TOOLS.md detail section '#{name}' param '#{param_name}' type '#{tokens[0]}' drifted from schema oneOf types #{branch_types.inspect}"
        else
          assert schema_type && tokens[0].to_s.start_with?(schema_type),
                 "TOOLS.md detail section '#{name}' param '#{param_name}' type '#{tokens[0]}' drifted from schema type '#{schema_type}'"
        end
        expected = required.include?(param_name) ? "required" : "optional"
        assert_equal expected, tokens[1],
                     "TOOLS.md detail section '#{name}' param '#{param_name}' required flag drifted from the schema"
      end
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
    @rows ||= tools_md_text.split("\n").each_with_object({}) do |line, acc|
      next unless (m = line.match(ROW))

      acc[m[1]] = [m[2], ":#{m[3]}"]
    end
  end

  def aliases_cell(declaration)
    return "—" if declaration.aliases.empty?

    declaration.aliases.map { |a| "`#{a}`" }.join(", ")
  end

  # Top-level param bullets are exactly two-space indented (`  - \`name\` *(type, ...)*`);
  # deeper-indented bullets document nested item fields and are not top-level params.
  def detail_sections
    return @detail_sections if @detail_sections

    sections = {}
    current = nil
    tools_md_text.split("\n").each do |line|
      if (m = line.match(/\A#### `([a-z0-9_]+)`/))
        current = m[1]
        sections[current] = []
      elsif line.match?(/\A\#{2,3} /)
        current = nil
      elsif current && (m = line.match(/\A  - `([a-z0-9_]+)` \*\(([^)]*)\)/))
        sections[current] << [m[1], m[2]]
      end
    end
    @detail_sections = sections
  end
end
