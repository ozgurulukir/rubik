# frozen_string_literal: true

require_relative "../test_helper"

class TestSnapshot < Minitest::Test
  def setup
    @temp_dir = Dir.mktmpdir
    @snap_dir = Dir.mktmpdir
    @manager = Rubik::Buffer::Manager.new(root_dir: @temp_dir)
    @store = Rubik::Buffer::SnapshotStore.new(storage_dir: @snap_dir)
  end

  def teardown
    FileUtils.remove_entry(@temp_dir)
    FileUtils.remove_entry(@snap_dir)
  end

  def test_compress_decompress_roundtrip
    snapshot = Rubik::Buffer::Snapshot.new(files: { "a.rb" => "content" })
    compressed = snapshot.compress
    decompressed = Rubik::Buffer::Snapshot.decompress(compressed)

    assert_equal snapshot.id, decompressed.id
    assert_equal snapshot.files, decompressed.files
  end

  def test_binary_content_survives_compress_decompress
    binary = "\xFF\xFE\x00PNG-data".b
    snapshot = Rubik::Buffer::Snapshot.new(files: { "image.png" => binary })

    restored = Rubik::Buffer::Snapshot.decompress(snapshot.compress)

    assert_equal Encoding::BINARY, restored.files["image.png"].encoding
    assert_equal binary, restored.files["image.png"]
  end

  def test_binary_content_survives_persist_and_restart
    binary = "\xFF\xFE\x00PNG-data".b
    @manager.write("image.png", binary)
    @store.create_snapshot(@manager)
    @manager.write("image.png", "later bytes".b)
    @store.create_snapshot(@manager)

    restarted = Rubik::Buffer::SnapshotStore.new(storage_dir: @snap_dir)
    assert_equal 2, restarted.load_snapshots
    assert_equal binary, restarted.snapshots.first.files["image.png"]

    assert restarted.undo(@manager)
    assert_equal binary, @manager.read("image.png")
  end

  def test_write_undo_cycle
    @manager.write("a.rb", "v1")
    @store.create_snapshot(@manager)

    @manager.write("a.rb", "v2")
    @store.create_snapshot(@manager)
    assert_equal "v2", @manager.read("a.rb")

    assert @store.undo(@manager)
    assert_equal "v1", @manager.read("a.rb")

    assert @store.undo(@manager)
    refute @manager.dirty?
  end

  def test_rollback_to_specific_snapshot
    @manager.write("a.rb", "v1")
    s1 = @store.create_snapshot(@manager)

    @manager.write("a.rb", "v2")
    @store.create_snapshot(@manager)

    @manager.write("a.rb", "v3")
    @store.create_snapshot(@manager)

    assert @store.rollback(s1.id, @manager)
    assert_equal "v1", @manager.read("a.rb")
  end

  def test_undo_to_empty_then_new_snapshot_does_not_resurrect_discarded_edit
    @manager.write("a.rb", "discarded")
    @store.create_snapshot(@manager)

    assert @store.undo(@manager)
    refute @manager.dirty?, "undo must return the buffer to the empty baseline"

    @manager.write("a.rb", "kept")
    @store.create_snapshot(@manager)

    assert @store.undo(@manager)
    refute @manager.dirty?, "undo must not restore the edit discarded before the new snapshot"
  end

  def test_recorded_baseline_is_restored_by_undo
    @manager.write("a.rb", "pending edit")
    @store.record_baseline(@manager)
    @store.create_snapshot(@manager)

    @manager.write("a.rb", "proposed fix")
    assert @store.undo(@manager)
    assert_equal "pending edit", @manager.read("a.rb")
  end

  def test_snapshot_preserves_crlf_bytes
    crlf = "a\r\nb\r\n"
    snapshot = Rubik::Buffer::Snapshot.new(files: { "a.rb" => crlf })

    assert_equal crlf, Rubik::Buffer::Snapshot.decompress(snapshot.compress).files["a.rb"]
  end

  def test_undo_after_restart_loads_persisted_snapshots
    @manager.write("a.rb", "v1")
    first = @store.create_snapshot(@manager)
    @manager.write("a.rb", "v2")
    @store.create_snapshot(@manager)

    # Simulate a restart: fresh manager and store over the same on-disk history.
    restarted_manager = Rubik::Buffer::Manager.new(root_dir: @temp_dir)
    restarted = Rubik::Buffer::SnapshotStore.new(storage_dir: @snap_dir)
    assert_equal 2, restarted.load_snapshots

    assert restarted.undo(restarted_manager)
    assert_equal "v1", restarted_manager.read("a.rb")
    assert restarted.rollback(first.id, restarted_manager)
    assert_equal "v1", restarted_manager.read("a.rb")
  end

  def test_load_snapshots_keeps_persist_order_for_equal_timestamps
    @manager.write("a.rb", "v1")
    @store.create_snapshot(@manager)
    @manager.write("a.rb", "v2")
    @store.create_snapshot(@manager)

    restarted = Rubik::Buffer::SnapshotStore.new(storage_dir: @snap_dir)
    assert_equal 2, restarted.load_snapshots
    manager = Rubik::Buffer::Manager.new(root_dir: @temp_dir)
    assert restarted.undo(manager)
    assert_equal "v1", manager.read("a.rb")
  end

  def test_load_snapshots_skips_corrupt_and_incompatible_files
    @manager.write("a.rb", "v1")
    @store.create_snapshot(@manager)

    File.binwrite(File.join(@snap_dir, "corrupt.zdeflate"), "not deflate")
    File.binwrite(File.join(@snap_dir, "wrong.ext"), "ignored")
    File.binwrite(File.join(@snap_dir, "incompatible.zdeflate"),
                  Zlib::Deflate.deflate(JSON.dump({ "id" => "x", "files" => "not a hash" })))

    restarted = Rubik::Buffer::SnapshotStore.new(storage_dir: @snap_dir)
    _out, err = capture_io { assert_equal 1, restarted.load_snapshots }
    assert_includes err, "skipping unreadable snapshot"
    assert restarted.undo(Rubik::Buffer::Manager.new(root_dir: @temp_dir))
  end

  def test_binary_tagged_valid_utf8_roundtrips
    binary = "café".b
    snapshot = Rubik::Buffer::Snapshot.new(files: { "a.txt" => binary })

    restored = Rubik::Buffer::Snapshot.decompress(snapshot.compress)

    assert_equal Encoding::BINARY, restored.files["a.txt"].encoding
    assert_equal binary, restored.files["a.txt"]
  end

  def test_decompress_rejects_oversized_payload
    huge = "x" * (Rubik::Buffer::Snapshot::MAX_SNAPSHOT_BYTES + 1)
    bomb = Zlib::Deflate.deflate(huge)

    assert_raises(Zlib::DataError) { Rubik::Buffer::Snapshot.decompress(bomb) }
  end

  def test_load_snapshots_skips_bad_created_at_type
    payload = { "id" => "a" * 12, "timestamp" => 1, "created_at" => {}, "files" => {} }
    File.binwrite(File.join(@snap_dir, "bad.zdeflate"), Zlib::Deflate.deflate(JSON.dump(payload)))
    store = Rubik::Buffer::SnapshotStore.new(storage_dir: @snap_dir)

    capture_io { assert_equal 0, store.load_snapshots }
  end

  def test_load_snapshots_rejects_traversal_id
    payload = { "id" => "../victim", "timestamp" => 1, "created_at" => 1.0, "files" => { "a.rb" => "x" } }
    File.binwrite(File.join(@snap_dir, "evil.zdeflate"), Zlib::Deflate.deflate(JSON.dump(payload)))
    victim = File.join(File.dirname(@snap_dir), "victim.zdeflate")
    File.write(victim, "keep")
    store = Rubik::Buffer::SnapshotStore.new(storage_dir: @snap_dir)

    capture_io { assert_equal 0, store.load_snapshots }
    assert_equal "keep", File.read(victim)
  ensure
    File.delete(victim) if victim && File.exist?(victim)
  end

  def test_rotation_ignores_unsafe_snapshot_ids
    victim = File.join(File.dirname(@snap_dir), "victim.zdeflate")
    File.write(victim, "keep")
    store = Rubik::Buffer::SnapshotStore.new(storage_dir: @snap_dir, max_snapshots: 1)
    store.snapshots << Rubik::Buffer::Snapshot.new(id: "../victim", files: {})
    store.snapshots << Rubik::Buffer::Snapshot.new(id: "a" * 12, files: {})
    store.instance_variable_set(:@current_index, 1)

    store.send(:rotate_expired_snapshots)

    assert_equal "keep", File.read(victim)
  ensure
    File.delete(victim) if victim && File.exist?(victim)
  end

  def test_load_snapshots_deletes_files_beyond_cap
    5.times do |i|
      snapshot = Rubik::Buffer::Snapshot.new(id: format("%012x", i + 1), timestamp: i, created_at: i.to_f,
                                             files: { "a.rb" => "v#{i}" })
      File.binwrite(File.join(@snap_dir, "#{snapshot.id}.zdeflate"), snapshot.compress)
    end
    store = Rubik::Buffer::SnapshotStore.new(storage_dir: @snap_dir, max_snapshots: 3)

    assert_equal 3, store.load_snapshots
    assert_equal 3, Dir.glob(File.join(@snap_dir, "*.zdeflate")).size
  end

  def test_default_storage_dir_uses_platform_home_dir
    fake_home = Dir.mktmpdir
    Rubik::Platform.stub(:home_dir, fake_home) do
      store = Rubik::Buffer::SnapshotStore.new

      assert_equal File.join(fake_home, ".rubik", "snapshots", "default"), store.storage_dir
    end
  ensure
    FileUtils.remove_entry(fake_home) if fake_home && File.directory?(fake_home)
  end

  # Issue #589: debounced stores coalesce rapid edits into at most one
  # deflate+disk persist per interval — while undo keeps every step, because
  # undo runs from the in-memory snapshot list, never from the files.
  def test_debounce_coalesces_disk_persists_but_keeps_undo_steps
    store = Rubik::Buffer::SnapshotStore.new(storage_dir: @snap_dir, min_interval: 60.0)
    @manager.snapshot_store = store

    @manager.write("a.rb", "v1")
    assert_equal 1, Dir.children(@snap_dir).size, "the first persist always lands"

    @manager.write("a.rb", "v2")
    assert_equal 2, store.snapshots.size
    assert_equal 1, Dir.children(@snap_dir).size, "a persist inside the debounce window is skipped"

    # Undo granularity is preserved even though the second persist was
    # debounced away.
    assert store.undo(@manager)
    assert_equal "v1", @manager.read("a.rb")
  end

  def test_retention_cap_rotates_old_snapshots_and_files
    store = Rubik::Buffer::SnapshotStore.new(storage_dir: @snap_dir, max_snapshots: 3)
    @manager.snapshot_store = store

    5.times { |i| @manager.write("a.rb", "v#{i}") }

    assert_equal 3, store.snapshots.size, "snapshots beyond the cap are rotated away"

    files = Dir.children(@snap_dir).sort
    assert_equal 3, files.size, "rotated snapshot files are deleted from disk"

    # Undo still walks the retained history in order.
    assert store.undo(@manager)
    assert_equal "v3", @manager.read("a.rb")
    assert store.undo(@manager)
    assert_equal "v2", @manager.read("a.rb")
  end

  # Issue #811 step 3: apply! must force a synchronous snapshot that bypasses
  # the #589 debounce, so an interrupted apply still has a restore point.
  def test_apply_forces_a_snapshot_bypassing_the_debounce
    store = Rubik::Buffer::SnapshotStore.new(storage_dir: @snap_dir, min_interval: 999_999)
    @manager.snapshot_store = store
    @manager.write("a.rb", "v1")
    store.create_snapshot(@manager) # first persist lands
    @manager.write("a.rb", "v2")
    store.create_snapshot(@manager) # debounced away
    files_before = Dir.children(@snap_dir).size

    @manager.apply!

    assert_operator Dir.children(@snap_dir).size, :>, files_before,
                    "apply! takes a synchronous pre-apply snapshot despite the active debounce window"
  end

  def test_pre_apply_snapshot_exists_even_when_apply_is_interrupted
    store = Rubik::Buffer::SnapshotStore.new(storage_dir: @snap_dir, min_interval: 999_999)
    @manager.snapshot_store = store
    @manager.write("a.rb", "v1")

    Rubik::Platform.stub(:atomic_write, ->(*_a, **_k) { raise IOError, "simulated crash" }) do
      assert_raises(Rubik::Buffer::ApplyFailedError) { @manager.apply! }
    end

    refute_empty Dir.children(@snap_dir),
                 "a pre-apply snapshot exists even though the apply was interrupted immediately"
  end
end
