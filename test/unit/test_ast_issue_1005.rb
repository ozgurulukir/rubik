# frozen_string_literal: true

require_relative "../test_helper"

class TestASTIssue1005 < Minitest::Test
  def setup
    @temp_root = Dir.mktmpdir("rubik_issue_1005_root")
    @temp_home = Dir.mktmpdir("rubik_issue_1005_home")
    @store = Rubik::AST::CacheStore.new(root_dir: @temp_root, home_dir: @temp_home)
  end

  def teardown
    remove_temp_dir(@temp_root)
    remove_temp_dir(@temp_home)
  end

  # 1 — a Tree-Sitter result that never acquired a parser must never be :ok.

  def test_unavailable_treesitter_result_is_not_relabeled_ok
    ts = Rubik::AST::ExtractionResult.new(symbols: [], status: :unavailable, source: :fallback, detail: "no parser")

    Rubik::AST::TreeSitterExtractor.stub(:available?, true) do
      Rubik::AST::TreeSitterExtractor.stub(:supports?, true) do
        Rubik::AST::TreeSitterExtractor.stub(:extract_result, ts) do
          result = Rubik::AST::Extractor.extract_result("mod.py", "def f(): pass\n")
          refute_equal :ok, result.status
          assert_equal :unavailable, result.status
        end
      end
    end
  end

  def test_failed_parser_acquisition_never_yields_ok_in_extractor
    skip "tree-sitter unavailable" unless Rubik::AST::TreeSitterExtractor.available?

    Rubik::AST::TreeSitterExtractor.clear_parsers!
    begin
      fake_pack = Object.new
      fake_pack.define_singleton_method(:parser) do |_lang|
        raise TreeSitterLanguagePack::DownloadError, "offline"
      end
      TreeSitterLanguagePack.stub(:pack_with_config, ->(_config) { fake_pack }) do
        result = Rubik::AST::Extractor.extract_result("a.py", "def a(): pass\n")
        assert_equal :unavailable, result.status
        assert_equal :fallback, result.source
      end
    ensure
      Rubik::AST::TreeSitterExtractor.clear_parsers!
    end
  end

  # 2 — invalid UTF-8 in @file must not break cache serialization.

  def test_symbol_scrubs_invalid_utf8_file_before_json_generation
    bad_path = "/tmp/bad_\xE9.rb".dup.force_encoding("UTF-8")
    refute bad_path.valid_encoding?

    sym = Rubik::AST::Symbol.new(name: "foo", kind: :function, file: bad_path, line_start: 1, line_end: 1)

    assert sym.file.valid_encoding?
    assert_equal "foo", JSON.parse(JSON.generate(sym.to_h(include_body: false)))["name"]
  end

  def test_cache_save_accepts_symbol_with_invalid_encoding_path
    bad_path = "/tmp/bad_\xE9.rb".dup.force_encoding("UTF-8")

    sym = Rubik::AST::Symbol.from_h({ "name" => "foo", "kind" => "function", "file" => bad_path, "line_start" => 1, "line_end" => 1 })

    # Save cannot stat a nonexistent path, so prove serialization directly at
    # the exact boundary that previously raised JSON::GeneratorError.
    data = { "files" => { "bad.rb" => { "symbols" => [sym.to_h(include_body: false)] } } }
    assert JSON.generate(data)
  end

  # 3 — cache confinement must resolve symlinks on both sides.

  def test_confined_path_rejects_symlink_escape
    skip "symlinks unavailable" unless File.respond_to?(:symlink)

    outside_dir = Dir.mktmpdir("rubik_issue_1005_outside")
    begin
      link_path = File.join(@temp_root, "escape")
      File.symlink(outside_dir, link_path)
      assert_nil @store.send(:confined_path, File.join("escape", "secret.rb"))
    ensure
      remove_temp_dir(outside_dir)
    end
  end

  def test_confined_path_accepts_normal_path
    full = File.join(@temp_root, "normal.rb")
    assert_equal full, @store.send(:confined_path, "normal.rb")
  end

  # 4 — a transient parser acquisition failure must be retryable.

  def test_parser_acquisition_retries_after_transient_failure
    skip "tree-sitter unavailable" unless Rubik::AST::TreeSitterExtractor.available?

    Rubik::AST::TreeSitterExtractor.clear_parsers!
    begin
      calls = 0
      fake_pack = Object.new
      fake_pack.define_singleton_method(:parser) do |_lang|
        calls += 1
        raise TreeSitterLanguagePack::DownloadError, "offline" if calls == 1

        Object.new.tap { |parser| parser.define_singleton_method(:parse) { |_code| nil } }
      end
      TreeSitterLanguagePack.stub(:pack_with_config, ->(_config) { fake_pack }) do
        first = Rubik::AST::TreeSitterExtractor.extract_result("a.py", "def a(): pass\n")
        assert_equal :unavailable, first.status

        # Production retry happens at the batch boundary (index_service /
        # warmup), not on every extraction — otherwise a failed acquisition
        # would be retried twice within one batch.
        Rubik::AST::TreeSitterExtractor.retry_failed_parsers!
        second = Rubik::AST::TreeSitterExtractor.extract_result("a.py", "def a(): pass\n")
        assert_equal :failed, second.status, "the retried parser must actually be used"
        assert_operator calls, :>=, 2
      end
    ensure
      Rubik::AST::TreeSitterExtractor.clear_parsers!
    end
  end

  # 5 — stale parses must not overwrite fresher graph entries.

  def test_stale_parse_does_not_overwrite_concurrent_file_update
    graph = Rubik::AST::Graph.new
    file_path = File.join(@temp_root, "race.rb")
    File.write(file_path, "def fresh; end\n")
    fresh = Rubik::AST::Symbol.new(name: "fresh", kind: :function, file: file_path, line_start: 1, line_end: 1)
    fresh_result = Rubik::AST::ExtractionResult.new(symbols: [fresh], status: :ok, source: :ruby)
    stale = Rubik::AST::ExtractionResult.new(symbols: [], status: :ok, source: :fallback)

    # Install a fresh entry, then let a concurrent writer bump the version
    # while the stale parse is in flight. index_file's version guard must
    # discard that stale result rather than merging it. Stub the lock's
    # synchronize to inject the interleaving deterministically.
    graph.send(:_merge_extraction_result_unlocked, file_path, fresh_result)
    versions = graph.instance_variable_get(:@file_versions)
    versions[file_path] = (versions[file_path] || 0) + 1

    stubbed_mutex = Object.new
    calls = 0
    stubbed_mutex.define_singleton_method(:synchronize) do |&block|
      calls += 1
      versions[file_path] += 1 unless calls == 1
      block.call
    end
    graph.instance_variable_set(:@mutex, stubbed_mutex)

    Rubik::AST::Extractor.stub(:extract_result, ->(*) { stale }) do
      graph.index_file(file_path)
    end

    assert_equal :ok, graph.extraction_status(file_path)
    refute_empty graph.file_symbols[file_path], "a stale empty parse must not evict a fresher entry"
  end

  # 6 — one shared file body across symbols (no per-symbol reread).

  def test_large_file_body_reads_share_one_source_read
    skip "prism unavailable" unless Rubik::AST::RubyExtractor::PRISM_AVAILABLE

    lines = ["# frozen_string_literal: true"] + Array.new(400) { |i| "def sym_#{i}; #{i}; end" }
    code = "#{lines.join("\n")}\n"
    file_path = File.join(@temp_root, "large.rb")
    File.write(file_path, code)

    reads = 0
    original_read = File.method(:readlines)
    counting_read = lambda do |path, *args|
      reads += 1 if path.to_s == file_path
      original_read.call(path, *args)
    end

    symbols = nil
    File.stub(:readlines, counting_read) do
      symbols = Rubik::AST::Extractor.extract(file_path)
    end
    assert_operator symbols.size, :>=, 400

    # Consume every body with the on-disk fallback disabled: extraction must
    # have precomputed bodies, so no additional File.readlines call is needed.
    File.stub(:readlines, counting_read) do
      symbols.each(&:body)
    end
    assert_operator reads, :<=, 2, "body reads must be shared, not one per symbol"
  end

  # 7 — load_from_cache evicts stale entries.

  def test_load_from_cache_evicts_previously_indexed_files
    graph = Rubik::AST::Graph.new
    old_path = File.join(@temp_root, "old.rb")
    File.write(old_path, "def gone; end\n")
    graph.index_file(old_path)
    assert graph.indexed?(old_path)

    new_path = File.join(@temp_root, "new.rb")
    File.write(new_path, "def kept; end\n")
    sym = Rubik::AST::Symbol.new(name: "kept", kind: :function, file: new_path, line_start: 1, line_end: 1)
    @store.save({ new_path => [sym] })

    original_load = @store.method(:load_with_statuses)
    @store.stub(:load_with_statuses, -> { original_load.call }) do
      graph.load_from_cache(@store)
    end

    refute graph.indexed?(old_path), "entries absent from cache must be evicted"
    assert graph.indexed?(new_path)
  end

  # 8 — empty outlines are memoized.

  def test_outline_for_memoizes_empty_outline
    graph = Rubik::AST::Graph.new
    file_path = File.join(@temp_root, "empty.rb")
    File.write(file_path, "\n")

    calls = 0
    extractor = lambda do |_path, _content = nil|
      calls += 1
      Rubik::AST::ExtractionResult.new(symbols: [], status: :ok, source: :ruby)
    end

    Rubik::AST::Extractor.stub(:extract_result, extractor) do
      3.times { assert_equal "No symbols found in '#{file_path}'.", graph.outline_for(file_path) }
    end
    assert_equal 1, calls, "an empty outline must be extracted only once"
  end
end
