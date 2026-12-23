# frozen_string_literal: true

# Shared TOOLS.md parser and validator used by both `dev/generate_tools_doc.rb`
# and `test/unit/test_tools_catalog_sync.rb` (issue #1112).
module RubikToolsDocParser
  class DuplicateHeadingError < StandardError; end

  TABLE_ROW = /\A\| \*\*`([a-z0-9_]+)`\*\* *\| *(.+?) *\| `:(read|write|execute)` *\| (.*) \|\z/
  DETAIL_HEADING = /\A#### `([a-z0-9_]+)`/
  SECTION_BREAK = /\A\#{2,3} /
  PARAM_BULLET = /\A  - `([a-z0-9_]+)` \*\(([^)]*)\)/
  FENCE_MARKER = /\A\s*(?:```|~~~)/

  module_function

  def aliases_cell(declaration)
    return "—" if declaration.aliases.empty?

    declaration.aliases.map { |a| "`#{a}`" }.join(", ")
  end

  def parse_summary_rows(text)
    rows = {}
    in_fence = false
    text.split("\n").each do |line|
      if line.match?(FENCE_MARKER)
        in_fence = !in_fence
        next
      end
      next if in_fence
      next unless (m = line.match(TABLE_ROW))

      rows[m[1]] = [m[2], ":#{m[3]}"]
    end
    rows
  end

  # Fence-aware parser for hand-written `#### \`tool\`` detail sections.
  # Raises DuplicateHeadingError if the same tool heading appears twice.
  # Only top-level param bullets (exactly two-space indented) are collected;
  # deeper bullets describe nested item fields.
  def parse_detail_sections(text)
    sections = {}
    current = nil
    in_fence = false
    text.split("\n").each do |line|
      if line.match?(FENCE_MARKER)
        in_fence = !in_fence
        next
      end
      next if in_fence

      if (m = line.match(DETAIL_HEADING))
        name = m[1]
        raise DuplicateHeadingError, "Duplicate TOOLS.md detail heading '#### `#{name}`'" if sections.key?(name)

        current = name
        sections[current] = []
      elsif line.match?(SECTION_BREAK)
        current = nil
      elsif current && (m = line.match(PARAM_BULLET))
        sections[current] << [m[1], m[2]]
      end
    end
    sections
  end

  # Validates parsed detail sections against catalog declarations, returning
  # an array of human-readable drift messages (empty when in sync).
  def validate_detail_sections(sections, catalog:)
    errors = []
    sections.each do |name, params|
      declaration = catalog[name] ||
                    catalog.dynamic_declarations.find { |d| d.name == name }
      unless declaration
        errors << "TOOLS.md detail section '#{name}' matches no declaration"
        next
      end

      schema = declaration.params_schema || {}
      properties = schema[:properties] || {}
      required = (schema[:required] || []).map(&:to_s)
      doc_names = params.map { |param_name, _desc| param_name }
      schema_names = properties.keys.map(&:to_s)
      unless doc_names.sort == schema_names.sort
        errors << "TOOLS.md detail section '#{name}' params drifted (doc: #{doc_names.join(', ')}; schema: #{schema_names.join(', ')})"
        next
      end

      params.each do |param_name, desc|
        tokens = desc.split(",").map(&:strip)
        property = properties[param_name.to_sym] || properties[param_name]
        schema_type = property && (property[:type] || property["type"])
        one_of = property && (property[:oneOf] || property["oneOf"])
        if one_of && !schema_type
          branch_types = one_of.filter_map { |branch| branch[:type] || branch["type"] }
          unless branch_types.any? && branch_types.any? { |t| tokens[0].to_s.include?(t) }
            errors << "TOOLS.md detail section '#{name}' param '#{param_name}' type '#{tokens[0]}' drifted from schema oneOf types #{branch_types.inspect}"
          end
        elsif !(schema_type && tokens[0].to_s.start_with?(schema_type))
          errors << "TOOLS.md detail section '#{name}' param '#{param_name}' type '#{tokens[0]}' drifted from schema type '#{schema_type}'"
        end

        expected = required.include?(param_name) ? "required" : "optional"
        errors << "TOOLS.md detail section '#{name}' param '#{param_name}' required flag drifted (doc: '#{tokens[1]}'; schema: '#{expected}')" unless tokens[1] == expected
      end
    end
    errors
  end
end
