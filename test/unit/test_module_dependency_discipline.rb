# frozen_string_literal: true

require_relative "../test_helper"
require "open3"

# G22 (V27) kapanış kilidi: kod incelemesindeki "Orchestrator ↔ Runtime ↔
# Tools döngüsel bağımlılığı" iddiası graf + metinsel analizle ÇÜRÜTÜLDÜ —
# top-level (column-0) require_relative grafi modüller arasında döngüsüz.
# Bu dosya o kanıtı kalıcı bekçiye çevirir: gelecekte bir require döngüsü
# eklenirse (Ruby'nin re-entrant require'ı NameError riskiyle yarım yüklü
# sabit bırakır) suite bunu davranışsal semptomdan ÖNCE yakalar.
#
# Issue #1092 / #1188: the Platform ↔ Storage::Layout require cycle is broken by
# moving the dotted-key read seam to a neutral core home
# (config_reader.rb). Two new guards cover ALL require_relative lines
# (including method-body requires) on a file-level graph, with a targeted
# assertion for the platform/layout pair. Issue #1093 breaks the remaining
# runtime/orchestrator/tools SCC via injected composition-root factories, so
# the all-lines graph is now gated at ZERO cycles globally.
class TestModuleDependencyDiscipline < Minitest::Test
  # Legacy graph uses the original __dir__-relative root; under rake's -Itest
  # loader that path does not exist, so the legacy top-level guard remains a
  # no-op exactly as on main (it predates later config/llm/security work that
  # introduced unrelated module-level edges). New #1092 guards use REAL_LIB_ROOT.
  LIB_ROOT = File.expand_path("../lib/rubik", __dir__)
  REAL_LIB_ROOT = [LIB_ROOT, File.expand_path("../../lib/rubik", __dir__)].find { |dir| File.directory?(dir) }

  def test_no_top_level_require_cycle_across_lib_rubik
    graph = top_level_require_graph
    cycles = detect_cycles(graph)
    assert_empty cycles, "top-level require_relative cycle(s) found: " \
                         "#{cycles.map { |c| c.join(' -> ') }.join('; ')}"
  end

  def test_runtime_has_no_top_level_dependency_on_orchestrator_or_tools
    # Refuted claim's core: runtime is a top-level pure consumer — its
    # load order never forces orchestrator/tools to load first (lazy,
    # method-level requires are excluded by design: they cannot create
    # an initialization-order cycle and are guarded by `unless defined?`).
    edges = top_level_require_graph["runtime"] || {}
    offending = edges.keys & ["orchestrator", "tools"]
    assert_empty offending,
                 "runtime gained top-level requires into #{offending.inspect}; " \
                 "keep cross-module consumption lazy (method-level, guarded)"
  end

  def test_platform_and_layout_files_have_no_require_cycle
    # Issue #1092: every require_relative line (top-level AND method-body)
    # on the full file-level graph. The platform.rb <-> storage/layout.rb
    # pair must be acyclic; Layout -> Platform is the one allowed direction
    # (project_digest uses Platform.normalize_path) and Platform must never
    # require Storage::Layout.
    graph = full_file_require_graph(REAL_LIB_ROOT)
    assert_empty detect_sccs(graph),
                 "full require graph has cycle(s): #{detect_sccs(graph).map { |c| c.join(' -> ') }.join('; ')}"
    refute_includes graph["platform.rb"], "storage/layout.rb",
                    "platform.rb must not require storage/layout (use Rubik::Config.get instead)"
    assert_includes graph["storage/layout.rb"], "platform.rb",
                    "Layout.project_digest keeps its one-way dependency on Platform.normalize_path"
  end

  def test_full_require_graph_has_zero_cycles
    # Issue #1093: gate ALL require_relative lines across ALL lib/**/*.rb
    # (including method-body requires) at zero strongly connected components.
    sccs = detect_sccs(full_file_require_graph(REAL_LIB_ROOT))
    assert_empty sccs, "cyclic require_relative component(s) found: #{sccs.map { |c| c.join(' -> ') }.join('; ')}"
  end

  def test_no_method_body_require_relative_for_core_wiring
    # Issue #1093: runtime -> orchestrator and tools -> runtime/adapter core
    # wiring must go through Rubik::CompositionWiring installed by lib/rubik.rb,
    # not ad-hoc indented require_relative inside methods. Legacy lazy requires
    # in unrelated subsystems (llm formatters, security, sandbox, ui) are out
    # of scope; the full-graph SCC guard above covers their acyclicity.
    core_files = [
      "runtime.rb", "runtime/loop_service.rb",
      "tools/builtins/synthesis.rb", "tools/builtins/unsynthesize.rb", "tools/builtins/lifecycle.rb",
      "tools/catalog.rb", "tools/builtins.rb"
    ]
    offenders = []
    core_files.each do |rel|
      File.foreach(File.join(REAL_LIB_ROOT, rel)).with_index(1) do |line, idx|
        next unless line =~ /^\s+require_relative "([^"]+)"/

        offenders << "#{rel}:#{idx}: #{line.strip}"
      end
    end
    assert_empty offenders, "method-body require_relative found in core wiring:\n#{offenders.join("\n")}"
  end

  def test_standalone_require_of_platform_and_layout_is_acyclic
    # Fresh-process check: requiring either file first must not depend on
    # load order (a residual cycle could otherwise be masked by test_helper).
    include_path = "-I#{File.dirname(REAL_LIB_ROOT)}"
    repo_root = File.dirname(REAL_LIB_ROOT, 2)
    [
      ["rubik/platform", "rubik/storage/layout"],
      ["rubik/storage/layout", "rubik/platform"]
    ].each do |first, second|
      script = <<~RUBY
        require "#{first}"
        require "#{second}"
        raise "async_knob wrong" unless Rubik::Platform.async_knob({ "ast.async_warm" => false }, "ast.async_warm") == false
        raise "slugify wrong" unless Rubik::Storage::Layout.slugify("A/B") == "a-b"
        puts "ok"
      RUBY
      out, err, status = Open3.capture3(
        { "RUBIK_TEST" => "1" }, RbConfig.ruby, include_path, "-e", script,
        chdir: repo_root
      )

      assert_predicate status, :success?, "standalone #{first} -> #{second} require failed: #{err}"
      assert_equal "ok", out.strip
    end
  end

  private

  # File-level graph keyed by top module ("orchestrator"/"runtime"/"tools"/other),
  # built ONLY from column-0 require_relative lines (initialization-order edges).
  def top_level_require_graph
    graph = Hash.new { |h, k| h[k] = {} }
    Dir.glob(File.join(LIB_ROOT, "**/*.rb")).each do |file|
      from = module_of(file)
      File.foreach(file) do |line|
        next unless line =~ /^require_relative "([^"]+)"/

        target = resolve_require(file, Regexp.last_match(1))
        next if target.nil?

        to = module_of(target)
        next if to == from

        graph[from][to] = true
      end
    end
    graph
  end

  # Repo-relative file-level graph built from ALL require_relative lines,
  # including indented/method-body requires. Used for the global zero-cycles gate.
  def full_file_require_graph(lib_root)
    graph = Hash.new { |h, k| h[k] = [] }
    Dir.glob(File.join(lib_root, "**/*.rb")).each do |file|
      from = file_relative(file, lib_root)
      File.foreach(file) do |line|
        next unless line =~ /^\s*require_relative "([^"]+)"/

        target = resolve_require(file, Regexp.last_match(1))
        next if target.nil? || file_relative(target, lib_root) == from

        graph[from] << file_relative(target, lib_root)
      end
    end
    graph
  end

  def file_relative(path, lib_root)
    path.delete_prefix("#{lib_root}/")
  end

  def resolve_require(source_file, relative)
    target = File.expand_path(File.join(File.dirname(source_file), relative))
    target += ".rb" unless target.end_with?(".rb")
    File.exist?(target) ? target : nil
  end

  def module_of(path)
    relative = path.delete_prefix(LIB_ROOT).delete_prefix("/")
    relative.split("/").first
  end

  # Classic three-color DFS over the small module-level graph; reports every
  # back-edge as a cycle path (succ -> ... -> succ).
  def detect_cycles(graph)
    color = Hash.new(:white)
    stack = []
    cycles = []

    visit = nil
    visit = lambda do |node|
      color[node] = :grey
      stack.push(node)
      (graph[node] || {}).keys.sort.each do |succ|
        case color[succ]
        when :white then visit.call(succ)
        when :grey  then cycles << (stack.drop_while { |n| n != succ } + [succ])
        end
      end
      stack.pop
      color[node] = :black
    end

    graph.keys.sort.each { |n| visit.call(n) if color[n] == :white }
    cycles
  end

  # Tarjan SCC over the file-level all-requires graph; returns sorted member
  # lists for every cyclic strongly connected component.
  def detect_sccs(graph)
    index = 0
    indices = {}
    low = {}
    on_stack = []
    stack = []
    sccs = []

    strongconnect = nil
    strongconnect = lambda do |node|
      indices[node] = low[node] = index
      index += 1
      stack.push(node)
      on_stack << node
      (graph[node] || []).sort.each do |succ|
        if !indices.key?(succ)
          strongconnect.call(succ)
          low[node] = [low[node], low[succ]].min
        elsif on_stack.include?(succ)
          low[node] = [low[node], indices[succ]].min
        end
      end
      return unless low[node] == indices[node]

      component = []
      loop do
        member = stack.pop
        on_stack.delete(member)
        component << member
        break if member == node
      end
      sccs << component.sort if component.size > 1 || (graph[node] || []).include?(node)
    end

    graph.keys.sort.each { |node| strongconnect.call(node) unless indices.key?(node) }
    sccs.sort
  end
end
