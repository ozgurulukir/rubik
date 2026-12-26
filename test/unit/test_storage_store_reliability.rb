# frozen_string_literal: true

require_relative "../test_helper"

# Rubik::Storage::Store — cross-process durability of the read-modify-write
# cycle: concurrent writers, corrupt-row quarantine, and best-effort index.
class TestStorageStoreReliability < Minitest::Test
  def setup
    @root = Dir.mktmpdir("rubik_store_reliability")
    @store = Rubik::Storage::Store.new(root: @root, project: "reliability")
  end

  def teardown
    remove_temp_dir(@root)
  end

  def test_concurrent_processes_keep_every_row_and_consistent_counts
    skip "fork is unavailable on this platform" unless Process.respond_to?(:fork)

    pids = 4.times.map do
      Process.fork do
        writer = Rubik::Storage::Store.new(root: @root, project: "reliability")
        10.times { |i| writer.put(type: "note", title: "p#{Process.pid}-#{i}") }
        exit! 0
      end
    end
    pids.each { |pid| Process.wait(pid) }

    assert_equal 40, @store.list(type: "note").size,
                 "each process must keep all of its rows — no whole-file overwrite"
    meta = JSON.parse(File.read(Rubik::Storage::Layout.meta_path(@store.project_dir)))
    assert_equal 40, meta.dig("counts", "note")
    assert_equal 40, meta.dig("next_row", "note")
  end

  def test_malformed_rows_are_quarantined_before_the_next_rewrite
    @store.put(type: "note", title: "healthy")
    path = Rubik::Storage::Layout.entities_path(@store.project_dir, "note")
    File.open(path, "a") { |f| f.puts "{broken json" }
    File.utime(0, Time.now + 3, path)

    @store.put(type: "note", title: "second")

    corrupt = "#{path}.corrupt"
    assert File.exist?(corrupt), "the bad line must survive outside the rewritten file"
    assert_includes File.read(corrupt), "{broken json"
    refute_includes File.read(path), "{broken json"
    assert_equal 2, @store.list(type: "note").size
  end

  def test_index_write_failure_does_not_raise_after_the_row_is_committed
    original = Rubik::Platform.method(:atomic_write)
    index_path = Rubik::Storage::Layout.index_path(@root)

    Rubik::Platform.stub(:atomic_write, lambda { |path, *args|
      raise IOError, "index disk full" if path == index_path

      original.call(path, *args)
    }) do
      record = @store.put(type: "note", title: "committed anyway")
      assert_equal 1, record["row"]
    end

    assert_equal "committed anyway", @store.get(type: "note", id: "1")["title"],
                 "a secondary index failure must not fail the caller after commit"
  end

  def test_corrupt_index_shape_does_not_break_a_put
    File.write(Rubik::Storage::Layout.index_path(@root), JSON.generate("projects" => "not-a-hash"))

    record = @store.put(type: "note", title: "survives corrupt index")

    assert_equal 1, record["row"]
    snapshot = Rubik::Storage::Store.index_snapshot(@root)
    assert_instance_of Hash, snapshot["projects"]
    assert_equal({ "note" => 1 }, snapshot["projects"][@store.project]["entity_counts"])
  end

  # The allocator cursor commits before rows, so a crash between the two writes
  # leaves counts behind the rows; the next put re-derives them from disk.
  def test_crash_between_meta_and_records_heals_counts_on_next_put
    original = Rubik::Platform.method(:atomic_write)
    records_path = Rubik::Storage::Layout.entities_path(@store.project_dir, "note")

    Rubik::Platform.stub(:atomic_write, lambda { |path, *args|
      raise IOError, "crash before records write" if path == records_path

      original.call(path, *args)
    }) do
      assert_raises(IOError) { @store.put(type: "note", title: "never landed") }
    end

    # Restart with a fresh store over the same root and put again.
    restarted = Rubik::Storage::Store.new(root: @root, project: "reliability")
    restarted.put(type: "note", title: "after recovery")

    meta = JSON.parse(File.read(Rubik::Storage::Layout.meta_path(restarted.project_dir)))
    assert_equal 1, meta.dig("counts", "note"),
                 "counts are re-derived from the record set after the crash, not trusted from meta"
    assert_equal 1, restarted.list(type: "note").size
    assert_equal "after recovery", restarted.list(type: "note").first["title"]
  end

  # A crash before rows land must not publish counts for uncommitted rows.
  def test_crash_between_meta_and_records_never_publishes_ahead_counts
    original = Rubik::Platform.method(:atomic_write)
    records_path = Rubik::Storage::Layout.entities_path(@store.project_dir, "note")

    Rubik::Platform.stub(:atomic_write, lambda { |path, *args|
      raise IOError, "crash before records write" if path == records_path

      original.call(path, *args)
    }) do
      assert_raises(IOError) { @store.put(type: "note", title: "never landed") }
    end

    meta_path = Rubik::Storage::Layout.meta_path(@store.project_dir)
    if File.exist?(meta_path)
      meta = JSON.parse(File.read(meta_path))
      assert_nil meta.dig("counts", "note"),
                 "the pre-commit meta must not claim a row that is not on disk"
    end
    assert_empty @store.list(type: "note"), "no row may be visible after the crash"
    assert_empty @store.project_summary["entity_counts"], "summary must not report phantom rows"

    restarted = Rubik::Storage::Store.new(root: @root, project: "reliability")
    assert_empty restarted.project_summary["entity_counts"]
    restarted.put(type: "note", title: "after recovery")
    assert_equal({ "note" => 1 }, restarted.project_summary["entity_counts"])
    meta = JSON.parse(File.read(Rubik::Storage::Layout.meta_path(restarted.project_dir)))
    assert_equal 1, meta.dig("counts", "note")
    snapshot = Rubik::Storage::Store.index_snapshot(@root)
    assert_equal({ "note" => 1 }, snapshot["projects"][restarted.project]["entity_counts"])
  end

  # Readers and the next write derive counts from rows, not a stale counter.
  def test_stale_counts_are_derived_from_rows_before_readers_project_them
    @store.put(type: "note", title: "one")
    meta_path = Rubik::Storage::Layout.meta_path(@store.project_dir)
    meta = JSON.parse(File.read(meta_path))
    meta["counts"] = { "note" => 5, "goal" => 9 }
    File.write(meta_path, JSON.generate(meta))

    assert_equal({ "note" => 1 }, @store.project_summary["entity_counts"])

    @store.put(type: "note", title: "two")
    meta = JSON.parse(File.read(meta_path))
    assert_equal({ "note" => 2 }, meta["counts"])
  end

  def test_put_parses_each_untouched_record_file_at_most_once
    @store.put(type: "note", title: "note-0")
    @store.put(type: "goal", title: "goal-0")
    @store.put(type: "memory", title: "memory-0")
    records = @store.instance_variable_get(:@records)
    records.clear_cache

    parse_counts = Hash.new(0)
    records.define_singleton_method(:parse_records_file) do |path|
      parse_counts[File.basename(path)] += 1
      super(path)
    end

    @store.put(type: "note", title: "note-1")

    ["goal", "memory"].each do |untouched|
      assert_equal 1, parse_counts["#{untouched}.jsonl"], "an untouched file must be parsed once with a cold cache"
    end
  end

  def test_corrupt_meta_is_quarantined_and_logged_before_a_rewrite
    meta_path = Rubik::Storage::Layout.meta_path(@store.project_dir)
    FileUtils.mkdir_p(File.dirname(meta_path))
    File.write(meta_path, "{oops")

    _out, err = capture_io { @store.put(type: "note", title: "after corruption") }

    assert File.exist?("#{meta_path}.corrupt"), "the corrupt bytes must be preserved"
    assert_includes File.read("#{meta_path}.corrupt"), "{oops"
    assert_includes err, "corrupt meta.json"
    assert_equal 1, @store.list(type: "note").size
  end

  def test_non_object_meta_json_is_quarantined_and_degraded_like_a_parse_error
    meta_path = Rubik::Storage::Layout.meta_path(@store.project_dir)
    FileUtils.mkdir_p(File.dirname(meta_path))
    File.write(meta_path, "[]")

    record = nil
    _out, err = capture_io { record = @store.put(type: "note", title: "survives array meta") }

    assert_equal 1, record["row"],
                 "a valid-JSON non-object meta must not wedge every subsequent put"
    assert File.exist?("#{meta_path}.corrupt"), "the non-object bytes must be preserved"
    assert_includes File.read("#{meta_path}.corrupt"), "[]"
    assert_includes err, "non-object meta.json"
    assert_equal 1, @store.list(type: "note").size
  end

  def test_null_meta_json_degrades_and_ref_counts_rebuild
    meta_path = Rubik::Storage::Layout.meta_path(@store.project_dir)
    FileUtils.mkdir_p(File.dirname(meta_path))
    File.write(meta_path, "null")

    _out, _err = capture_io { @store.put(type: "note", title: "survives null meta") }

    summary = @store.project_summary
    assert_equal({ "note" => 1 }, summary["entity_counts"])
    assert_equal 1, @store.list(type: "note").size
  end

  def test_read_paths_do_not_quarantine_non_object_meta
    meta_path = Rubik::Storage::Layout.meta_path(@store.project_dir)
    FileUtils.mkdir_p(File.dirname(meta_path))
    File.write(meta_path, "42")

    @store.project_summary

    refute File.exist?("#{meta_path}.corrupt"), "a read must not mutate the filesystem"
  end

  def test_delete_crash_at_meta_write_keeps_the_row_and_the_alias_resolvable
    @store.put(type: "note", title: "doomed", ref: "myalias")
    meta_path = Rubik::Storage::Layout.meta_path(@store.project_dir)
    original = Rubik::Platform.method(:atomic_write)

    Rubik::Platform.stub(:atomic_write, lambda { |path, *args|
      raise IOError, "crash at save_meta" if path == meta_path

      original.call(path, *args)
    }) do
      assert_raises(IOError) { @store.delete(type: "note", id: "1") }
    end

    assert_equal 1, @store.list(type: "note").size,
                 "the row must be written away only AFTER meta commits — a crash must not strand a dangling ref"
    assert_equal "doomed", @store.get(type: "note", id: "myalias")&.dig("title"),
                 "the alias must stay resolvable after a mid-delete crash"
  end

  def test_delete_derives_counts_from_the_remaining_records
    @store.put(type: "note", title: "one")
    @store.put(type: "note", title: "two")
    meta_path = Rubik::Storage::Layout.meta_path(@store.project_dir)
    meta = JSON.parse(File.read(meta_path))
    meta["counts"]["note"] = 5 # pre-existing drift (e.g. from an earlier crash window)
    File.write(meta_path, JSON.generate(meta))

    @store.delete(type: "note", id: "1")

    counts = JSON.parse(File.read(meta_path)).dig("counts", "note")
    assert_equal 1, counts, "delete must re-derive the count from the rows that remain"
  end

  def test_failed_records_write_does_not_commit_refs_or_next_row
    @store.put(type: "note", title: "initial")
    original = Rubik::Platform.method(:atomic_write)
    records_path = Rubik::Storage::Layout.entities_path(@store.project_dir, "note")

    Rubik::Platform.stub(:atomic_write, lambda { |path, *args|
      raise IOError, "records write failed" if path == records_path

      original.call(path, *args)
    }) do
      assert_raises(IOError) { @store.put(type: "note", title: "never landed", ref: "orphan-ref") }
    end

    meta = JSON.parse(File.read(Rubik::Storage::Layout.meta_path(@store.project_dir)))
    assert_equal 1, meta.dig("next_row", "note"), "next_row must not advance when write_records fails"
    refute_includes meta.fetch("refs", {}).keys, "orphan-ref", "refs must not commit when write_records fails"
    assert_nil @store.get(type: "note", id: "orphan-ref")
    assert_equal 1, @store.list(type: "note").size
  end

  def test_put_derives_counts_from_the_remaining_records
    @store.put(type: "note", title: "one")
    meta_path = Rubik::Storage::Layout.meta_path(@store.project_dir)
    meta = JSON.parse(File.read(meta_path))
    meta["counts"]["note"] = 5 # stale counter from a crash after save_meta
    File.write(meta_path, JSON.generate(meta))

    @store.put(type: "note", title: "two")

    counts = JSON.parse(File.read(meta_path)).dig("counts", "note")
    assert_equal 2, counts, "put must re-derive the count from the rows on disk"
  end

  def test_type_row_shaped_ref_names_are_rejected
    record = @store.put(type: "note", title: "aliased")

    error = assert_raises(ArgumentError) { @store.set_ref("memory.7", record["id"]) }
    assert_includes error.message, "type.row"

    assert_raises(ArgumentError) { @store.put(type: "note", title: "again", ref: "wiki.12") }

    @store.set_ref("myalias", record["id"])
    assert_equal "aliased", @store.get(type: "note", id: "myalias")&.dig("title"),
                 "legit aliases must keep resolving after the type.row rejection"
  end

  def test_symlinked_index_lock_fails_before_any_row_is_committed
    skip "File::NOFOLLOW is POSIX-only" unless defined?(File::NOFOLLOW)

    lock_path = File.join(@root, "index.json.lock")
    target = File.join(@root, "victim.lock")
    File.write(target, "original")
    File.symlink(target, lock_path)

    assert_raises(Errno::ELOOP) { @store.put(type: "note", title: "never written") }
    assert_empty @store.list(type: "note"), "the failure must precede the commit, so a retry cannot duplicate a row"
    assert_equal "original", File.read(target)
  end

  def test_non_symlink_index_lock_failure_is_best_effort
    index_dir = File.dirname(Rubik::Storage::Layout.index_path(@root))
    original = FileUtils.method(:mkdir_p)

    FileUtils.stub(:mkdir_p, lambda { |path, *args, **kwargs|
      raise Errno::EACCES, path.to_s if File.expand_path(path.to_s) == File.expand_path(index_dir)

      original.call(path, *args, **kwargs)
    }) do
      record = @store.put(type: "note", title: "committed despite bad index dir")
      assert_equal 1, record["row"]
    end

    assert_equal "committed despite bad index dir", @store.get(type: "note", id: "1")["title"]
  end

  def test_read_paths_do_not_quarantine_corrupt_meta
    meta_path = Rubik::Storage::Layout.meta_path(@store.project_dir)
    FileUtils.mkdir_p(File.dirname(meta_path))
    File.write(meta_path, "{oops")

    @store.project_summary

    refute File.exist?("#{meta_path}.corrupt"), "a read must not mutate the filesystem"

    _out, _err = capture_io { @store.put(type: "note", title: "after corruption") }
    assert File.exist?("#{meta_path}.corrupt"), "a write path still preserves the corrupt bytes"
  end

  def test_unquarantinable_rows_abort_the_rewrite
    @store.put(type: "note", title: "healthy")
    path = Rubik::Storage::Layout.entities_path(@store.project_dir, "note")
    File.open(path, "a") { |f| f.puts "{broken json" }
    File.utime(0, Time.now + 3, path)
    original = File.method(:open)

    File.stub(:open, lambda { |p, *args, **kwargs, &block|
      raise Errno::EACCES, p.to_s if p.to_s.end_with?(".corrupt")

      original.call(p, *args, **kwargs, &block)
    }) do
      assert_raises(Errno::EACCES) { @store.put(type: "note", title: "second") }
    end

    assert_includes File.read(path), "{broken json", "unbacked-up rows must survive"
    assert_equal 1, @store.list(type: "note").size
  end

  def test_unreadable_index_does_not_drop_other_project_entries
    @store.put(type: "note", title: "one")
    index_path = Rubik::Storage::Layout.index_path(@root)
    snapshot = JSON.parse(File.read(index_path))
    snapshot["projects"]["other"] = {
      "path" => File.join(@root, "other"), "entity_counts" => { "note" => 7 },
      "created_at" => "then", "updated_at" => "then"
    }
    File.write(index_path, JSON.generate(snapshot))
    original = File.method(:read)

    File.stub(:read, lambda { |p, *args, **kwargs|
      raise Errno::EACCES, p.to_s if File.expand_path(p.to_s) == File.expand_path(index_path)

      original.call(p, *args, **kwargs)
    }) do
      @store.put(type: "note", title: "two")
    end

    after = JSON.parse(File.read(index_path))
    assert after["projects"].key?("other"), "an unreadable index must not be rewritten from an empty snapshot"
  end
end
