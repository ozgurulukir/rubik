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

    data = { "files" => { "bad.rb" => { "symbols" => [sym.to_h(include_body: false)] } } }
    assert JSON.generate(data)
  end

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

  # The startup load is synchronous: the root is resolved once per load,
  # never once per entry.
  def test_load_resolves_the_root_once
    files = Array.new(3) { |i| File.join(@temp_root, "file_#{i}.rb") }
    files.each { |path| File.binwrite(path, "def a; end\n") }
    symbol = ->(path) { Rubik::AST::Symbol.new(name: "a", kind: :function, file: path, line_start: 1, line_end: 1) }
    @store.save(files.to_h { |path| [path, [symbol.call(path)]] })

    resolved = Rubik::Platform.method(:resolved_path)
    root_resolutions = 0
    counting = lambda { |path, **options|
      root_resolutions += 1 if path.to_s == File.expand_path(@temp_root)
      resolved.call(path, **options)
    }
    loaded = Rubik::Platform.stub(:resolved_path, counting) { @store.load_with_statuses.first }

    assert_equal files.length, loaded.length
    assert_equal 1, root_resolutions
  end

  def test_unresolvable_root_rejects_every_entry
    files = [File.join(@temp_root, "kept.rb")]
    files.each { |path| File.binwrite(path, "def a; end\n") }
    symbol = Rubik::AST::Symbol.new(name: "a", kind: :function, file: files.first, line_start: 1, line_end: 1)
    @store.save({ files.first => [symbol] })

    loaded = Rubik::Platform.stub(:resolved_path, ->(path, **_options) { path.to_s == File.expand_path(@temp_root) ? nil : path }) do
      @store.load_with_statuses.first
    end

    assert_empty loaded, "an unresolvable root cannot prove containment, so no entry may load"
  end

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

        # Retries belong at batch boundaries, not inside one batch.
        Rubik::AST::TreeSitterExtractor.retry_failed_parsers!
        second = Rubik::AST::TreeSitterExtractor.extract_result("a.py", "def a(): pass\n")
        assert_equal :failed, second.status, "the retried parser must actually be used"
        assert_operator calls, :>=, 2
      end
    ensure
      Rubik::AST::TreeSitterExtractor.clear_parsers!
    end
  end

  def test_stale_index_parse_does_not_overwrite_fresher_merge
    graph = Rubik::AST::Graph.new
    file_path = File.join(@temp_root, "race.rb")
    File.binwrite(file_path, "\n")

    fresh_symbol = Rubik::AST::Symbol.new(name: "fresh", kind: :function, file: file_path, line_start: 1, line_end: 1)
    fresh = Rubik::AST::ExtractionResult.new(symbols: [fresh_symbol], status: :ok, source: :ruby)
    stale = Rubik::AST::ExtractionResult.new(symbols: [], status: :ok, source: :fallback)

    mode = :stale
    extractor = lambda do |_path, content = nil|
      if mode == :stale && content.nil?
        mode = :nested
        File.binwrite(file_path, "def fresh; end\n# a longer line\n")
        graph.outline_for(file_path)
        mode = :done
        stale
      else
        fresh
      end
    end
    Rubik::AST::Extractor.stub(:extract_result, extractor) { graph.index_file(file_path) }

    assert_equal ["fresh"], graph.file_symbols[file_path].map(&:name)
  end

  def test_stale_outline_parse_does_not_overwrite_fresher_index
    graph = Rubik::AST::Graph.new
    file_path = File.join(@temp_root, "race_outline.rb")
    File.binwrite(file_path, "\n")

    fresh_symbol = Rubik::AST::Symbol.new(name: "fresh", kind: :function, file: file_path, line_start: 1, line_end: 1)
    fresh = Rubik::AST::ExtractionResult.new(symbols: [fresh_symbol], status: :ok, source: :ruby)
    stale = Rubik::AST::ExtractionResult.new(symbols: [], status: :ok, source: :fallback)

    mode = :stale
    extractor = lambda do |_path, _content = nil|
      if mode == :stale
        mode = :nested
        File.binwrite(file_path, "def fresh; end\n# a longer line\n")
        graph.index_file(file_path, File.binread(file_path))
        mode = :done
        stale
      else
        fresh
      end
    end
    outline = Rubik::AST::Extractor.stub(:extract_result, extractor) { graph.outline_for(file_path) }

    assert_includes outline, "fresh"
    assert_equal ["fresh"], graph.file_symbols[file_path].map(&:name)
  end

  def test_large_extraction_shares_one_body_source
    code = Array.new(400) { |i| "class Generated#{i}\n  VALUE = #{i}\nend\n" }.join
    file_path = File.join(@temp_root, "large.rb")
    File.binwrite(file_path, code)

    reads = 0
    original_read = File.method(:read)
    original_foreach = File.method(:foreach)
    count_read = lambda do |path, *args, &block|
      reads += 1 if path.to_s == file_path
      original_read.call(path, *args, &block)
    end
    count_foreach = lambda do |path, *args, &block|
      reads += 1 if path.to_s == file_path
      original_foreach.call(path, *args, &block)
    end

    symbols = nil
    File.stub(:read, count_read) do
      File.stub(:foreach, count_foreach) do
        symbols = Rubik::AST::Extractor.extract(file_path)
        symbols.each(&:body)
      end
    end

    assert_operator symbols.size, :>=, 400
    assert_equal 1, reads, "bodies must come from the shared source, not one read per symbol"
    refute_nil symbols.first.shared_body_source
    assert(symbols.all? { |sym| sym.shared_body_source.equal?(symbols.first.shared_body_source) })
  end

  def test_load_from_cache_evicts_entries_absent_from_empty_snapshot
    graph = Rubik::AST::Graph.new
    old_path = File.join(@temp_root, "old.rb")
    File.binwrite(old_path, "def gone; end\n")
    graph.index_file(old_path)
    assert graph.indexed?(old_path)

    empty_store = Object.new
    empty_store.define_singleton_method(:load_with_statuses) { [{}, {}, {}] }

    assert_equal 0, graph.load_from_cache(empty_store)
    refute graph.indexed?(old_path)
  end

  def test_load_from_cache_keeps_entries_present_in_snapshot
    graph = Rubik::AST::Graph.new
    old_path = File.join(@temp_root, "stale.rb")
    File.binwrite(old_path, "def gone; end\n")
    graph.index_file(old_path)

    new_path = File.join(@temp_root, "kept.rb")
    File.binwrite(new_path, "def kept; end\n")
    sym = Rubik::AST::Symbol.new(name: "kept", kind: :function, file: new_path, line_start: 1, line_end: 1)
    @store.save({ new_path => [sym] })
    graph.load_from_cache(@store)

    refute graph.indexed?(old_path)
    assert graph.indexed?(new_path)
  end

  def test_outline_for_memoizes_clean_empty_result
    graph = Rubik::AST::Graph.new
    file_path = File.join(@temp_root, "empty.rb")
    File.binwrite(file_path, "\n")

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

  def test_out_of_band_edit_invalidates_empty_outline_memo
    graph = Rubik::AST::Graph.new
    file_path = File.join(@temp_root, "empty_then_filled.rb")
    File.binwrite(file_path, "\n")
    assert_equal "No symbols found in '#{file_path}'.", graph.outline_for(file_path)

    File.binwrite(file_path, "def appeared; end\n# a longer line\n")

    assert_includes graph.outline_for(file_path), "appeared"
  end

  def test_cache_load_warns_once_about_confined_entries
    data = {
      "version" => Rubik::AST::CacheStore::SCHEMA_VERSION,
      "files" => {
        "../outside_one.rb" => { "symbols" => [] },
        "../outside_two.rb" => { "symbols" => [] }
      }
    }
    FileUtils.mkdir_p(File.dirname(@store.cache_path))
    File.binwrite(@store.cache_path, JSON.generate(data))

    _out, err = capture_io { @store.load_with_statuses }

    assert_equal 1, err.scan("path-confinement violation").length
    assert_includes err, "2"
  end
end
