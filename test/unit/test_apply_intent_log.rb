# frozen_string_literal: true

require_relative "../test_helper"

# Issue #811 step 4: a crash-recoverable apply intent log. A multi-file apply
# interrupted by a crash must be recoverable to a consistent on-disk state on
# the next boot (the #146 partial-progress contract made safe, not just
# documented).
class TestApplyIntentLog < Minitest::Test
  BM = Rubik::Buffer::Manager
  Log = Rubik::Buffer::ApplyIntentLog

  def setup
    @root = Dir.mktmpdir("rubik_intent_root")
    @snap_dir = Dir.mktmpdir("rubik_intent_snaps")
    @manager = BM.new(root_dir: @root)
    @store = Rubik::Buffer::SnapshotStore.new(storage_dir: @snap_dir, min_interval: 999_999)
    @manager.snapshot_store = @store
  end

  def teardown
    remove_temp_dir(@root) if @root
    remove_temp_dir(@snap_dir) if @snap_dir
  end

  def test_incomplete_when_begin_has_no_finish
    log = Log.new(@snap_dir)
    log.begin!(["a.rb"], root_dir: @root)
    assert log.incomplete?, "a begin with no finish is an interrupted apply"

    log.finish!
    refute log.incomplete?, "a finish closes the log"
  end

  def test_clean_apply_leaves_a_complete_log_and_no_recovery
    @manager.write("a.rb", "new-a")
    @manager.apply!

    refute Log.new(@snap_dir).incomplete?, "a completed apply marks the log finished"

    restarted = Rubik::Buffer::SnapshotStore.new(storage_dir: @snap_dir)
    restarted.load_snapshots
    refute restarted.recover_interrupted_apply,
           "nothing to recover after a clean apply"
  end

  def test_interrupted_apply_is_recovered_by_rolling_the_snapshot_forward
    @manager.write("a.rb", "new-a")
    @manager.write("b.rb", "new-b")

    original = Rubik::Platform.method(:atomic_write)
    calls = 0
    Rubik::Platform.stub(:atomic_write, lambda { |path, content|
      calls += 1
      raise IOError, "simulated crash mid-apply" if calls == 2

      original.call(path, content)
    }) do
      assert_raises(Rubik::Buffer::ApplyFailedError) { @manager.apply! }
    end

    assert Log.new(@snap_dir).incomplete?, "the crash left the intent log incomplete"
    assert_equal "new-a", File.binread(File.join(@root, "a.rb")), "the first file landed"
    refute File.exist?(File.join(@root, "b.rb")), "the second file never landed"

    # Simulate a process restart: a fresh store over the same root. load_snapshots
    # performs the boot replay (rolls the interrupted apply forward).
    restarted_store = Rubik::Buffer::SnapshotStore.new(storage_dir: @snap_dir)
    restarted_store.load_snapshots

    assert_equal "new-a", File.binread(File.join(@root, "a.rb"))
    assert_equal "new-b", File.binread(File.join(@root, "b.rb")),
                 "recovery completes the intended apply to a consistent state"
    refute Log.new(@snap_dir).incomplete?, "the log is cleared after recovery"
  end
end
