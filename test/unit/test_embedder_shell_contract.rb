# frozen_string_literal: true

require_relative "../test_helper"
require "json"
require "open3"
require "rbconfig"

# Issue #1276: UI-agnostic embedder Shell contract for post-apply context sync.
# A non-TTY host may omit #sync_context_and_ast entirely; hosts with services
# use Rubik::ShellSync.sync! without depending on REPL::Shell internals.
class TestEmbedderShellContract < Minitest::Test
  SS = Rubik::ShellSync
  AA = Rubik::Orchestrator::AutoApply

  # The documented minimal embedder facade: no sync callback, no AST/LSP.
  class MinimalShell
    attr_reader :buffer_manager, :config, :runtime_manager, :output

    def initialize(buffer_manager:, config: nil)
      @buffer_manager = buffer_manager
      @config = config
      @runtime_manager = nil
      @output = StringIO.new
    end
  end

  class RecordingContextIndex
    attr_reader :updated

    def initialize
      @updated = []
    end

    def update_file(rel)
      @updated << rel
    end
  end

  class RecordingAstGraph
    attr_reader :indexed, :removed, :cached

    def initialize
      @indexed = []
      @removed = []
      @cached = []
    end

    def index_file(full)
      @indexed << full
    end

    def remove_file(full)
      @removed << full
    end

    def save_to_cache(store)
      @cached << store
    end
  end

  class RecordingLspManager
    attr_reader :synced, :saved, :closed

    def initialize(enabled: true)
      @enabled = enabled
      @synced = []
      @saved = []
      @closed = []
    end

    def enabled?
      @enabled
    end

    def sync_buffer_file(rel, content)
      @synced << [rel, content]
    end

    def did_save_file(rel, content)
      @saved << [rel, content]
    end

    def did_close_file(rel)
      @closed << rel
    end
  end

  class FullShell < MinimalShell
    attr_reader :context_index, :ast_graph, :lsp_manager, :cache_store, :synced

    def initialize(buffer_manager:, context_index:, ast_graph:, lsp_manager:, cache_store: nil)
      super(buffer_manager: buffer_manager)
      @context_index = context_index
      @ast_graph = ast_graph
      @lsp_manager = lsp_manager
      @cache_store = cache_store
      @synced = []
    end

    def sync_context_and_ast(files)
      @synced.concat(files)
      SS.sync!(files, root_dir: @buffer_manager.root_dir, context_index: @context_index,
                      ast_graph: @ast_graph, lsp_manager: @lsp_manager, cache_store: @cache_store)
    end
  end

  def setup
    @temp_dir = Dir.mktmpdir("rubik_embedder_shell_contract")
    @buffer_manager = Rubik::Buffer::Manager.new(root_dir: @temp_dir)
    @context_index = RecordingContextIndex.new
    @ast_graph = RecordingAstGraph.new
    @lsp_manager = RecordingLspManager.new
  end

  def teardown
    remove_temp_dir(@temp_dir)
  end

  def full_shell(cache_store: nil, lsp_manager: @lsp_manager)
    FullShell.new(buffer_manager: @buffer_manager, context_index: @context_index,
                  ast_graph: @ast_graph, lsp_manager: lsp_manager, cache_store: cache_store)
  end

  def stage_file(rel, content)
    File.write(File.join(@temp_dir, rel), content)
    @buffer_manager.read(rel)
    @buffer_manager.write(rel, "buffered #{rel}\n")
  end

  def test_contract_constants_are_frozen
    assert_equal [:sync_context_and_ast], SS::REQUIRED_CALLBACKS
    assert_equal [:context_index, :ast_graph, :lsp_manager, :cache_store], SS::OPTIONAL_SERVICES
    assert_predicate SS::REQUIRED_CALLBACKS, :frozen?
    assert_predicate SS::OPTIONAL_SERVICES, :frozen?
  end

  def test_supported_probes_only_the_required_callback
    refute SS.supported?(nil)
    refute SS.supported?(MinimalShell.new(buffer_manager: @buffer_manager))
    assert SS.supported?(full_shell)
  end

  def test_call_is_a_noop_without_shell_files_or_callback
    minimal = MinimalShell.new(buffer_manager: @buffer_manager)
    shell = full_shell

    assert_nil SS.call(nil, ["a.rb"])
    assert_nil SS.call(minimal, ["a.rb"])
    assert_nil SS.call(shell, nil)
    assert_nil SS.call(shell, [])
    assert_empty shell.synced
    assert_empty @context_index.updated
    assert_empty @ast_graph.indexed
  end

  def test_call_forwards_staged_relative_paths_to_arity_one_callback
    shell = full_shell
    SS.call(shell, ["a.rb", "lib/b.rb"])

    assert_equal ["a.rb", "lib/b.rb"], shell.synced
    assert_equal ["a.rb", "lib/b.rb"], @context_index.updated
  end

  def test_call_returns_the_callback_value
    shell = Object.new
    shell.define_singleton_method(:sync_context_and_ast) { |files| [:synced, files.size] }

    assert_equal [:synced, 2], SS.call(shell, ["a.rb", "b.rb"])
  end

  def test_sync_updates_context_ast_lsp_and_cache_for_existing_file
    content = "class A; end\n"
    File.write(File.join(@temp_dir, "a.rb"), content)

    SS.sync!(["a.rb"], root_dir: @temp_dir, context_index: @context_index,
                       ast_graph: @ast_graph, lsp_manager: @lsp_manager, cache_store: :cache)

    assert_equal ["a.rb"], @context_index.updated
    assert_equal [File.join(@temp_dir, "a.rb")], @ast_graph.indexed
    assert_empty @ast_graph.removed
    assert_equal [["a.rb", content]], @lsp_manager.synced
    assert_equal [["a.rb", content]], @lsp_manager.saved
    assert_empty @lsp_manager.closed
    assert_equal [:cache], @ast_graph.cached
  end

  def test_sync_is_self_contained_when_requiring_only_shell_sync
    content = "class Standalone; end\n"
    File.write(File.join(@temp_dir, "standalone.rb"), content)
    lib_dir = File.expand_path("../../lib", __dir__)
    script = <<~RUBY
      require "json"
      require "rubik/shell_sync"

      calls = { synced: [], saved: [], updated: [] }
      context_index = Object.new
      context_index.define_singleton_method(:update_file) { |rel| calls[:updated] << rel }

      lsp_manager = Object.new
      lsp_manager.define_singleton_method(:enabled?) { true }
      lsp_manager.define_singleton_method(:sync_buffer_file) { |rel, text| calls[:synced] << [rel, text] }
      lsp_manager.define_singleton_method(:did_save_file) { |rel, text| calls[:saved] << [rel, text] }

      Rubik::ShellSync.sync!(["standalone.rb"], root_dir: ARGV.fetch(0),
                                                context_index: context_index, lsp_manager: lsp_manager)
      calls[:rubik_root_loaded] = $LOADED_FEATURES.any? { |path| File.basename(path) == "rubik.rb" }
      puts JSON.generate(calls)
    RUBY

    stdout, stderr, status = Open3.capture3(RbConfig.ruby, "-I#{lib_dir}", "-e", script, @temp_dir)

    assert_predicate status, :success?, "standalone shell_sync subprocess failed: #{stderr}"
    result = JSON.parse(stdout)

    refute result.fetch("rubik_root_loaded"), "rubik.rb must not be loaded by the standalone entrypoint"
    assert_equal ["standalone.rb"], result.fetch("updated")
    assert_equal [["standalone.rb", content]], result.fetch("synced")
    assert_equal [["standalone.rb", content]], result.fetch("saved")
  end

  def test_sync_removes_deleted_file_from_ast_and_closes_lsp
    SS.sync!(["gone.rb"], root_dir: @temp_dir, context_index: @context_index,
                          ast_graph: @ast_graph, lsp_manager: @lsp_manager, cache_store: :cache)

    assert_equal ["gone.rb"], @context_index.updated
    assert_empty @ast_graph.indexed
    assert_equal [File.join(@temp_dir, "gone.rb")], @ast_graph.removed
    assert_empty @lsp_manager.synced
    assert_empty @lsp_manager.saved
    assert_equal ["gone.rb"], @lsp_manager.closed
    assert_equal [:cache], @ast_graph.cached
  end

  def test_sync_skips_lsp_when_disabled
    File.write(File.join(@temp_dir, "a.rb"), "class A; end\n")
    lsp = RecordingLspManager.new(enabled: false)

    SS.sync!(["a.rb", "gone.rb"], root_dir: @temp_dir, context_index: @context_index,
                                  ast_graph: @ast_graph, lsp_manager: lsp)

    assert_equal ["a.rb", "gone.rb"], @context_index.updated
    assert_equal [File.join(@temp_dir, "a.rb")], @ast_graph.indexed
    assert_equal [File.join(@temp_dir, "gone.rb")], @ast_graph.removed
    assert_empty lsp.synced
    assert_empty lsp.saved
    assert_empty lsp.closed
  end

  def test_sync_tolerates_omitted_optional_services
    File.write(File.join(@temp_dir, "a.rb"), "class A; end\n")

    SS.sync!(["a.rb", "gone.rb"], root_dir: @temp_dir, context_index: @context_index)

    assert_equal ["a.rb", "gone.rb"], @context_index.updated
  end

  def test_sync_is_a_noop_for_nil_or_empty_files
    SS.sync!(nil, root_dir: @temp_dir, context_index: @context_index, ast_graph: @ast_graph, cache_store: :cache)
    SS.sync!([], root_dir: @temp_dir, context_index: @context_index, ast_graph: @ast_graph, cache_store: :cache)

    assert_empty @context_index.updated
    assert_empty @ast_graph.cached
  end

  def test_apply_and_sync_succeeds_with_full_shell
    stage_file("a.rb", "original a.rb\n")
    shell = full_shell(cache_store: :cache)

    applied = AA.apply_and_sync(@buffer_manager, shell)

    assert_equal ["a.rb"], applied
    assert_equal "buffered a.rb\n", File.read(File.join(@temp_dir, "a.rb"))
    assert_equal ["a.rb"], shell.synced
    assert_equal ["a.rb"], @context_index.updated
    assert_equal [File.join(@temp_dir, "a.rb")], @ast_graph.indexed
    assert_equal [["a.rb", "buffered a.rb\n"]], @lsp_manager.saved
    assert_equal [:cache], @ast_graph.cached
  end

  def test_apply_and_sync_succeeds_with_minimal_shell
    stage_file("a.rb", "original a.rb\n")
    shell = MinimalShell.new(buffer_manager: @buffer_manager)

    applied = AA.apply_and_sync(@buffer_manager, shell)

    assert_equal ["a.rb"], applied
    assert_equal "buffered a.rb\n", File.read(File.join(@temp_dir, "a.rb"))
  end

  def test_apply_and_sync_still_raises_sync_failed_error_when_callback_raises
    stage_file("a.rb", "original a.rb\n")
    shell = Object.new
    shell.define_singleton_method(:sync_context_and_ast) { |_files| raise "index explosion" }

    err = assert_raises(AA::SyncFailedError) { AA.apply_and_sync(@buffer_manager, shell) }

    assert_includes err.message, "ARE on disk"
    assert_includes err.message, "index explosion"
    assert_equal "buffered a.rb\n", File.read(File.join(@temp_dir, "a.rb"))
  end

  def test_apply_buffer_tool_succeeds_with_minimal_shell
    stage_file("a.rb", "original a.rb\n")
    tool = Rubik::Tools::ApplyBufferTool.new(@buffer_manager, MinimalShell.new(buffer_manager: @buffer_manager))

    res = tool.execute

    assert_includes res, "Successfully applied 1 modified file(s) to disk: a.rb"
    assert_equal "buffered a.rb\n", File.read(File.join(@temp_dir, "a.rb"))
  end

  def test_apply_buffer_tool_partial_failure_tolerates_minimal_shell
    ["a.rb", "b.rb"].each { |f| stage_file(f, "original #{f}\n") }
    tool = Rubik::Tools::ApplyBufferTool.new(@buffer_manager, MinimalShell.new(buffer_manager: @buffer_manager))
    original = Rubik::Platform.method(:atomic_write)
    failing = lambda do |path, content|
      raise Errno::EACCES, "simulated permission loss" if File.basename(path) == "b.rb"

      original.call(path, content)
    end

    res = nil
    Rubik::Platform.stub(:atomic_write, failing) { res = tool.execute }

    assert_predicate res, :error?
    assert_includes res, "Already written to disk (do not re-apply): a.rb"
    refute_includes res, "context/AST sync failed"
    assert_equal "buffered a.rb\n", File.read(File.join(@temp_dir, "a.rb"))
  end

  def test_repl_shell_delegates_sync_to_shell_sync
    File.write(File.join(@temp_dir, "a.rb"), "class A; end\n")
    shell = Rubik::REPL::Shell.allocate
    shell.instance_variable_set(:@buffer_manager, @buffer_manager)
    shell.instance_variable_set(:@context_index, @context_index)
    shell.instance_variable_set(:@ast_graph, @ast_graph)
    shell.instance_variable_set(:@lsp_manager, @lsp_manager)
    shell.instance_variable_set(:@cache_store, :cache)

    shell.sync_context_and_ast(["a.rb"])

    assert_equal ["a.rb"], @context_index.updated
    assert_equal [File.join(@temp_dir, "a.rb")], @ast_graph.indexed
    assert_equal [["a.rb", "class A; end\n"]], @lsp_manager.saved
    assert_equal [:cache], @ast_graph.cached
  end
end
