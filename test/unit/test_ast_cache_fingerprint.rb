# frozen_string_literal: true

require_relative "../test_helper"

class TestASTCacheFingerprint < Minitest::Test
  def setup
    @temp_root = Dir.mktmpdir("rubik_cache_fingerprint")
    @store = Rubik::AST::CacheStore.new(root_dir: @temp_root)
  end

  def teardown
    remove_temp_dir(@temp_root)
  end

  def write_file(name, content)
    path = File.join(@temp_root, name)
    File.write(path, content)
    path
  end

  def test_cache_header_records_extractor_fingerprint
    path = write_file("app.rb", "class App; end\n")
    sym = Rubik::AST::Symbol.new(name: "App", kind: :class, file: path, line_start: 1, line_end: 1)

    assert @store.save({ path => [sym] })
    data = JSON.parse(File.read(@store.cache_path))

    assert_equal Rubik::AST::CacheStore.extractor_fingerprint, data["fingerprint"]
  end

  def test_cache_is_discarded_when_extractor_fingerprint_changes
    path = write_file("app.rb", "class App; end\n")
    sym = Rubik::AST::Symbol.new(name: "App", kind: :class, file: path, line_start: 1, line_end: 1)
    @store.save({ path => [sym] })

    Rubik::AST::CacheStore.stub(:extractor_fingerprint, "a-different-extractor") do
      assert_empty @store.load
    end
  end

  def test_legacy_cache_without_fingerprint_still_loads
    path = write_file("legacy.rb", "def legacy; end\n")
    stat = File.stat(path)
    payload = {
      "version" => Rubik::AST::CacheStore::SCHEMA_VERSION,
      "files" => {
        "legacy.rb" => {
          "size" => stat.size,
          "mtime" => stat.mtime.to_i,
          "mtime_f" => stat.mtime.to_f,
          "digest" => Digest::SHA256.hexdigest(File.read(path)),
          "symbols" => [{ "name" => "legacy", "kind" => "function", "line_start" => 1, "line_end" => 1 }]
        }
      }
    }
    FileUtils.mkdir_p(File.dirname(@store.cache_path))
    File.write(@store.cache_path, JSON.generate(payload))

    assert_includes @store.load.keys, path
  end

  def test_cache_persists_extraction_source_per_file
    path = write_file("app.rb", "class App; end\n")
    sym = Rubik::AST::Symbol.new(name: "App", kind: :class, file: path, line_start: 1, line_end: 1)

    @store.save({ path => [sym] }, sources: { path => :fallback })
    data = JSON.parse(File.read(@store.cache_path))

    assert_equal "fallback", data["files"]["app.rb"]["source"]
  end

  def test_fallback_cache_entries_are_reextracted_on_load
    path = write_file("notes.xyz", "def note; end\n")
    graph = Rubik::AST::Graph.new
    graph.index_file(path)
    assert_equal :fallback, graph.instance_variable_get(:@extraction_source)[path]
    assert graph.save_to_cache(@store)

    fresh_sym = Rubik::AST::Symbol.new(name: "reextracted", kind: :function, file: path, line_start: 1, line_end: 1)
    fresh = Rubik::AST::ExtractionResult.new(symbols: [fresh_sym], status: :ok, source: :tree_sitter)

    Rubik::AST::Extractor.stub(:extract_result, ->(*_args) { fresh }) do
      loaded_graph = Rubik::AST::Graph.new
      loaded_graph.load_from_cache(@store)

      assert loaded_graph.symbols.key?("reextracted"), "fallback entries must be re-extracted on load"
      refute loaded_graph.symbols.key?("note")
    end
  end

  def test_save_reuses_digest_for_unchanged_files
    path = write_file("app.rb", "class App; end\n")
    sym = Rubik::AST::Symbol.new(name: "App", kind: :class, file: path, line_start: 1, line_end: 1)
    @store.save({ path => [sym] })

    original_read = File.method(:read)
    guarded_read = lambda do |file, *args|
      raise "unchanged file must not be re-hashed" if file == path

      original_read.call(file, *args)
    end
    File.stub(:read, guarded_read) do
      assert @store.save({ path => [sym] })
    end

    data = JSON.parse(File.read(@store.cache_path))
    assert_equal Digest::SHA256.hexdigest(File.read(path)), data["files"]["app.rb"]["digest"]
  end

  def test_save_via_passes_sources_to_kwarg_store
    store = Class.new do
      attr_reader :saved_sources

      def save(_hash, statuses:, sources:)
        @saved_statuses = statuses
        @saved_sources = sources
        true
      end
    end.new

    assert Rubik::AST::CacheStore.save_via(store, {}, {}, { "a.rb" => :ruby })
    assert_equal({ "a.rb" => :ruby }, store.saved_sources)
  end

  def test_fingerprint_uses_grammar_pack_version_constant
    skip "tree-sitter unavailable" unless Rubik::AST::TreeSitterExtractor.available?
    skip "grammar pack has no VERSION constant" unless defined?(TreeSitterLanguagePack::VERSION)

    fingerprint = Rubik::AST::CacheStore.extractor_fingerprint
    assert_includes fingerprint, TreeSitterLanguagePack::VERSION.to_s
    refute fingerprint.end_with?("|unknown"), "grammar-pack upgrade must invalidate the cache"
  end
end
