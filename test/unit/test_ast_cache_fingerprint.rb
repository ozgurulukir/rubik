# frozen_string_literal: true

require_relative "../test_helper"
require "json"
require "open3"
require "rbconfig"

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

    assert_equal Rubik::AST::CacheStore.extractor_fingerprint(include_tree_sitter: false), data["fingerprint"]
  end

  def test_cache_header_records_full_fingerprint_for_polyglot_entries
    path = write_file("app.py", "def greet():\n    return 1\n")
    sym = Rubik::AST::Symbol.new(name: "greet", kind: :function, file: path, line_start: 1, line_end: 2)

    assert @store.save({ path => [sym] }, sources: { path => :tree_sitter })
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
          "digest" => @store.send(:hash_file, path),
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
    assert_equal @store.send(:hash_file, path), data["files"]["app.rb"]["digest"]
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

  def test_ruby_only_cache_with_legacy_ts_fingerprint_loads
    path = write_file("app.rb", "class App; end\n")
    write_raw_cache(
      "fingerprint" => "#{Rubik::VERSION}|ts|2.2.0",
      "files" => { "app.rb" => cached_entry_for(path, language: "ruby", source: "ruby", sym_name: "App") }
    )

    assert_includes @store.load.keys, path
  end

  def test_ruby_only_cache_with_mismatched_version_prefix_is_discarded
    path = write_file("app.rb", "class App; end\n")
    write_raw_cache(
      "fingerprint" => "0.0.0|ts|2.2.0",
      "files" => { "app.rb" => cached_entry_for(path, language: "ruby", source: "ruby", sym_name: "App") }
    )

    assert_empty @store.load
  end

  def test_cache_with_non_string_or_empty_fingerprint_is_discarded
    path = write_file("app.rb", "class App; end\n")
    [123, ""].each do |bad_fp|
      write_raw_cache(
        "fingerprint" => bad_fp,
        "files" => { "app.rb" => cached_entry_for(path, language: "ruby", source: "ruby", sym_name: "App") }
      )

      assert_empty @store.load, "expected cache with fingerprint #{bad_fp.inspect} to be discarded"
    end
  end

  def test_entries_use_tree_sitter_edge_cases
    cs = Rubik::AST::CacheStore

    refute cs.entries_use_tree_sitter?({})
    refute cs.entries_use_tree_sitter?(nil)
    refute cs.entry_uses_tree_sitter?("app.rb", "not-a-hash")
    assert cs.entry_uses_tree_sitter?("app.py", "not-a-hash")
    refute cs.entry_uses_tree_sitter?("Rakefile", { "source" => "ruby", "language" => "unknown" })
    refute cs.entry_uses_tree_sitter?("notes.xyz", { "source" => "fallback", "language" => "unknown" })
    refute cs.entry_uses_tree_sitter?("app.rb", { "source" => "ruby", "language" => 123 })
    refute cs.entry_uses_tree_sitter?("app.rb", { "source" => "ruby", "language" => "" })
    assert cs.entry_uses_tree_sitter?("custom.ext", { "source" => "tree_sitter", "language" => "unknown" })
    assert cs.entry_uses_tree_sitter?("app.py", { "source" => "fallback", "language" => "python" })
    assert cs.entry_uses_tree_sitter?("app.py", {})
  end

  def test_nul_byte_rel_path_is_ignored_without_raising_or_loading_tree_sitter
    path = write_file("app.rb", "class App; end\n")
    nul_entry = {
      "language" => "python",
      "source" => "tree_sitter",
      "mtime" => 0,
      "mtime_f" => 0.0,
      "size" => 0,
      "digest" => "deadbeef",
      "status" => "ok",
      "symbols" => []
    }

    refute Rubik::AST::CacheStore.entry_uses_tree_sitter?("bad\0.py", { "language" => "python", "source" => "tree_sitter" })

    write_raw_cache(
      "fingerprint" => "#{Rubik::VERSION}|no-ts|skipped",
      "files" => {
        "app.rb" => cached_entry_for(path, language: "ruby", source: "ruby", sym_name: "App"),
        "bad\0.py" => nul_entry
      }
    )

    loaded, = @store.load_with_statuses
    assert_includes loaded.keys, path
    assert_equal 1, loaded.size
  end

  def test_polyglot_cache_invalidates_when_full_fingerprint_changes
    path = write_file("app.py", "def greet():\n    return 1\n")
    ["fallback", "tree_sitter"].each do |source|
      write_raw_cache(
        "fingerprint" => "#{Rubik::VERSION}|no-ts|none",
        "files" => { "app.py" => cached_entry_for(path, language: "python", source: source, sym_name: "greet") }
      )

      Rubik::AST::CacheStore.stub(:extractor_fingerprint, "#{Rubik::VERSION}|ts|2.2.0") do
        assert_empty @store.load, "polyglot cache with source=#{source} must invalidate on ts/grammar change"
      end
    end
  end

  def test_save_with_skipped_only_polyglot_entry_skips_tree_sitter_fingerprint
    empty_py = write_file("empty.py", "# empty\n")
    missing_py = File.join(@temp_root, "missing.py")
    sym = Rubik::AST::Symbol.new(name: "ghost", kind: :function, file: missing_py, line_start: 1, line_end: 1)

    assert @store.save({ empty_py => [], missing_py => [sym] })
    data = JSON.parse(File.read(@store.cache_path))

    assert_empty data["files"]
    assert_equal "#{Rubik::VERSION}|no-ts|skipped", data["fingerprint"]
  end

  def test_extensionless_ruby_and_unsupported_entries_record_skipped_fingerprint
    rakefile = write_file("Rakefile", "task :default do; end\n")
    notes = write_file("notes.xyz", "def note; end\n")
    rake_sym = Rubik::AST::Symbol.new(name: "default", kind: :function, file: rakefile, line_start: 1, line_end: 1)
    note_sym = Rubik::AST::Symbol.new(name: "note", kind: :function, file: notes, line_start: 1, line_end: 1)

    assert @store.save(
      { rakefile => [rake_sym], notes => [note_sym] },
      sources: { rakefile => :ruby, notes => :fallback }
    )
    data = JSON.parse(File.read(@store.cache_path))

    assert_equal "#{Rubik::VERSION}|no-ts|skipped", data["fingerprint"]
  end

  # --- lazy tree-sitter avoidance (#1305) ----------------------------------

  def test_extractor_fingerprint_skipped_does_not_load_tree_sitter
    result = probe_tree_sitter_loaded(<<~RUBY)
      require "rubik/ast"
      fp = Rubik::AST::CacheStore.extractor_fingerprint(include_tree_sitter: false)
      raise "unexpected fp: \#{fp}" unless fp == "\#{Rubik::VERSION}|no-ts|skipped"
    RUBY

    refute result["tree_sitter_language_pack"], "skipped fingerprint must not load tree_sitter_language_pack"
    refute result["sorbet_runtime"], "skipped fingerprint must not load sorbet-runtime"
  end

  def test_save_ruby_only_and_skipped_polyglot_do_not_load_tree_sitter
    result = probe_tree_sitter_loaded(<<~RUBY)
      require "tmpdir"
      require "rubik/ast"
      Dir.mktmpdir("rubik_1305_save") do |dir|
        root = File.join(dir, "project")
        home = File.join(dir, "home")
        FileUtils.mkdir_p([root, home])
        rb = File.join(root, "app.rb")
        rake = File.join(root, "Rakefile")
        notes = File.join(root, "notes.xyz")
        empty_py = File.join(root, "empty.py")
        missing_py = File.join(root, "missing.py")
        File.write(rb, "class App; end\\n")
        File.write(rake, "task :default\\n")
        File.write(notes, "def note; end\\n")
        File.write(empty_py, "# empty\\n")

        store = Rubik::AST::CacheStore.new(root_dir: root, home_dir: home)
        rb_sym = Rubik::AST::Symbol.new(name: "App", kind: :class, file: rb, line_start: 1, line_end: 1)
        rake_sym = Rubik::AST::Symbol.new(name: "default", kind: :function, file: rake, line_start: 1, line_end: 1)
        note_sym = Rubik::AST::Symbol.new(name: "note", kind: :function, file: notes, line_start: 1, line_end: 1)
        ghost = Rubik::AST::Symbol.new(name: "ghost", kind: :function, file: missing_py, line_start: 1, line_end: 1)

        raise "save failed" unless store.save(
          { rb => [rb_sym], rake => [rake_sym], notes => [note_sym], empty_py => [], missing_py => [ghost] },
          sources: { rb => :ruby, rake => :ruby, notes => :fallback }
        )
        fp = JSON.parse(File.read(store.cache_path))["fingerprint"]
        raise "expected skipped fp, got \#{fp}" unless fp == "\#{Rubik::VERSION}|no-ts|skipped"

        py_root = File.join(dir, "py")
        FileUtils.mkdir_p(py_root)
        py_only_store = Rubik::AST::CacheStore.new(root_dir: py_root, home_dir: home)
        only_empty = File.join(py_root, "empty.py")
        File.write(only_empty, "# empty\\n")
        raise "py save failed" unless py_only_store.save({ only_empty => [] })
        py_fp = JSON.parse(File.read(py_only_store.cache_path))["fingerprint"]
        raise "expected skipped fp for empty.py, got \#{py_fp}" unless py_fp == "\#{Rubik::VERSION}|no-ts|skipped"
      end
    RUBY

    refute result["tree_sitter_language_pack"], "ruby-only/skipped save must not load tree_sitter_language_pack"
    refute result["sorbet_runtime"], "ruby-only/skipped save must not load sorbet-runtime"
  end

  def test_load_ruby_only_caches_do_not_load_tree_sitter
    result = probe_tree_sitter_loaded(<<~RUBY)
      require "tmpdir"
      require "digest"
      require "rubik/ast"
      Dir.mktmpdir("rubik_1305_load") do |dir|
        root = File.join(dir, "project")
        home = File.join(dir, "home")
        FileUtils.mkdir_p([root, home])
        rb = File.join(root, "app.rb")
        File.write(rb, "class App; end\\n")
        stat = File.stat(rb)
        digest = Digest::SHA256.hexdigest(File.read(rb))
        store = Rubik::AST::CacheStore.new(root_dir: root, home_dir: home)
        FileUtils.mkdir_p(File.dirname(store.cache_path))

        ["\#{Rubik::VERSION}|no-ts|skipped", "\#{Rubik::VERSION}|ts|2.2.0"].each do |fp|
          payload = {
            "version" => Rubik::AST::CacheStore::SCHEMA_VERSION,
            "fingerprint" => fp,
            "files" => {
              "app.rb" => {
                "language" => "ruby",
                "mtime" => stat.mtime.to_i,
                "mtime_f" => stat.mtime.to_f,
                "size" => stat.size,
                "digest" => digest,
                "status" => "ok",
                "source" => "ruby",
                "symbols" => [{ "name" => "App", "kind" => "class", "line_start" => 1, "line_end" => 1 }]
              }
            }
          }
          File.write(store.cache_path, JSON.generate(payload))
          loaded = store.load
          raise "expected app.rb to load for fp=\#{fp}" unless loaded.key?(rb)
        end
      end
    RUBY

    refute result["tree_sitter_language_pack"], "loading ruby-only cache must not load tree_sitter_language_pack"
    refute result["sorbet_runtime"], "loading ruby-only cache must not load sorbet-runtime"
  end

  def test_load_polyglot_cache_evaluates_full_fingerprint
    result = probe_tree_sitter_loaded(<<~RUBY)
      require "tmpdir"
      require "digest"
      require "rubik/ast"
      Dir.mktmpdir("rubik_1305_polyglot") do |dir|
        root = File.join(dir, "project")
        home = File.join(dir, "home")
        FileUtils.mkdir_p([root, home])
        py = File.join(root, "app.py")
        File.write(py, "def greet():\\n    return 1\\n")
        stat = File.stat(py)
        digest = Digest::SHA256.hexdigest(File.read(py))
        store = Rubik::AST::CacheStore.new(root_dir: root, home_dir: home)
        FileUtils.mkdir_p(File.dirname(store.cache_path))
        payload = {
          "version" => Rubik::AST::CacheStore::SCHEMA_VERSION,
          "fingerprint" => "\#{Rubik::VERSION}|ts|0.0.0-mismatch",
          "files" => {
            "app.py" => {
              "language" => "python",
              "mtime" => stat.mtime.to_i,
              "mtime_f" => stat.mtime.to_f,
              "size" => stat.size,
              "digest" => digest,
              "status" => "ok",
              "source" => "tree_sitter",
              "symbols" => [{ "name" => "greet", "kind" => "function", "line_start" => 1, "line_end" => 2 }]
            }
          }
        }
        File.write(store.cache_path, JSON.generate(payload))

        calls = 0
        orig = Rubik::AST::TreeSitterExtractor.method(:available?)
        Rubik::AST::TreeSitterExtractor.define_singleton_method(:available?) do
          calls += 1
          orig.call
        end

        loaded = store.load
        raise "expected TreeSitterExtractor.available? to be checked, got \#{calls}" unless calls == 1
        raise "expected mismatched polyglot cache to be discarded" unless loaded.empty?
      end
    RUBY

    # Ensure the probe completed cleanly regardless of whether the native gem is installed.
    assert_includes [true, false], result["tree_sitter_language_pack"]
  end

  private

  def cached_entry_for(path, language:, source:, sym_name:)
    stat = File.stat(path)
    {
      "language" => language,
      "mtime" => stat.mtime.to_i,
      "mtime_f" => stat.mtime.to_f,
      "size" => stat.size,
      "digest" => @store.send(:hash_file, path),
      "status" => "ok",
      "source" => source,
      "symbols" => [{ "name" => sym_name, "kind" => "function", "line_start" => 1, "line_end" => 1 }]
    }
  end

  def write_raw_cache(overrides)
    payload = { "version" => Rubik::AST::CacheStore::SCHEMA_VERSION }.merge(overrides)
    FileUtils.mkdir_p(File.dirname(@store.cache_path))
    File.write(@store.cache_path, JSON.generate(payload))
  end

  def probe_tree_sitter_loaded(body)
    lib_dir = File.expand_path("../../lib", __dir__)
    script = <<~RUBY
      require "json"
      #{body}
      puts JSON.generate(
        tree_sitter_language_pack: $LOADED_FEATURES.any? { |f| f.include?("tree_sitter_language_pack") || f.include?("ts_pack_core_rb") },
        sorbet_runtime: $LOADED_FEATURES.any? { |f| f.include?("sorbet-runtime") }
      )
    RUBY

    stdout, stderr, status = Open3.capture3(RbConfig.ruby, "-I#{lib_dir}", "-e", script)

    assert_predicate status, :success?, "subprocess failed: #{stderr}"
    JSON.parse(stdout)
  end
end
