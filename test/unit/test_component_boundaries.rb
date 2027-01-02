# frozen_string_literal: true

require_relative "../test_helper"
require "tsort"

# Issue #1178: Cross-component require-edge ratchet and kernel/layout boundary guards.
# Keeps component-level coupling frozen so new cross-component dependencies require
# explicit review and an intentional update to ALLOWED_EDGES.
class TestComponentBoundaries < Minitest::Test
  LIB = File.expand_path("../../lib/rubik", __dir__)

  # Frozen cross-component require graph under lib/rubik/**/*.rb.
  # Files directly under lib/rubik/ that do not have a matching component directory
  # are classified as "(core)" and exempt from ALLOWED_EDGES cross-component edge
  # tracking, but are locked to core leaves + `platform` by
  # test_core_leaves_only_require_core_or_platform. The top-level lib/rubik.rb
  # aggregator is excluded by scanning only lib/rubik/**/*.rb.
  ALLOWED_EDGES = {
    # Issue #1375: headless-core implementation is a leaf consumer of the
    # core stack (the contract entrypoint api.rb stays a neutral core leaf;
    # no component requires "api").
    "api" => ["adapter", "ast", "buffer", "config", "context", "event_bus", "kernel",
              "llm", "orchestrator", "platform", "runtime", "sandbox", "security", "tools"],
    "adapter" => ["platform", "runtime", "security"],
    "ast" => ["platform"],
    "benchmark" => ["storage", "tools"],
    "buffer" => ["platform", "security"],
    "cli" => ["ast", "config", "connect"],
    "config" => ["platform"],
    "connect" => ["llm", "platform", "ui"],
    "context" => ["platform"],
    "event_bus" => ["kernel"],
    "kernel" => ["platform"],
    "llm" => ["config", "platform", "text"],
    "lsp" => ["platform", "runtime"],
    "mcp" => ["platform", "runtime", "security", "tools"],
    "orchestrator" => ["buffer", "config", "llm", "platform", "prompt", "storage", "subagent_contract", "text", "tools", "transcript"],
    "plugin" => ["config", "platform", "runtime"],
    "prompt" => ["platform", "text"],
    "repair" => ["llm"],
    "repl" => [
      "buffer", "concurrency", "config", "connect", "event_bus", "llm",
      "orchestrator", "platform", "prompt", "runtime", "sandbox", "security",
      "session", "storage", "subagent_contract", "text", "tools", "ui"
    ],
    "runtime" => ["ast", "platform", "security"],
    "sandbox" => ["platform", "security"],
    "security" => ["ast", "platform"],
    "session" => ["platform", "text"],
    "skills" => ["config", "platform"],
    "storage" => ["concurrency", "platform", "text"],
    "subagent_contract" => ["platform", "text"],
    "text" => ["platform"],
    "tools" => [
      "adapter", "buffer", "kernel", "lsp",
      "platform", "runtime", "security", "storage", "subagent_contract", "text", "transcript"
    ],
    "transcript" => ["storage", "text"],
    "ui" => ["platform", "text"],
    "workspace" => ["platform", "security"]
  }.transform_values(&:freeze).freeze

  RUNTIME_KERNEL_FILES = [
    "context",
    "fiber",
    "manager",
    "fiber_ordering",
    "fiber_retry_gate",
    "manager_disposal",
    "kernel"
  ].freeze

  RUNTIME_KERNEL_ALLOWED_CORE = ["coeffects", "errors", "log", "platform", "uris"].freeze

  CORE_LEAF_ALLOWED_COMPONENTS = ["platform"].freeze

  def test_component_require_edges_are_allowlisted
    discovered = discover_component_edges
    violations = []

    discovered.each do |src_comp, targets|
      allowed = ALLOWED_EDGES.fetch(src_comp, [])
      targets.each do |target_comp, example|
        next if allowed.include?(target_comp)

        violations << "#{src_comp} -> #{target_comp} (e.g. #{example})"
      end
    end

    assert_empty violations,
                 "Unallowlisted cross-component require edges detected. " \
                 "Avoid adding new component coupling, or justify and update ALLOWED_EDGES:\n" \
                 "#{violations.join("\n")}"
  end

  def test_allowed_edges_has_no_stale_entries
    discovered = discover_component_edges
    stale = []

    ALLOWED_EDGES.each do |src_comp, targets|
      if targets.empty?
        stale << "#{src_comp} (empty entry)"
        next
      end

      discovered_targets = discovered.fetch(src_comp, {})
      targets.each do |target_comp|
        next if discovered_targets.key?(target_comp)

        stale << "#{src_comp} -> #{target_comp}"
      end
    end

    assert_empty stale,
                 "Stale entries detected in ALLOWED_EDGES with no matching require edge in lib/rubik. " \
                 "Remove deleted edges from ALLOWED_EDGES in the same PR:\n" \
                 "#{stale.join("\n")}"
  end

  def test_component_graph_is_acyclic
    discovered = discover_component_edges
    cycles = multi_node_sccs(discovered)

    assert_empty cycles,
                 "Component require graph must remain a DAG (acyclic), but cycles were detected:\n" \
                 "#{cycles.map { |scc| format_cycle(scc, discovered) }.join("\n")}"
  end

  def test_runtime_kernel_only_requires_core
    violations = []

    RUNTIME_KERNEL_FILES.each do |name|
      file = File.join(LIB, "runtime", "#{name}.rb")
      assert File.file?(file), "Expected runtime kernel file to exist: #{file}"

      File.readlines(file).each_with_index do |line, idx|
        target_rel = extract_internal_require_rel(file, line)
        next unless target_rel
        next if allowed_runtime_kernel_target?(target_rel)

        violations << "runtime/#{name}.rb:#{idx + 1}: #{line.strip} (resolves to #{target_rel})"
      end
    end

    assert_empty violations,
                 "Runtime kernel files may only require core leaves (#{RUNTIME_KERNEL_ALLOWED_CORE.join(', ')}) " \
                 "or kernel siblings:\n#{violations.join("\n")}"
  end

  def test_core_leaves_only_require_core_or_platform
    violations = []

    Dir.children(LIB).select { |entry| File.file?(File.join(LIB, entry)) && entry.end_with?(".rb") }.each do |base|
      next unless component_for(base) == "(core)"

      file = File.join(LIB, base)

      File.readlines(file).each_with_index do |line, idx|
        next if line.strip.start_with?("#")

        target_rel = extract_internal_require_rel(file, line)
        next unless target_rel

        target_comp = component_for(target_rel)
        next if target_comp == "(core)" || CORE_LEAF_ALLOWED_COMPONENTS.include?(target_comp)

        violations << "#{base}:#{idx + 1}: #{line.strip} (resolves to #{target_rel})"
      end
    end

    assert_empty violations,
                 "Core leaves must remain neutral (docs/explanation/architecture.md:66) and may only " \
                 "require other core leaves or #{CORE_LEAF_ALLOWED_COMPONENTS.join(', ')}:\n" \
                 "#{violations.join("\n")}"
  end

  def test_no_layout_config_get_callers_in_lib
    layout_rel = File.join("storage", "layout.rb")
    violations = []

    Dir.glob(File.join(LIB, "**", "*.rb")).each do |file|
      rel = file.sub("#{LIB}#{File::SEPARATOR}", "")
      next if rel == layout_rel

      File.readlines(file).each_with_index do |line, idx|
        next if line.strip.start_with?("#")

        violations << "#{rel}:#{idx + 1}: #{line.strip}" if line.match?(/\bLayout\.config_get\b/)
      end
    end

    assert_empty violations,
                 "Layout.config_get must not be called outside storage/layout.rb:\n#{violations.join("\n")}"
  end

  private

  def component_dirs
    @component_dirs ||= Dir.children(LIB).select { |entry| File.directory?(File.join(LIB, entry)) }
  end

  def component_for(rel)
    if rel.include?("/")
      rel.split("/").first
    else
      base = File.basename(rel, ".rb")
      component_dirs.include?(base) ? base : "(core)"
    end
  end

  def discover_component_edges
    edges = Hash.new { |h, k| h[k] = {} }

    Dir.glob(File.join(LIB, "**", "*.rb")).each do |file|
      rel = file.sub("#{LIB}#{File::SEPARATOR}", "")
      src_comp = component_for(rel)
      next if src_comp == "(core)"

      File.readlines(file).each_with_index do |line, idx|
        target_rel = extract_internal_require_rel(file, line)
        next unless target_rel

        target_comp = component_for(target_rel)
        next if target_comp == "(core)" || target_comp == src_comp

        edges[src_comp][target_comp] ||= "#{rel}:#{idx + 1}"
      end
    end

    edges
  end

  def extract_internal_require_rel(file, line)
    if (m = line.match(/^\s*require_relative\s+["'](.+?)["']/))
      resolved = File.expand_path(m[1], File.dirname(file))
      return nil unless resolved.start_with?("#{LIB}#{File::SEPARATOR}")

      resolved.sub("#{LIB}#{File::SEPARATOR}", "")
    elsif (m = line.match(/^\s*require\s+["'](.+?)["']/))
      target = m[1]
      return nil unless target.start_with?("rubik/")

      target.sub("rubik/", "")
    end
  end

  def multi_node_sccs(edges)
    nodes = (edges.keys + edges.values.flat_map(&:keys)).uniq.sort
    each_node = ->(&block) { nodes.each(&block) }
    each_child = ->(node, &block) { edges.fetch(node, {}).keys.sort.each(&block) }

    TSort.strongly_connected_components(each_node, each_child)
         .select { |scc| scc.size > 1 }
         .map(&:sort)
  end

  def format_cycle(scc, edges)
    scc_set = scc.to_h { |node| [node, true] }
    chain = find_cycle_chain(scc.first, scc_set, edges)
    return scc.join(" <-> ") unless chain

    chain.join(" -> ")
  end

  def find_cycle_chain(start, scc_set, edges)
    stack = [[start, [start]]]

    until stack.empty?
      node, path = stack.pop
      edges.fetch(node, {}).each_key do |neighbor|
        next unless scc_set[neighbor]
        return path + [neighbor] if neighbor == start
        next if path.include?(neighbor)

        stack << [neighbor, path + [neighbor]]
      end
    end

    nil
  end

  def allowed_runtime_kernel_target?(target_rel)
    normalized = target_rel.sub(/\.rb\z/, "")

    return true if RUNTIME_KERNEL_ALLOWED_CORE.any? do |core|
      normalized == core || normalized.start_with?("#{core}/")
    end

    return true if normalized.start_with?("runtime/") &&
                   RUNTIME_KERNEL_FILES.include?(normalized.sub("runtime/", ""))

    false
  end
end
