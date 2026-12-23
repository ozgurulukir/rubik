# frozen_string_literal: true

require_relative "../test_helper"

# Automatic migration of the legacy bare-basename project into the canonical
# digest-suffixed project. Row-level (id-keyed) union: no legacy row may be
# lost. The legacy READ fallback stays in place as a safety net (no sunset).
class TestStorageLegacyMigration < Minitest::Test
  Layout = Rubik::Storage::Layout
  Store = Rubik::Storage::Store
  Migration = Rubik::Storage::LegacyMigration

  TYPES = Store::TYPES

  def setup
    @root = Dir.mktmpdir("rubik_storage_migration")
    @canonical_slug = "app-0123456789ab"
    @legacy_slug = "app"
    @canonical_dir = Layout.project_dir(@root, @canonical_slug)
    @legacy_dir = Layout.project_dir(@root, @legacy_slug)
  end

  def teardown
    remove_temp_dir(@root)
  end

  # --- fixtures ---------------------------------------------------------
  def row(type, num, hex, **fields)
    { "id" => "#{type}.#{num}.#{hex}", "row" => num, "type" => type,
      "title" => "#{type}-#{num}", "status" => "active" }.merge(fields.transform_keys(&:to_s))
  end

  def write_jsonl(dir, type, rows)
    FileUtils.mkdir_p(File.join(dir, "store"))
    body = rows.map { |r| JSON.generate(r) }.join("\n")
    body += "\n" unless body.empty?
    File.binwrite(Layout.entities_path(dir, type), body)
  end

  def write_meta(dir, meta)
    FileUtils.mkdir_p(File.join(dir, "store"))
    File.binwrite(Layout.meta_path(dir), JSON.pretty_generate(meta))
  end

  def migrate
    Migration.run(root: @root, project: @canonical_slug, legacy_project: @legacy_slug)
  end

  def canonical_store
    Store.new(root: @root, project: @canonical_slug, legacy_project: @legacy_slug)
  end

  def legacy_ids(type)
    path = Layout.entities_path(@legacy_dir, type)
    return [] unless File.file?(path)

    File.read(path).split("\n").reject { |line| line.strip.empty? }.map { |line| JSON.parse(line)["id"] }
  end

  # --- (a) canonical absent: the whole legacy project moves over ---------
  def test_whole_legacy_project_moves_when_canonical_is_absent
    write_jsonl(@legacy_dir, "goal", [row("goal", 1, "aaaaaaaaaaaaaaaa")])
    FileUtils.mkdir_p(File.join(@legacy_dir, "sessions"))
    File.binwrite(File.join(@legacy_dir, "sessions", "s1.json"), '{"s":1}')

    result = migrate

    assert_equal :migrated, result.status, result.error
    assert_includes result.moved_types, "goal"
    refute File.exist?(Layout.entities_path(@legacy_dir, "goal")), "the legacy type file is gone"
    assert File.exist?(Layout.entities_path(@canonical_dir, "goal")), "canonical type file exists"
    assert File.exist?(File.join(@canonical_dir, "sessions", "s1.json")), "sessions/ moved"
    ids = canonical_store.list(type: "goal").map { |r| r["id"] }
    assert_equal ["goal.1.aaaaaaaaaaaaaaaa"], ids
  end

  # --- (b) both present, DISJOINT ids: union, legacy file removed --------
  def test_disjoint_rows_are_unioned_and_readable
    write_jsonl(@canonical_dir, "goal", [row("goal", 1, "aaaaaaaaaaaaaaaa")])
    write_jsonl(@legacy_dir, "goal", [row("goal", 2, "bbbbbbbbbbbbbbbb")])

    result = migrate

    assert_equal :migrated, result.status, result.error
    assert_includes result.merged_types, "goal"
    assert_equal 1, result.merged_rows
    refute File.exist?(Layout.entities_path(@legacy_dir, "goal")), "the legacy file is removed"

    store = canonical_store
    assert_equal "goal-1", store.get(type: "goal", id: "goal.1.aaaaaaaaaaaaaaaa")["title"]
    assert_equal "goal-2", store.get(type: "goal", id: "goal.2.bbbbbbbbbbbbbbbb")["title"]
    assert_equal 2, store.list(type: "goal").size
    assert_equal ["goal.1.aaaaaaaaaaaaaaaa", "goal.2.bbbbbbbbbbbbbbbb"],
                 store.list(type: "goal").map { |r| r["id"] }, "canonical order first, legacy appended"
  end

  # --- (c) overlapping ids: canonical wins field-by-field ---------------
  def test_overlapping_ids_keep_canonical_version_and_append_legacy_only_rows
    write_jsonl(@canonical_dir, "goal", [row("goal", 1, "aaaaaaaaaaaaaaaa", title: "canonical", status: "done")])
    write_jsonl(@legacy_dir, "goal", [
                  row("goal", 1, "aaaaaaaaaaaaaaaa", title: "legacy", status: "active", legacy_only: true),
                  row("goal", 2, "bbbbbbbbbbbbbbbb", title: "legacy-only")
                ])

    result = migrate

    assert_equal :migrated, result.status, result.error
    assert_equal 1, result.skipped_rows, "the overlapping legacy row is skipped"
    assert_equal 1, result.merged_rows

    store = canonical_store
    kept = store.get(type: "goal", id: "goal.1.aaaaaaaaaaaaaaaa")
    assert_equal "canonical", kept["title"], "canonical wins field-by-field"
    assert_equal "done", kept["status"]
    refute kept.key?("legacy_only"), "the legacy duplicate is not merged into the canonical row"
    assert_equal 2, store.list(type: "goal").size, "no duplicate ids"
  end

  # --- (d) meta merge: refs canonical-wins, counts/next_row MAX ---------
  def test_meta_merges_refs_and_maxes_counts_and_next_row
    write_meta(@canonical_dir, {
                 "refs" => { "mine" => "goal.1.aaaaaaaaaaaaaaaa" },
                 "counts" => { "goal" => 1, "plan" => 4 },
                 "next_row" => { "goal" => 2 },
                 "created_at" => "2024-01-01T00:00:00Z"
               })
    write_meta(@legacy_dir, {
                 "refs" => { "mine" => "goal.9.ffffffffffffffff", "old" => "goal.2.bbbbbbbbbbbbbbbb" },
                 "counts" => { "goal" => 18, "plan" => 2 },
                 "next_row" => { "goal" => 28, "plan" => 5 },
                 "created_at" => "2020-01-01T00:00:00Z"
               })

    result = migrate
    assert_equal :migrated, result.status, result.error

    meta = JSON.parse(File.read(Layout.meta_path(@canonical_dir)))
    assert_equal "goal.1.aaaaaaaaaaaaaaaa", meta["refs"]["mine"], "canonical wins per ref name"
    assert_equal "goal.2.bbbbbbbbbbbbbbbb", meta["refs"]["old"], "legacy-only refs survive"
    assert_equal 18, meta["counts"]["goal"], "counts take the MAX"
    assert_equal 4, meta["counts"]["plan"]
    assert_equal 28, meta["next_row"]["goal"], "an allocated row number is never lost"
    assert_equal 5, meta["next_row"]["plan"]
    assert_equal "2024-01-01T00:00:00Z", meta["created_at"], "canonical created_at is preserved"
    assert meta["updated_at"], "updated_at is refreshed"
    refute File.exist?(Layout.meta_path(@legacy_dir))
  end

  # --- (e) idempotency --------------------------------------------------
  def test_a_second_run_is_a_noop_and_changes_nothing
    write_jsonl(@canonical_dir, "goal", [row("goal", 1, "aaaaaaaaaaaaaaaa")])
    write_jsonl(@legacy_dir, "goal", [row("goal", 2, "bbbbbbbbbbbbbbbb")])
    write_jsonl(@legacy_dir, "plan", [row("plan", 3, "cccccccccccccccc")])

    assert_equal :migrated, migrate.status
    path = Layout.entities_path(@canonical_dir, "goal")
    bytes = File.binread(path)
    mtime = File.mtime(path)

    second = migrate

    assert_equal :noop, second.status, "the second run reports zero work"
    refute second.changed?
    assert_equal bytes, File.binread(path), "no rewrite"
    assert_equal mtime, File.mtime(path), "no touch"
  end

  # --- (f) explicit storage.project disables migration ------------------
  def test_explicit_project_override_never_migrates
    root_dir = File.join(@root, "workspace", "app")
    FileUtils.mkdir_p(root_dir)
    config = { "storage" => { "project" => "pinned" } }

    result = Migration.auto(config: config, root_dir: root_dir, root: @root)

    assert result.nil? || result.noop?, "an explicit storage.project pins identity: nothing to migrate"
    refute result&.changed?
    refute File.exist?(Layout.project_dir(@root, "app")), "the legacy project is never created/touched"
    refute File.exist?(File.join(@root, "pinned", "store", "goal.jsonl"))
  end

  def test_auto_respects_the_disable_flag
    root_dir = File.join(@root, "workspace", "app")
    FileUtils.mkdir_p(root_dir)
    config = { "storage" => { "auto_migrate_legacy" => false } }

    assert_nil Migration.auto(config: config, root_dir: root_dir, root: @root)
  end

  # --- (g) fatal mid-operation leaves both dirs intact -------------------
  def test_failure_during_row_merge_loses_no_rows_and_retry_recovers
    write_jsonl(@canonical_dir, "goal", [row("goal", 1, "aaaaaaaaaaaaaaaa")])
    write_jsonl(@legacy_dir, "goal", [row("goal", 2, "bbbbbbbbbbbbbbbb", title: "legacy-only")])
    canonical_before = File.binread(Layout.entities_path(@canonical_dir, "goal"))

    result = Rubik::Platform.stub(:atomic_write, ->(*_) { raise "boom" }) { migrate }

    assert_equal :failed, result.status
    assert_match(/boom/, result.error)
    assert File.exist?(Layout.entities_path(@legacy_dir, "goal")),
           "the legacy file survives the failed rewrite — deletion only follows a verified write"
    assert_equal ["goal.2.bbbbbbbbbbbbbbbb"], legacy_ids("goal"), "every legacy-only row is still on disk"
    assert_equal canonical_before, File.binread(Layout.entities_path(@canonical_dir, "goal")),
                 "the canonical file is not left half-written"

    retried = migrate
    assert_equal :migrated, retried.status, retried.error
    assert_equal 1, retried.merged_rows, "the retry picks up the row the fault left behind"
    store = canonical_store
    assert_equal "legacy-only", store.get(type: "goal", id: "goal.2.bbbbbbbbbbbbbbbb")["title"]
    assert_equal "goal-1", store.get(type: "goal", id: "goal.1.aaaaaaaaaaaaaaaa")["title"]
    assert_equal 2, store.list(type: "goal").size, "no row lost across the fault"
  end

  # --- (h) after migration the fallback is no longer consulted ----------
  def test_fallback_is_unreachable_after_migration
    TYPES.each_with_index do |type, index|
      write_jsonl(@canonical_dir, type, [row(type, 1, format("%016x", index + 1))])
      write_jsonl(@legacy_dir, type, [row(type, 2, format("%016x", 100 + index))])
    end

    assert_equal :migrated, migrate.status

    store = canonical_store
    TYPES.each do |type|
      resolved = store.send(:readable_records_path, type)
      assert_equal Layout.entities_path(@canonical_dir, type), resolved, "#{type}: canonical wins"
      refute_equal Layout.entities_path(@legacy_dir, type), resolved
      assert_equal 2, store.list(type: type).size, "#{type}: both ids readable"
    end
  end

  def test_preview_is_read_only_and_reports_moves_merges_and_conflicts
    write_jsonl(@canonical_dir, "goal", [row("goal", 1, "aaaaaaaaaaaaaaaa")])
    write_jsonl(@legacy_dir, "goal", [row("goal", 1, "aaaaaaaaaaaaaaaa"), row("goal", 2, "bbbbbbbbbbbbbbbb")])
    write_jsonl(@legacy_dir, "plan", [row("plan", 1, "cccccccccccccccc")])
    File.write(File.join(@canonical_dir, "notes.txt"), "canonical")
    File.write(File.join(@legacy_dir, "notes.txt"), "legacy")

    preview = Rubik::Storage::LegacyMigration.preview(root: @root, project: @canonical_slug, legacy_project: @legacy_slug)
    assert_equal :migrated, preview.status
    assert_equal ["plan"], preview.moved_types
    assert_equal 1, preview.moved_rows
    assert_equal ["goal"], preview.merged_types
    assert_equal 1, preview.merged_rows
    assert_equal 1, preview.skipped_rows
    assert_includes preview.conflicts, "notes.txt"
    assert File.exist?(Layout.entities_path(@legacy_dir, "plan")), "preview must not mutate disk"
  end

  def test_merge_legacy_tree_does_not_relocate_symlinks
    skip "symlinks are unavailable on this platform" unless File.respond_to?(:symlink)

    target_file = File.join(@root, "outside.txt")
    File.binwrite(target_file, "outside")

    link_from = File.join(@root, "legacy_link")
    link_to = File.join(@root, "canonical_link")
    File.symlink(target_file, link_from)
    Layout.merge_legacy_tree(link_from, link_to)
    refute File.exist?(link_to), "top-level symlink must not be moved"
    assert File.symlink?(link_from), "top-level symlink must remain in place"

    nested_from = File.join(@root, "legacy_nested")
    nested_to = File.join(@root, "canonical_nested")
    FileUtils.mkdir_p(File.join(nested_from, "sub"))
    File.symlink(target_file, File.join(nested_from, "sub", "evil"))
    Layout.merge_legacy_tree(nested_from, nested_to)
    refute File.exist?(nested_to), "directory containing a symlink descendant must not be moved"
    assert File.symlink?(File.join(nested_from, "sub", "evil"))
  end

  def test_merge_legacy_tree_refuses_symlinked_destination
    skip "symlinks are unavailable on this platform" unless File.respond_to?(:symlink)

    outside = File.join(@root, "outside")
    FileUtils.mkdir_p(File.join(outside, "sub"))
    from = File.join(@root, "legacy_tree")
    FileUtils.mkdir_p(File.join(from, "sub"))
    File.binwrite(File.join(from, "sub", "evil.txt"), "pwned")
    to = File.join(@root, "canonical_tree")
    File.symlink(outside, to)

    Layout.merge_legacy_tree(from, to)

    refute File.exist?(File.join(outside, "sub", "evil.txt")), "must not write through a symlinked destination"
    assert File.exist?(File.join(from, "sub", "evil.txt")), "the source tree must remain intact"

    dangling = File.join(@root, "dangling_link")
    File.symlink(File.join(@root, "nonexistent"), dangling)
    Layout.merge_legacy_tree(from, dangling)
    assert File.symlink?(dangling), "a dangling destination symlink must not be replaced"
    assert File.exist?(File.join(from, "sub", "evil.txt")), "the source tree still remains intact"
  end

  def test_run_marks_legacy_project_superseded_in_index_and_hides_from_render_index
    legacy_store = Rubik::Storage::Store.new(root: @root, project: @legacy_slug)
    legacy_store.put(type: "goal", title: "Legacy goal")
    canonical = canonical_store
    canonical.put(type: "note", title: "Canonical note")

    result = migrate
    assert_equal :migrated, result.status

    snapshot = Rubik::Storage::Store.index_snapshot(@root)
    assert_equal true, snapshot.dig("projects", @legacy_slug, "superseded")
    assert_equal @canonical_slug, snapshot.dig("projects", @legacy_slug, "superseded_by")

    rendered = Rubik::Storage::Render.index(snapshot)
    assert_includes rendered, @canonical_slug
    refute_includes rendered, "| #{@legacy_slug} |"
  end
end
