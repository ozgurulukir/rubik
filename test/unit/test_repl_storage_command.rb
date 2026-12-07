# frozen_string_literal: true

require_relative "../test_helper"

# !storage REPL komutu (storage-show-surface planı B): kullanıcının merkezi
# depoya modelsiz bakışı — özet, refs tablosu, tip listesi ve çapraz-tip
# seçici çözümü (tam id → type.row → row → hash öneki → alias).
class TestReplStorageCommand < Minitest::Test
  def setup
    @root = Dir.mktmpdir("rubik_storage_cmd")
    @store = Rubik::Storage::Store.new(root: @root, project: "cmdproj")
    @ctx = Rubik::Runtime::Context.new
    @ctx.provide(Rubik::Coeffects::STORAGE_STORE, @store)
    @out = StringIO.new
    @shell = Object.new
    @shell.define_singleton_method(:register_command) { |*_args, **_kw, &blk| @handler = blk }
    @shell.instance_variable_set(:@handler, nil)
    Rubik::REPL::Commands::Storage.register(@shell)
  end

  def teardown
    FileUtils.remove_entry(@root) if @root && Dir.exist?(@root)
  end

  def run_cmd(*args)
    ctx_obj = @ctx
    rt = Object.new
    rt.define_singleton_method(:context) { ctx_obj }
    ctx = Struct.new(:out, :runtime_manager).new(@out, rt)
    @shell.instance_variable_get(:@handler).call(args, ctx)
    @out.string
  end

  def seed
    @review = @store.put(type: "review", title: "Review report", body: "REVIEW-BODY", ref: "tangram-review")
    @note = @store.put(type: "note", title: "A note", body: "NOTE-BODY")
  end

  def test_summary_when_no_args
    seed
    out = run_cmd
    assert_includes out, "Storage project: cmdproj"
    assert_includes out, "tangram-review → #{@review['id']}", "refs are surfaced without asking"
  end

  def test_refs_table
    seed
    out = run_cmd("refs")
    assert_includes out, "tangram-review → #{@review['id']}"
    assert_includes out, "Refs in 'cmdproj'"
  end

  def test_empty_refs_is_honest
    out = run_cmd("refs")
    assert_includes out, "No refs defined"
  end

  def test_type_listing_marks_refs
    seed
    out = run_cmd("review")
    assert_includes out, "cmdproj/review"
    assert_includes out, "tangram-review", "the listing points at the alias"
    assert_includes out, @review["id"]
  end

  def test_selector_resolution_by_ref_alias_and_row
    seed
    assert_includes run_cmd("tangram-review"), "REVIEW-BODY", "alias selector"
    assert_includes run_cmd(@review["id"]), "REVIEW-BODY", "full-id selector"
    assert_includes run_cmd("review.1"), "REVIEW-BODY", "type.row selector"
    assert_includes run_cmd("1"), "REVIEW-BODY", "row selector"

    card = run_cmd("tangram-review")
    assert_includes card, "ref: tangram-review", "the card names the alias"
    assert_includes card, "rubik://storage/cmdproj/review/#{@review['id']}"
  end

  def test_unknown_selector_is_honest_with_guidance
    seed
    out = run_cmd("nope.42.deadbeefdeadbeef")
    assert_includes out, "not found"
    assert_includes out, "!storage refs", "guidance teaches the other views"
  end

  def test_missing_store_fails_closed
    rt = Object.new
    rt.define_singleton_method(:context) { Rubik::Runtime::Context.new }
    ctx = Struct.new(:out, :runtime_manager).new(@out, rt)
    @shell.instance_variable_get(:@handler).call([], ctx)
    assert_includes @out.string, "not available"
  end

  def test_summary_and_doctor_surface_legacy_fallback
    legacy_store = Rubik::Storage::Store.new(root: @root, project: "legacyproj")
    g1 = legacy_store.put(type: "goal", title: "Legacy goal")
    store = Rubik::Storage::Store.new(root: @root, project: "cmdproj", legacy_project: "legacyproj")
    store.put(type: "note", title: "Canonical note")
    @ctx.provide(Rubik::Coeffects::STORAGE_STORE, store)

    summary_out = run_cmd
    assert_includes summary_out, "**Legacy fallback:** legacyproj (serving: goal)"

    @out.truncate(0)
    @out.rewind
    doctor_out = run_cmd("doctor")
    assert_includes doctor_out, "# Storage doctor: cmdproj"
    assert_includes doctor_out, "**Legacy project:** legacyproj"
    assert_includes doctor_out, "| goal | 0 | 1 | 0 | legacy |"
    assert_includes doctor_out, "| note | 1 | 0 | 0 | canonical |"
    assert_equal g1["id"], store.get(type: "goal", id: g1["id"])["id"]
  end

  def test_migrate_dry_run_and_apply
    legacy_store = Rubik::Storage::Store.new(root: @root, project: "legacyproj")
    legacy_store.put(type: "goal", title: "Legacy goal")
    store = Rubik::Storage::Store.new(root: @root, project: "cmdproj", legacy_project: "legacyproj")
    @ctx.provide(Rubik::Coeffects::STORAGE_STORE, store)

    dry_out = run_cmd("migrate")
    assert_includes dry_out, "# Storage legacy migration (dry-run)"
    assert_includes dry_out, "**Moved types:** goal (1 rows)"
    assert_includes dry_out, "!storage migrate --apply"
    assert File.exist?(Rubik::Storage::Layout.entities_path(store.legacy_project_dir, "goal"))

    @out.truncate(0)
    @out.rewind
    apply_out = run_cmd("migrate", "--apply")
    assert_includes apply_out, "# Storage legacy migration (apply)"
    assert_includes apply_out, "**Status:** migrated"
    refute File.exist?(Rubik::Storage::Layout.entities_path(store.legacy_project_dir, "goal"))
    assert_equal true, Rubik::Storage::Store.index_snapshot(@root).dig("projects", "legacyproj", "superseded")
  end
end
