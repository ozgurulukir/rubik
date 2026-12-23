# frozen_string_literal: true

require "json"
require_relative "../test_helper"

# Issue #811 step 4: a crash-recoverable apply intent log. A multi-file apply
# interrupted by a hard crash must be recoverable to a consistent on-disk state
# on the next boot (the #146 partial-progress contract made safe, not just
# documented). Ruby-level failures finish the log in an ensure; only a real
# process death (simulated with fork + exit!) leaves it incomplete.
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

  # Runs the block in a child process that die()s (skipping ensure blocks) on
  # the call_index-th atomic_write, simulating a hard crash mid-apply.
  def crash_apply_after(call_index)
    skip "fork is unavailable on this platform" unless Process.respond_to?(:fork)

    original = Rubik::Platform.method(:atomic_write)
    pid = Process.fork do
      calls = 0
      Rubik::Platform.define_singleton_method(:atomic_write) do |path, content|
        calls += 1
        exit!(0) if calls == call_index

        original.call(path, content)
      end
      yield
      exit!(0)
    end
    Process.wait(pid)
  end

  def fresh_store
    Rubik::Buffer::SnapshotStore.new(storage_dir: @snap_dir).tap(&:load_snapshots)
  end

  def test_incomplete_when_begin_has_no_finish
    log = Log.new(@snap_dir)
    log.begin!(["a.rb"], root_dir: @root, snapshot_id: "abc123abc123")
    assert log.incomplete?, "a begin with no finish is an interrupted apply"
    assert_equal "abc123abc123", log.snapshot_id

    log.finish!
    refute log.incomplete?, "a finish closes the log"
  end

  def test_clean_apply_leaves_a_complete_log_and_no_recovery
    @manager.write("a.rb", "new-a")
    @manager.apply!

    refute Log.new(@snap_dir).incomplete?, "a completed apply marks the log finished"
    refute fresh_store.recover_interrupted_apply, "nothing to recover after a clean apply"
  end

  def test_ruby_level_failure_finishes_the_log_so_boot_does_not_replay
    @manager.write("a.rb", "new-a")
    @manager.write("b.rb", "new-b")

    Rubik::Platform.stub(:atomic_write, ->(*_a, **_k) { raise IOError, "disk filled" }) do
      assert_raises(Rubik::Buffer::ApplyFailedError) { @manager.apply! }
    end

    refute Log.new(@snap_dir).incomplete?,
           "a caught write failure must not trigger an unattended apply on the next boot"
  end

  def test_hard_crash_mid_apply_is_recovered_on_next_boot
    @manager.write("a.rb", "new-a")
    @manager.write("b.rb", "new-b")

    crash_apply_after(2) { @manager.apply! } # a.rb lands, crash before b.rb

    assert Log.new(@snap_dir).incomplete?, "the hard crash left the intent log incomplete"
    assert_equal "new-a", File.binread(File.join(@root, "a.rb")), "the first file landed"
    refute File.exist?(File.join(@root, "b.rb")), "the second file never landed"

    fresh_store.recover_interrupted_apply

    assert_equal "new-a", File.binread(File.join(@root, "a.rb"))
    assert_equal "new-b", File.binread(File.join(@root, "b.rb")),
                 "recovery completes the intended apply to a consistent state"
    refute Log.new(@snap_dir).incomplete?, "the log is cleared after recovery"
  end

  def test_recovery_only_writes_the_targeted_paths
    @manager.write("a.rb", "new-a")
    @manager.write("b.rb", "new-b")

    crash_apply_after(1) { @manager.apply!(["a.rb"]) } # crash before a.rb

    fresh_store.recover_interrupted_apply

    assert_equal "new-a", File.binread(File.join(@root, "a.rb")), "the targeted file is completed"
    refute File.exist?(File.join(@root, "b.rb")),
           "a dirty file that was not targeted must not be written by recovery"
  end

  def test_recovery_does_not_clobber_a_conflict_skipped_file
    write_disk("a.rb", "base")
    @manager.write("a.rb", "buffered-a")            # baseline = base
    write_disk("a.rb", "external change")           # external modification
    @manager.write("b.rb", "buffered-b")            # second file to crash on

    crash_apply_after(1) { @manager.apply! }        # a.rb is skipped (conflict), crash on b.rb

    assert_equal "external change", File.binread(File.join(@root, "a.rb")),
                 "the conflicting write was skipped"
    fresh_store.recover_interrupted_apply

    assert_equal "external change", File.binread(File.join(@root, "a.rb")),
                 "recovery must never overwrite the external modification a skip preserved"
    assert_equal "buffered-b", File.binread(File.join(@root, "b.rb"))
  end

  def test_recovery_rejects_traversal_outside_the_root
    # Craft a snapshot whose files include a traversal key, so the guard — not
    # a "not in snapshot" skip — is what rejects the write.
    store = Rubik::Buffer::SnapshotStore.new(storage_dir: @snap_dir)
    snapshot = Rubik::Buffer::Snapshot.new(files: { "../escape.rb" => "evil", "a.rb" => "intended-a" })
    store.send(:persist_snapshot, snapshot)

    intent_path = File.join(@snap_dir, Log::FILE)
    record = { "op" => "begin", "paths" => ["../escape.rb", "a.rb"],
               "root_dir" => @root, "snapshot_id" => snapshot.id, "pid" => Process.pid }
    File.write(intent_path, "#{JSON.generate(record)}\n")

    fresh_store.recover_interrupted_apply

    assert_equal "intended-a", File.binread(File.join(@root, "a.rb")), "the in-root file is written"
    refute File.exist?(File.expand_path("../escape.rb", @root)),
           "a traversal path must be rejected, never written outside the root"
  end

  def test_recovery_rejects_virtual_rubik_uri_keys
    store = Rubik::Buffer::SnapshotStore.new(storage_dir: @snap_dir)
    virtual = "rubik:/storage/kilim/note/id"
    snapshot = Rubik::Buffer::Snapshot.new(files: { virtual => "evil", "a.rb" => "intended-a" })
    store.send(:persist_snapshot, snapshot)

    intent_path = File.join(@snap_dir, Log::FILE)
    record = { "op" => "begin", "paths" => [virtual, "a.rb"],
               "root_dir" => @root, "snapshot_id" => snapshot.id, "pid" => Process.pid }
    File.write(intent_path, "#{JSON.generate(record)}\n")

    fresh_store.recover_interrupted_apply

    assert_equal "intended-a", File.binread(File.join(@root, "a.rb"))
    refute File.exist?(File.join(@root, "rubik:")), "recovery must not materialise a rubik: directory"
  end

  def test_safe_recovery_path_rejects_absolute_and_parent_paths
    store = Rubik::Buffer::SnapshotStore.new(storage_dir: @snap_dir)

    refute store.send(:safe_recovery_path?, "../escape.rb", @root)
    refute store.send(:safe_recovery_path?, "/etc/passwd", @root)
    refute store.send(:safe_recovery_path?, "rubik:/storage/kilim/note/id", @root)
    refute store.send(:safe_recovery_path?, "file://rubik://storage/x", @root)
    refute store.send(:safe_recovery_path?, "rubik:", @root)
    refute store.send(:safe_recovery_path?, "C:rubik:/storage/x", @root)
    refute store.send(:safe_recovery_path?, " rubik:/storage/x", @root)
    refute store.send(:safe_recovery_path?, ".env", @root)
    refute store.send(:safe_recovery_path?, ".git/config", @root)
    assert store.send(:safe_recovery_path?, "a.rb", @root)
  end

  def test_apply_transaction_rechecks_containment_after_mkdir
    skip "symlinks are unavailable on this platform" if Rubik::Platform.windows?

    outside = Dir.mktmpdir("rubik_toctou_outside")
    begin
      @manager.write("sub/target.rb", "payload")
      sub_dir = File.join(@root, "sub")
      original_mkdir = FileUtils.method(:mkdir_p)
      swapped = false
      FileUtils.stub(:mkdir_p, lambda { |path, *args, **kwargs|
        if !swapped && File.expand_path(path) == File.expand_path(sub_dir)
          swapped = true
          File.symlink(outside, sub_dir)
        else
          original_mkdir.call(path, *args, **kwargs)
        end
      }) do
        err = assert_raises(Rubik::Buffer::ApplyFailedError) { @manager.apply! }
        assert_equal :containment_blocked, err.kind
      end
      refute File.exist?(File.join(outside, "target.rb"))
    ensure
      remove_temp_dir(outside)
    end
  end

  def test_missing_snapshot_id_is_not_recovered
    @manager.write("a.rb", "intended-a")
    @manager.snapshot_store.create_snapshot(@manager, force: true)
    intent_path = File.join(@snap_dir, Log::FILE)
    record = { "op" => "begin", "paths" => ["a.rb"], "root_dir" => @root,
               "snapshot_id" => nil, "pid" => Process.pid }
    File.write(intent_path, "#{JSON.generate(record)}\n")

    refute fresh_store.recover_interrupted_apply, "no restore point means no replay"
    refute File.exist?(File.join(@root, "a.rb"))
    refute File.exist?(intent_path), "the unrecoverable log is cleared"
  end

  # Issue #828: a branch manager's store is scoped per instance under
  # ".../snapshots/<slug>/branches/<id>" (supervisor wiring). The recovery
  # contract is the root manager's: a hard crash mid-apply is replayed by the
  # boot-path load_snapshots of a fresh store over the same directory.
  def test_branch_scoped_manager_crash_is_recovered_via_boot_load
    branch_dir = File.join(@snap_dir, "branches", "subagent-1")
    @manager.snapshot_store = Rubik::Buffer::SnapshotStore.new(storage_dir: branch_dir, min_interval: 999_999)

    @manager.write("a.rb", "new-a")
    @manager.write("b.rb", "new-b")

    crash_apply_after(2) { @manager.apply! } # a.rb lands, crash before b.rb

    log = Log.new(branch_dir)
    assert log.incomplete?, "the hard crash left the branch intent log incomplete"
    assert_equal "new-a", File.binread(File.join(@root, "a.rb"))
    refute File.exist?(File.join(@root, "b.rb")), "the second file never landed"

    Rubik::Buffer::SnapshotStore.new(storage_dir: branch_dir).tap(&:load_snapshots)

    assert_equal "new-b", File.binread(File.join(@root, "b.rb")),
                 "load_snapshots completes the interrupted branch apply to a consistent state"
    refute log.incomplete?, "recovery clears the branch log"

    @manager.write("c.rb", "new-c")
    @manager.apply!
    refute log.incomplete?, "the next branch apply! leaves a clean (finished) log"
  end

  # Issue #828 degrade path: a manager constructed with NO snapshot_store
  # (fully headless embedders) still applies — plain atomic writes, no
  # intent log, nothing to recover.
  def test_manager_without_snapshot_store_applies_plainly
    bare = BM.new(root_dir: @root)
    assert_nil bare.snapshot_store

    bare.write("plain.rb", "plain-content")
    assert_equal ["plain.rb"], bare.apply!
    assert_equal "plain-content", File.binread(File.join(@root, "plain.rb")),
                 "a manager without a store still applies"
    refute File.exist?(File.join(@snap_dir, Log::FILE)), "no intent log is written without a store"
  end

  private

  def write_disk(path, content)
    full = File.join(@root, path)
    FileUtils.mkdir_p(File.dirname(full))
    File.binwrite(full, content)
  end
end
