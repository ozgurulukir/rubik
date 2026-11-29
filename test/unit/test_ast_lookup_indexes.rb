# frozen_string_literal: true

require_relative "../test_helper"

# Issue #717: Graph path/leaf lookups must be indexed rather than O(N) scans.
class TestASTLookupIndexes < Minitest::Test
  def setup
    @temp_dir = Dir.mktmpdir("rubik_ast_lookup_indexes_")
    @graph = Rubik::AST::Graph.new
  end

  def teardown
    remove_temp_dir(@temp_dir) if @temp_dir && File.exist?(@temp_dir)
  end

  # ── path index ────────────────────────────────────────────────────────

  def test_absolute_and_relative_spellings_resolve_to_the_same_file
    file = write_file("aliased.rb", "def aliased_fn; end\n")
    @graph.index_file(file)

    alias_path = File.join(@temp_dir, "sub", "..", "aliased.rb")
    assert @graph.indexed?(alias_path)
    assert_equal :ok, @graph.extraction_status(alias_path)
    assert_includes @graph.outline_for(alias_path), "aliased_fn"
    assert_equal 1, @graph.symbol_candidates("aliased_fn").length

    Dir.chdir(@temp_dir) do
      assert @graph.indexed?("aliased.rb")
      assert_equal :ok, @graph.extraction_status("aliased.rb")
    end

    @graph.remove_file(alias_path)
    refute @graph.indexed?(file)
    assert_nil @graph.extraction_status(file)
    assert_empty @graph.symbol_candidates("aliased_fn")
  end

  def test_directly_populated_maps_still_answer_membership_and_status
    path = File.join(@temp_dir, "legacy.rb")
    @graph.instance_variable_get(:@file_symbols)[path] = []
    @graph.instance_variable_get(:@extraction_status)[path] = :error

    assert @graph.indexed?(path), "a directly-populated map must still be visible"
    assert_equal :error, @graph.extraction_status(path)
  end

  def test_symlinked_spelling_resolves_through_the_real_path
    file = write_file("real.rb", "def real_fn; end\n")
    link = File.join(@temp_dir, "link.rb")
    begin
      File.symlink(file, link)
    rescue NotImplementedError, SystemCallError
      skip "symlinks unavailable on this platform"
    end

    @graph.index_file(file)
    assert @graph.indexed?(link)
    assert_equal :ok, @graph.extraction_status(link)
    assert_includes @graph.outline_for(link), "real_fn"
  end

  def test_misses_are_constant_work_and_do_not_insert_file_symbols_entries
    @graph.index_file("kept.rb", "def kept; end\n")
    absent = File.join(@temp_dir, "absent.rb")

    assert_nil @graph.extraction_status(absent)
    assert_equal "No symbols found in '#{absent}'.", @graph.outline_for(absent)
    @graph.remove_file(absent)

    refute @graph.file_symbols.key?(absent)
    assert_equal ["kept.rb"], @graph.file_symbols.keys
  end

  def test_miss_lookup_does_not_expand_every_indexed_key
    30.times { |i| @graph.index_file("file_#{i}.rb", "def fn_#{i}; end\n") }

    calls = 0
    original = File.method(:expand_path)
    counter = lambda do |*args, **kwargs|
      calls += 1
      original.call(*args, **kwargs)
    end

    File.stub(:expand_path, counter) { @graph.extraction_status("absent.rb") }

    assert_operator calls, :<, 10,
                    "a miss must normalise only the query, not every stored key (got #{calls} expansions)"
  end

  # ── leaf index ────────────────────────────────────────────────────────

  def test_leaf_candidates_match_the_full_scan_predicate
    write_file("alpha.rb", "class Alpha\n  def render; end\n  def helper; render; end\nend\n")
    write_file("beta.rb", "class Beta\n  def render; end\n  def render_window; end\nend\n")
    write_file("top.rb", "def render; end\ndef prerender; end\ndef renderer; end\n")
    @graph.index_file(File.join(@temp_dir, "alpha.rb"))
    @graph.index_file(File.join(@temp_dir, "beta.rb"))
    @graph.index_file(File.join(@temp_dir, "top.rb"))

    ["render", "Render", "renderer", "prerender", "window"].each do |query|
      assert_equal reference_candidates(query), @graph.symbol_candidates(query), "query #{query.inspect}"
    end
  end

  def test_qualified_query_with_separators_only_returns_the_scoped_symbol
    write_file("scoped.rb", <<~RUBY)
      class Alpha
        def render; end
      end
      class Beta
        def render; end
      end
    RUBY
    @graph.index_file(File.join(@temp_dir, "scoped.rb"))

    alpha_key = @graph.symbol_candidates("Alpha#render")
    beta_key = @graph.symbol_candidates("Beta#render")
    assert_equal 1, alpha_key.length
    assert_equal 1, beta_key.length
    refute_equal alpha_key, beta_key

    assert_equal alpha_key, @graph.symbol_candidates("ALPHA#RENDER")
    assert_includes alpha_key.first, "Alpha#render"
  end

  def test_bare_collision_still_raises_with_the_full_sorted_candidate_set
    write_file("one.rb", "def render; end\n")
    write_file("two.rb", "def render; end\n")
    @graph.index_file(File.join(@temp_dir, "one.rb"))
    @graph.index_file(File.join(@temp_dir, "two.rb"))

    candidates = @graph.symbol_candidates("render")
    assert_equal 2, candidates.length
    assert_equal candidates.sort, candidates

    error = assert_raises(Rubik::AST::Graph::AmbiguousSymbolError) { @graph.callers_of("render") }
    assert_equal candidates, error.candidates
  end

  def test_search_symbols_keeps_pinned_ranked_order_from_the_leaf_index
    write_file("first.rb", "def renderer; end\ndef prerender; end\ndef render; end\n")
    write_file("second.rb", "def render_window; end\n")
    @graph.index_file(File.join(@temp_dir, "first.rb"))
    @graph.index_file(File.join(@temp_dir, "second.rb"))

    assert_equal ["render", "renderer", "render_window", "prerender"],
                 @graph.search_symbols("render").map(&:name)
    assert_equal 4, @graph.search_symbols("r").length
  end

  # ── stale-index regressions ───────────────────────────────────────────

  def test_remove_only_drops_the_removed_files_leaf_candidates
    a = write_file("a.rb", "def process; end\n")
    b = write_file("b.rb", "def process; end\n")
    @graph.index_file(a)
    @graph.index_file(b)
    assert_equal 2, @graph.symbol_candidates("process").length
    assert_equal 2, @graph.search_symbols("process").length

    @graph.remove_file(a)
    remaining = @graph.symbol_candidates("process")
    assert_equal 1, remaining.length
    assert_includes remaining.first, "b.rb"
    assert_equal ["process"], @graph.search_symbols("process").map(&:name)
    assert_includes @graph.search_symbols("process").first.file, "b.rb"
  end

  def test_remove_missing_leaves_state_unchanged
    a = write_file("a.rb", "def alpha_fn; end\n")
    @graph.index_file(a)
    before_paths = @graph.indexed_paths
    before_candidates = @graph.symbol_candidates("alpha_fn")
    before_search = @graph.search_symbols("alpha").map(&:name)

    @graph.remove_file(File.join(@temp_dir, "never_indexed.rb"))

    assert_equal before_paths, @graph.indexed_paths
    assert_equal before_candidates, @graph.symbol_candidates("alpha_fn")
    assert_equal before_search, @graph.search_symbols("alpha").map(&:name)
  end

  def test_clear_empties_path_leaf_and_sorted_lookups
    @graph.index_file(write_file("clear.rb", "def clear_fn; end\n"))

    @graph.clear

    refute @graph.indexed?(File.join(@temp_dir, "clear.rb"))
    assert_empty @graph.indexed_paths
    assert_empty @graph.symbol_candidates("clear_fn")
    assert_empty @graph.search_symbols("clear")
    assert_nil @graph.extraction_status(File.join(@temp_dir, "clear.rb"))
  end

  def test_reindexing_after_removal_restores_the_lookups
    file = write_file("cycle.rb", "def cycle_fn; end\n")
    @graph.index_file(file)
    @graph.remove_file(file)
    assert_empty @graph.symbol_candidates("cycle_fn")

    @graph.index_file(file)
    assert @graph.indexed?(file)
    assert_equal 1, @graph.symbol_candidates("cycle_fn").length
    assert_equal ["cycle_fn"], @graph.search_symbols("cycle").map(&:name)
  end

  def test_sorted_search_cache_tracks_each_mutation
    a = write_file("cache_a.rb", "def cache_render; end\n")
    b = write_file("cache_b.rb", "def cache_render_two; end\n")
    @graph.index_file(a)
    assert_equal ["cache_render"], @graph.search_symbols("cache").map(&:name)

    @graph.index_file(b)
    assert_equal ["cache_render", "cache_render_two"], @graph.search_symbols("cache").map(&:name)
    assert_equal ["cache_render", "cache_render_two"], @graph.search_symbols("cache").map(&:name)

    @graph.remove_file(a)
    assert_equal ["cache_render_two"], @graph.search_symbols("cache").map(&:name)
  end

  # ── cache reload + cheap path snapshot ────────────────────────────────

  def test_cache_reload_registers_canonical_and_alternate_paths
    root = Dir.mktmpdir("rubik_ast_lookup_cache_")
    home = Dir.mktmpdir("rubik_ast_lookup_home_")
    FileUtils.mkdir_p(File.join(root, ".rubik"))
    store = Rubik::AST::CacheStore.new(root_dir: root, home_dir: home)
    file = File.join(root, "src", "service.rb")
    FileUtils.mkdir_p(File.dirname(file))
    File.write(file, "def service_fn; end\n")

    @graph.index_file(file)
    assert @graph.save_to_cache(store)

    fresh = Rubik::AST::Graph.new
    assert_equal 1, fresh.load_from_cache(store)

    alternate = File.join(root, "src", "..", "src", "service.rb")
    assert fresh.indexed?(file)
    assert fresh.indexed?(alternate)
    assert_equal :ok, fresh.extraction_status(alternate)
    assert_includes fresh.outline_for(alternate), "service_fn"
    assert_equal 1, fresh.symbol_candidates("service_fn").length
    assert_equal ["service_fn"], fresh.search_symbols("service").map(&:name)
  ensure
    remove_temp_dir(root) if root && File.exist?(root)
    remove_temp_dir(home) if home && File.exist?(home)
  end

  def test_indexed_paths_matches_file_symbols_keys_without_exposing_symbol_arrays
    a = write_file("paths_a.rb", "def paths_a; end\n")
    @graph.index_file(a)

    paths = @graph.indexed_paths
    assert_equal @graph.file_symbols.keys.sort, paths.sort
    assert_same paths.first, @graph.file_symbols.keys.first,
                "indexed_paths must expose the stored key objects, not copies"

    paths.clear
    assert_equal 1, @graph.indexed_paths.length
    assert_equal 1, @graph.file_symbols.keys.length
  end

  private

  def write_file(name, content)
    path = File.join(@temp_dir, name)
    File.write(path, content)
    path
  end

  # Independent re-implementation of the pre-index candidate predicate.
  def reference_candidates(query)
    pairs = @graph.symbols.qualified_symbols.to_a
    folded = query.downcase
    pairs.select do |_key, symbol|
      name = symbol.name.to_s
      leaf = name.split(/[#.:]/).last.to_s
      name.downcase == folded || leaf.downcase == folded ||
        name.downcase.end_with?("##{folded}", ".#{folded}", "::#{folded}")
    end.sort_by(&:first).uniq(&:first).map(&:first)
  end
end
