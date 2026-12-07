# frozen_string_literal: true

require_relative "../test_helper"

# Issue #715: the default project identity is <basename>-<12-hex root digest>,
# so different checkouts that happen to share a basename no longer share one
# store or snapshot directory. Legacy bare-basename data stays readable.
class TestStorageProjectIdentity < Minitest::Test
  Layout = Rubik::Storage::Layout

  def setup
    @root = Dir.mktmpdir("rubik_storage_identity")
  end

  def teardown
    remove_temp_dir(@root)
  end

  def make_dir(*parts)
    dir = File.join(@root, *parts)
    FileUtils.mkdir_p(dir)
    dir
  end

  def test_same_basename_roots_get_distinct_stable_slugs
    first = make_dir("one", "app")
    second = make_dir("two", "app")

    first_slug = Layout.project_slug(first)
    second_slug = Layout.project_slug(second)

    assert_match(/\Aapp-[0-9a-f]{12}\z/, first_slug)
    assert_match(/\Aapp-[0-9a-f]{12}\z/, second_slug)
    refute_equal first_slug, second_slug, "same basename must not mean one shared store"
    assert_equal first_slug, Layout.project_slug(first), "the slug is stable across calls"
    assert_equal "app", Layout.legacy_project_slug(first), "the legacy bare-basename identity is unchanged"
  end

  def test_explicit_project_override_keeps_plain_slug_and_disables_legacy
    root_dir = make_dir("pinned", "app")
    config = { "storage" => { "project" => "Pinned Proj" } }

    assert_equal "pinned-proj", Layout.project_slug(root_dir, config)
    assert_nil Layout.legacy_project_slug(root_dir, config), "an explicit project has no legacy fallback"
  end

  def test_different_slugs_do_not_share_entities_refs_or_counts
    first_root = make_dir("one", "app")
    second_root = make_dir("two", "app")
    first_slug = Layout.project_slug(first_root)
    second_slug = Layout.project_slug(second_root)
    first = Rubik::Storage::Store.new(root: @root, project: first_slug)
    second = Rubik::Storage::Store.new(root: @root, project: second_slug)

    first_record = first.put(type: "goal", title: "first", ref: "mine")
    second_record = second.put(type: "goal", title: "second", ref: "mine")

    assert_nil second.get(type: "goal", id: first_record["id"]), "stores must not see each other's entities"
    assert_nil first.get(type: "goal", id: second_record["id"])
    assert_equal first_record["id"], first.refs["mine"]
    assert_equal second_record["id"], second.refs["mine"]

    index = Rubik::Storage::Store.index_snapshot(@root)
    assert_equal({ "goal" => 1 }, index["projects"][first_slug]["entity_counts"])
    assert_equal({ "goal" => 1 }, index["projects"][second_slug]["entity_counts"])
  end

  def test_snapshot_dirs_follow_the_disambiguated_identity
    first_slug = Layout.project_slug(make_dir("one", "app"))
    second_slug = Layout.project_slug(make_dir("two", "app"))
    first_dir = File.join(@root, first_slug, "snapshots")
    second_dir = File.join(@root, second_slug, "snapshots")

    first_store = Rubik::Buffer::SnapshotStore.new(storage_dir: first_dir)
    second_store = Rubik::Buffer::SnapshotStore.new(storage_dir: second_dir)
    snapshot = Rubik::Buffer::Snapshot.new(files: { "a.rb" => "first only" })
    first_store.persist_snapshot(snapshot)

    assert File.exist?(File.join(first_dir, "#{snapshot.id}.zdeflate"))
    refute File.exist?(File.join(second_dir, "#{snapshot.id}.zdeflate")),
           "snapshots must not be shared across projects that share a basename"
    assert_equal 0, second_store.load_snapshots
  end

  def test_store_reads_legacy_layout_and_writes_canonical
    root_dir = make_dir("workspace", "app")
    legacy_slug = Layout.legacy_project_slug(root_dir)
    canonical_slug = Layout.project_slug(root_dir)
    legacy_store = Rubik::Storage::Store.new(root: @root, project: legacy_slug)
    legacy_record = legacy_store.put(type: "goal", title: "legacy goal", body: "old", ref: "legacy-ref")

    store = Rubik::Storage::Store.new(root: @root, project: canonical_slug, legacy_project: legacy_slug)

    assert_equal "legacy goal", store.get(type: "goal", id: legacy_record["id"])["title"]
    assert_equal [legacy_record["id"]], store.list(type: "goal").map(&:id)
    assert_equal legacy_record["id"], store.refs["legacy-ref"]
    assert_equal({ "goal" => 1 }, store.project_summary["entity_counts"])
    refute Dir.exist?(Layout.project_dir(@root, canonical_slug)), "reads must not migrate the legacy directory"

    store.put(type: "goal", title: "new goal")

    canonical_dir = Layout.project_dir(@root, canonical_slug)
    assert Dir.exist?(canonical_dir), "the first write lands in the canonical directory"
    meta = JSON.parse(File.read(Layout.meta_path(canonical_dir)))
    assert_equal legacy_record["id"], meta.dig("refs", "legacy-ref"), "refs are carried into the canonical meta"
    assert_equal 2, meta.dig("counts", "goal")
    assert Dir.exist?(Layout.project_dir(@root, legacy_slug)), "the legacy directory is left untouched"

    fresh = Rubik::Storage::Store.new(root: @root, project: canonical_slug)
    assert_equal 2, fresh.list(type: "goal").size
    assert_equal legacy_record["id"], fresh.get(type: "goal", id: legacy_record["id"])["id"]
  end

  def test_migrate_legacy_project_moves_only_when_canonical_is_absent
    root_dir = make_dir("workspace", "app")
    legacy_slug = Layout.legacy_project_slug(root_dir)
    canonical_slug = Layout.project_slug(root_dir)
    legacy_dir = Layout.project_dir(@root, legacy_slug)
    FileUtils.mkdir_p(File.join(legacy_dir, "store"))
    File.write(File.join(legacy_dir, "store", "meta.json"), "{}")

    moved = Layout.migrate_legacy_project(@root, root_dir)

    assert_equal Layout.project_dir(@root, canonical_slug), moved
    refute Dir.exist?(legacy_dir), "the legacy directory is moved, not copied"
    assert File.exist?(File.join(moved, "store", "meta.json"))
    assert_nil Layout.migrate_legacy_project(@root, root_dir), "a second migration is a no-op"
  end

  def test_migrate_legacy_project_merges_into_a_canonical_dir_created_by_sessions
    root_dir = make_dir("workspace", "app")
    legacy_slug = Layout.legacy_project_slug(root_dir)
    canonical_slug = Layout.project_slug(root_dir)
    legacy_dir = Layout.project_dir(@root, legacy_slug)
    canonical_dir = Layout.project_dir(@root, canonical_slug)
    # First run with absorb_artifacts: the recorder creates sessions/ before
    # the user can run the opt-in migration.
    FileUtils.mkdir_p(File.join(canonical_dir, "sessions"))
    File.write(File.join(canonical_dir, "sessions", "new.jsonl"), "new")
    FileUtils.mkdir_p(File.join(legacy_dir, "store"))
    File.write(File.join(legacy_dir, "store", "meta.json"), "{}")
    FileUtils.mkdir_p(File.join(legacy_dir, "sessions"))
    File.write(File.join(legacy_dir, "sessions", "old.jsonl"), "old")

    assert_equal canonical_dir, Layout.migrate_legacy_project(@root, root_dir)

    assert File.exist?(File.join(canonical_dir, "store", "meta.json")), "legacy store is merged into the existing canonical dir"
    assert File.exist?(File.join(canonical_dir, "sessions", "old.jsonl"))
    assert File.exist?(File.join(canonical_dir, "sessions", "new.jsonl"))
    refute Dir.exist?(File.join(canonical_dir, legacy_slug)), "the legacy dir must not be nested inside canonical"
    refute Dir.exist?(legacy_dir), "a fully merged legacy dir is removed"
    assert_nil Layout.migrate_legacy_project(@root, root_dir), "a second migration is a no-op"
  end

  def test_migrate_legacy_project_keeps_canonical_files_on_conflict
    root_dir = make_dir("workspace", "app")
    legacy_slug = Layout.legacy_project_slug(root_dir)
    canonical_slug = Layout.project_slug(root_dir)
    legacy_dir = Layout.project_dir(@root, legacy_slug)
    canonical_dir = Layout.project_dir(@root, canonical_slug)
    FileUtils.mkdir_p(File.join(legacy_dir, "store"))
    FileUtils.mkdir_p(File.join(canonical_dir, "store"))
    File.write(File.join(legacy_dir, "legacy.txt"), "old")
    File.write(File.join(legacy_dir, "store", "meta.json"), '{"legacy":true}')
    File.write(File.join(canonical_dir, "canonical.txt"), "keep")
    File.write(File.join(canonical_dir, "store", "meta.json"), '{"canonical":true}')

    assert_equal canonical_dir, Layout.migrate_legacy_project(@root, root_dir)

    assert_equal '{"canonical":true}', File.read(File.join(canonical_dir, "store", "meta.json")),
                 "canonical files win a conflict"
    assert File.exist?(File.join(canonical_dir, "legacy.txt")), "non-conflicting legacy files still move"
    assert File.exist?(File.join(legacy_dir, "store", "meta.json")),
           "conflicting legacy files stay behind for the read fallback"
    refute File.exist?(File.join(legacy_dir, "legacy.txt"))
  end

  def test_migrate_legacy_project_never_writes_through_a_child_symlink
    root_dir = make_dir("workspace", "app")
    legacy_dir = Layout.project_dir(@root, Layout.legacy_project_slug(root_dir))
    canonical_dir = Layout.project_dir(@root, Layout.project_slug(root_dir))
    outside = make_dir("outside")
    FileUtils.mkdir_p(File.join(legacy_dir, "store"))
    File.write(File.join(legacy_dir, "store", "meta.json"), "{}")
    FileUtils.mkdir_p(canonical_dir)
    begin
      File.symlink(outside, File.join(canonical_dir, "store"))
    rescue NotImplementedError, SystemCallError
      skip "File.symlink not supported on this platform/privilege level"
    end

    Layout.migrate_legacy_project(@root, root_dir)

    refute File.exist?(File.join(outside, "meta.json")), "the symlink target must not receive legacy files"
    assert File.exist?(File.join(legacy_dir, "store", "meta.json")), "the legacy file stays put"
  end

  def test_migrate_legacy_project_is_inert_for_an_explicit_project
    root_dir = make_dir("workspace", "app")
    config = { "storage" => { "project" => "pinned" } }

    assert_nil Layout.migrate_legacy_project(@root, root_dir, config)
  end

  def test_snapshot_store_loads_legacy_files_and_writes_new_to_canonical
    canonical_dir = make_dir("snapshots", "app-deadbeefcafe")
    legacy_dir = make_dir("snapshots", "app")
    legacy_snapshot = Rubik::Buffer::Snapshot.new(id: "a" * 12, timestamp: 1, created_at: 1.0,
                                                  files: { "a.rb" => "legacy" })
    File.binwrite(File.join(legacy_dir, "#{legacy_snapshot.id}.zdeflate"), legacy_snapshot.compress)

    store = Rubik::Buffer::SnapshotStore.new(storage_dir: canonical_dir, legacy_storage_dir: legacy_dir)
    assert_equal 1, store.load_snapshots
    assert_equal "legacy", store.snapshots.first.files["a.rb"]

    fresh = Rubik::Buffer::Snapshot.new(id: "b" * 12, files: { "a.rb" => "new" })
    store.persist_snapshot(fresh)

    assert File.exist?(File.join(canonical_dir, "#{fresh.id}.zdeflate")),
           "new snapshots are written to the canonical directory"
    refute File.exist?(File.join(legacy_dir, "#{fresh.id}.zdeflate"))
  end

  def test_in_session_rotation_deletes_a_loaded_legacy_snapshot_file
    canonical_dir = make_dir("snapshots", "app-deadbeefcafe")
    legacy_dir = make_dir("snapshots", "app")
    legacy_snapshot = Rubik::Buffer::Snapshot.new(id: "d" * 12, timestamp: 1, created_at: 1.0,
                                                  files: { "a.rb" => "legacy" })
    legacy_path = File.join(legacy_dir, "#{legacy_snapshot.id}.zdeflate")
    File.binwrite(legacy_path, legacy_snapshot.compress)
    store = Rubik::Buffer::SnapshotStore.new(storage_dir: canonical_dir, legacy_storage_dir: legacy_dir,
                                             max_snapshots: 1)
    assert_equal 1, store.load_snapshots

    manager = Rubik::Buffer::Manager.new(root_dir: make_dir("workspace"))
    manager.write("a.rb", "new")
    store.create_snapshot(manager)

    assert_equal 1, store.snapshots.size
    refute File.exist?(legacy_path), "rotation must clean up a loaded legacy file, not only canonical ones"
  end

  def test_snapshot_store_prefers_the_newest_copy_of_a_duplicated_id
    canonical_dir = make_dir("snapshots", "app-deadbeefcafe")
    legacy_dir = make_dir("snapshots", "app")
    id = "c" * 12
    older = Rubik::Buffer::Snapshot.new(id: id, timestamp: 1, created_at: 1.0, files: { "a.rb" => "older" })
    newer = Rubik::Buffer::Snapshot.new(id: id, timestamp: 2, created_at: 2.0, files: { "a.rb" => "newer" })
    File.binwrite(File.join(legacy_dir, "#{id}.zdeflate"), older.compress)
    File.binwrite(File.join(canonical_dir, "#{id}.zdeflate"), newer.compress)

    store = Rubik::Buffer::SnapshotStore.new(storage_dir: canonical_dir, legacy_storage_dir: legacy_dir)

    assert_equal 1, store.load_snapshots, "a duplicated id is loaded once"
    assert_equal "newer", store.snapshots.first.files["a.rb"]
  end

  def test_legacy_absorbed_sessions_are_listed_alongside_canonical
    project_root = make_dir("project", "app")
    storage_root = make_dir("storage")
    home = make_dir("home")
    config = { "storage" => { "root" => storage_root, "absorb_artifacts" => true } }
    canonical = Layout.absorbed_sessions_dir(storage_root, Layout.project_slug(project_root, config))
    legacy = Layout.absorbed_sessions_dir(storage_root, "app")
    FileUtils.mkdir_p([canonical, legacy])
    line = "#{JSON.generate({ 'type' => 'user_turn', 'payload' => { 'content' => 'hi' } })}\n"
    File.binwrite(File.join(canonical, "session_new.jsonl"), line)
    File.binwrite(File.join(legacy, "session_old.jsonl"), line)

    listed = Rubik::Session::Manager.list_sessions(project_root, home, config: config)

    assert_equal ["session_new.jsonl", "session_old.jsonl"].sort, listed.map { |s| s[:name] }.sort
    assert(listed.all? { |s| s[:scope] == :project })
    latest = Rubik::Session::Manager.find_latest_session(project_root, home, config: config)
    assert_includes [File.join(canonical, "session_new.jsonl"), File.join(legacy, "session_old.jsonl")], latest
  end

  def test_legacy_absorbed_transcript_is_resolved_after_the_identity_change
    project_root = make_dir("project", "app")
    storage_root = make_dir("storage")
    canonical_slug = Layout.project_slug(project_root)
    store = Rubik::Storage::Store.new(root: storage_root, project: canonical_slug, legacy_project: "app")
    legacy_path = Layout.absorbed_transcript_path(storage_root, "app", "subagent-1")
    FileUtils.mkdir_p(File.dirname(legacy_path))
    File.write(legacy_path, "{}\n")

    assert_equal legacy_path,
                 Rubik::Orchestrator::Subagent::TranscriptFormatter.resolve(project_root, "subagent-1", storage: store)
    assert_equal Layout.absorbed_transcript_path(storage_root, canonical_slug, "subagent-1"),
                 Rubik::Orchestrator::Subagent::TranscriptFormatter.mint_path(project_root, "subagent-1", storage: store)
  end

  def test_legacy_store_reads_warn_once_per_path
    root = make_dir("storage")
    legacy_store = Rubik::Storage::Store.new(root: root, project: "app")
    legacy_store.put(type: "goal", title: "Legacy goal", body: "body")
    canonical = Rubik::Storage::Store.new(root: root, project: "app-deadbeefcafe", legacy_project: "app")

    warnings = capture_stderr do
      2.times { canonical.list(type: "goal") }
      2.times { canonical.project_summary }
    end

    record_warns = warnings.lines.select { |l| l.include?("reading legacy goal records") }
    meta_warns = warnings.lines.select { |l| l.include?("reading legacy meta") }
    assert_equal 1, record_warns.size
    assert_equal 1, meta_warns.size
  end

  def test_canonical_meta_and_index_do_not_inherit_counts_for_missing_files
    root = make_dir("storage")
    legacy_dir = Layout.project_dir(root, "app")
    FileUtils.mkdir_p(Layout.store_dir(legacy_dir))
    legacy_goal = {
      "id" => "goal.1.aaaaaaaaaaaaaaaa", "type" => "goal", "project" => "app",
      "row" => 1, "hash" => "aaaaaaaaaaaaaaaa", "title" => "G1", "body" => "",
      "tags" => [], "links" => {}, "status" => "active", "version" => 1,
      "created_at" => "2025-01-01T00:00:00Z", "updated_at" => "2025-01-01T00:00:00Z"
    }
    File.binwrite(Layout.entities_path(legacy_dir, "goal"), "#{JSON.generate(legacy_goal)}\n")
    File.binwrite(Layout.meta_path(legacy_dir), JSON.pretty_generate({
                                                                       "counts" => { "goal" => 99, "plan" => 12 },
                                                                       "next_row" => { "goal" => 100, "plan" => 15 },
                                                                       "refs" => {}
                                                                     }))

    canonical = Rubik::Storage::Store.new(root: root, project: "app-deadbeefcafe", legacy_project: "app")
    canonical.put(type: "note", title: "Canonical note", body: "hello")

    meta = JSON.parse(File.read(Layout.meta_path(Layout.project_dir(root, "app-deadbeefcafe"))))
    assert_equal({ "note" => 1 }, meta["counts"])
    assert_equal({ "note" => 1 }, meta["next_row"])

    index = Rubik::Storage::Store.index_snapshot(root)
    assert_equal({ "note" => 1 }, index.dig("projects", "app-deadbeefcafe", "entity_counts"))

    # Effective summary reflects actual legacy rows (1 goal, not stale 99) and omits missing plan.
    assert_equal({ "goal" => 1, "note" => 1 }, canonical.project_summary["entity_counts"])
  end

  def test_snapshot_store_logs_legacy_scan_and_dedupe_when_debug_enabled
    env = snapshot_env("RUBIK_LOG_LEVEL")
    ENV["RUBIK_LOG_LEVEL"] = "debug"
    canonical_dir = make_dir("snapshots", "app-deadbeefcafe")
    legacy_dir = make_dir("snapshots", "app")
    id = "d" * 12
    older = Rubik::Buffer::Snapshot.new(id: id, timestamp: 1, created_at: 1.0, files: { "a.rb" => "older" })
    newer = Rubik::Buffer::Snapshot.new(id: id, timestamp: 2, created_at: 2.0, files: { "a.rb" => "newer" })
    File.binwrite(File.join(legacy_dir, "#{id}.zdeflate"), older.compress)
    File.binwrite(File.join(canonical_dir, "#{id}.zdeflate"), newer.compress)

    store = Rubik::Buffer::SnapshotStore.new(storage_dir: canonical_dir, legacy_storage_dir: legacy_dir)
    logs = capture_stderr { store.load_snapshots }

    assert_includes logs, "snapshot scan: canonical=#{canonical_dir} (1), legacy=#{legacy_dir} (1)"
    assert_includes logs, "reading 1 snapshot(s) from legacy dir #{legacy_dir}"
    assert_includes logs, "snapshot dedupe: dropped #{File.join(legacy_dir, "#{id}.zdeflate")} in favor of #{File.join(canonical_dir, "#{id}.zdeflate")}"
  ensure
    restore_env(env) if env
  end

  private

  def capture_stderr
    old_stderr = $stderr
    io = StringIO.new
    $stderr = io
    yield
    io.string
  ensure
    $stderr = old_stderr
  end
end
