# frozen_string_literal: true

require_relative "../test_helper"

class TestBufferContentBoundaries < Minitest::Test
  def setup
    @temp_dir = Dir.mktmpdir("rubik_buffer_boundaries")
    @manager = Rubik::Buffer::Manager.new(root_dir: @temp_dir)
    @snap_dir = Dir.mktmpdir("rubik_snapshot_boundaries")
  end

  def teardown
    remove_temp_dir(@temp_dir)
    remove_temp_dir(@snap_dir)
  end

  def test_read_returns_a_copy_that_cannot_mutate_buffered_content
    @manager.write("a.txt", +"hello")

    returned = @manager.read("a.txt")
    returned.replace("MUTATED")

    assert_equal "hello", @manager.read("a.txt")
  end

  def test_snapshot_state_values_cannot_mutate_buffered_content
    @manager.write("a.txt", +"original")

    state = @manager.snapshot_state
    state["a.txt"].replace("MUTATED")

    assert_equal "original", @manager.read("a.txt")
  end

  def test_restore_snapshot_state_copies_content_into_the_buffer
    @manager.write("a.txt", "original")
    state = { "a.txt" => +"restored" }

    @manager.restore_snapshot_state(state)
    state["a.txt"].replace("MUTATED")

    assert_equal "restored", @manager.read("a.txt")
  end

  def test_write_rejects_non_string_content
    error = assert_raises(ArgumentError) { @manager.write("a.txt", { "a" => 1 }) }

    assert_includes error.message, "must be a String"
    refute @manager.dirty?
  end

  def test_compress_rejects_payloads_beyond_the_restore_bound
    oversized = Rubik::Buffer::Snapshot.new(files: { "big.txt" => "x" * (Rubik::Buffer::Snapshot::MAX_SNAPSHOT_BYTES + 1) })

    error = assert_raises(Zlib::DataError) { oversized.compress }

    assert_includes error.message, "snapshot exceeds"
  end

  def test_oversized_snapshot_is_kept_for_undo_but_not_persisted
    store = Rubik::Buffer::SnapshotStore.new(storage_dir: @snap_dir)
    snapshot = Rubik::Buffer::Snapshot.new(files: { "big.txt" => "x" * (Rubik::Buffer::Snapshot::MAX_SNAPSHOT_BYTES + 1) })

    _out, err = capture_io { refute store.persist_snapshot(snapshot) }

    assert_includes err, "snapshot not persisted"
    assert_empty Dir.glob(File.join(@snap_dir, "*.zdeflate"))
  end
end
