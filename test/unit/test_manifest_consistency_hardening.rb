# frozen_string_literal: true

require_relative "../test_helper"
require "json"

# Manifest mutations must be fail-closed and atomic, and concurrent writers
# must not lose each other's consent entries (issue #691).
class TestManifestConsistencyHardening < Minitest::Test
  def setup
    @temp_dir = Dir.mktmpdir("rubik_manifest_hardening")
    @home_dir = Dir.mktmpdir("rubik_manifest_hardening_home")
    @overlay = Rubik::Runtime::OverlayStorage.new(root_dir: @temp_dir, home_dir: @home_dir)
    @store = Rubik::Runtime::ManifestStore.new
  end

  def teardown
    remove_temp_dir(@temp_dir)
    remove_temp_dir(@home_dir)
  end

  def test_remove_plugin_refuses_corrupt_manifest_before_deleting_file
    storage = Rubik::Plugin::Storage.new(root_dir: @temp_dir, home_dir: @home_dir)
    dir = storage.project_plugins_dir
    path = File.join(dir, "kept.rb")
    File.write(path, "# plugin\n")
    File.write(File.join(dir, ".manifest.json"), "CORRUPT{{{")

    result = storage.remove_plugin("kept", scope: :project)

    refute result[:ok], result.inspect
    assert File.exist?(path), "a corrupt manifest must not evict a consented plugin"
    assert_equal "CORRUPT{{{", File.read(File.join(dir, ".manifest.json"))
  end

  def test_overlay_save_refuses_corrupt_manifest_before_overwriting_file
    @overlay.save_command("good", "->(args) { 'ok' }", scope: :project)
    dir = @overlay.project_commands_dir
    path = File.join(dir, "good.rb")
    original = File.read(path)
    File.write(File.join(dir, ".manifest.json"), "CORRUPT{{{")

    result = @overlay.save_command("good", "->(args) { 'changed' }", scope: :project)

    refute result[:ok], result.inspect
    assert_equal original, File.read(path), "a refused save must not leave hash drift on disk"
  end

  def test_add_plugin_refuses_corrupt_manifest_before_copying
    storage = Rubik::Plugin::Storage.new(root_dir: @temp_dir, home_dir: @home_dir)
    source = File.join(@temp_dir, "new_plugin.rb")
    File.write(source, "# plugin\n")
    File.write(File.join(storage.project_plugins_dir, ".manifest.json"), "CORRUPT{{{")

    result = storage.add_plugin(source, scope: :project)

    refute result[:ok], result.inspect
    refute File.exist?(File.join(storage.project_plugins_dir, "new_plugin.rb"))
  end

  def test_manifest_state_rejects_malformed_entries
    dir = Dir.mktmpdir("rubik_manifest_entries", @temp_dir)
    path = File.join(dir, Rubik::Runtime::ManifestStore::MANIFEST_NAME)

    File.write(path, JSON.dump("greeter.rb" => nil))
    assert_equal :corrupt, @store.manifest_state(dir)

    File.write(path, JSON.dump("greeter.rb" => 5))
    assert_equal :corrupt, @store.manifest_state(dir)

    File.write(path, JSON.dump("greeter.rb" => { "sha256" => "abc" }))
    assert_equal :valid, @store.manifest_state(dir)
  end

  def test_verify_entry_returns_drift_for_malformed_entry
    assert_equal :drift, @store.verify_entry({ "greeter.rb" => nil }, "greeter.rb", "abc")
    assert_equal :drift, @store.verify_entry({ "greeter.rb" => 5 }, "greeter.rb", "abc")
    assert_equal :unknown, @store.verify_entry({}, "greeter.rb", "abc")
  end

  def test_concurrent_recorders_keep_every_entry
    skip "fork unavailable" unless Process.respond_to?(:fork)

    dir = Dir.mktmpdir("rubik_manifest_concurrent", @temp_dir)
    pids = 8.times.map do |i|
      fork do
        store = Rubik::Runtime::ManifestStore.new
        10.times { |j| store.record_hash(dir, "worker_#{i}_#{j}.rb", "hash", scope: :project) }
        exit!(0)
      end
    end
    pids.each { |pid| Process.wait(pid) }

    manifest = JSON.parse(File.read(File.join(dir, Rubik::Runtime::ManifestStore::MANIFEST_NAME)))
    assert_equal 80, manifest.size, "the read-modify-write cycle must be serialized across processes"
  end

  def test_failed_file_install_preserves_a_concurrent_manifest_entry
    storage = Rubik::Plugin::Storage.new(root_dir: @temp_dir, home_dir: @home_dir)
    dir = storage.project_plugins_dir
    FileUtils.mkdir_p(dir)
    source = File.join(@temp_dir, "new_plugin.rb")
    File.write(source, "# new plugin\n")
    dest = File.join(dir, "new_plugin.rb")
    baseline = storage.load_manifest(dir)
    concurrent = { "sha256" => "f" * 64, "scope" => "project", "created_at" => Time.now.to_s }

    FileUtils.stub(:mv, lambda { |_src, staging_dest|
      manifest_path = File.join(File.dirname(staging_dest), Rubik::Runtime::ManifestStore::MANIFEST_NAME)
      manifest = JSON.parse(File.read(manifest_path))
      manifest["other.rb"] = concurrent
      File.write(manifest_path, JSON.generate(manifest))
      raise IOError, "rename failed"
    }) do
      assert_raises(IOError) do
        Rubik::Plugin::InstallTransaction.file(source, dest, storage, baseline, "new_plugin.rb", :project)
      end
    end

    manifest = storage.load_manifest(dir)
    assert_equal concurrent, manifest["other.rb"], "rollback must not clobber a concurrent consent entry"
    refute manifest.key?("new_plugin.rb"), "the failed install must remove its own entry"
    refute File.exist?(dest)
  end

  # Issue #748: remove_plugin must hold the manifest lock across its
  # re-load → delete → save cycle, so an install committed concurrently is
  # not silently dropped.
  def test_remove_plugin_keeps_a_concurrent_install
    storage = Rubik::Plugin::Storage.new(root_dir: @temp_dir, home_dir: @home_dir)
    dir = storage.project_plugins_dir
    File.write(File.join(dir, "srcB.rb"), "# srcB\n")
    storage.save_manifest(dir, { "srcB.rb" => { "sha256" => "a" * 64, "scope" => "project", "created_at" => Time.now.iso8601 } })

    installed = Queue.new
    injected = false
    original_load = storage.method(:load_manifest)
    storage.stub(:load_manifest, lambda do |scope_dir|
      return original_load.call(scope_dir) if injected

      injected = true
      snapshot = original_load.call(scope_dir)
      # Commit an install while remove is between load and save. With the
      # lock held it blocks until remove finishes; without it the write lands
      # too late and is clobbered.
      Thread.new do
        storage.manifest_store.record_hash(scope_dir, "srcA.rb", "b" * 64, scope: :project)
        installed << true
      end
      sleep 0.1
      snapshot
    end) do
      assert storage.remove_plugin("srcB", scope: :project)[:ok]
    end

    assert installed.pop(timeout: 3), "the concurrent install must complete"
    manifest = storage.load_manifest(dir)
    assert manifest.key?("srcA.rb"), "a concurrent install must survive remove_plugin"
    refute manifest.key?("srcB.rb"), "the removed plugin entry must be gone"
  end

  # Issue #748: OverlayStorage#delete has the same read-modify-write shape and
  # must not erase a consent record another writer just committed.
  def test_overlay_delete_keeps_a_concurrent_save
    @overlay.save_command("gone", "->(args) { 'gone' }", scope: :project)
    dir = @overlay.project_commands_dir

    saved = Queue.new
    injected = false
    original_load = @overlay.method(:load_manifest)
    @overlay.stub(:load_manifest, lambda do |scope_dir|
      return original_load.call(scope_dir) if injected

      injected = true
      snapshot = original_load.call(scope_dir)
      Thread.new do
        @overlay.save_command("kept", "->(args) { 'kept' }", scope: :project)
        saved << true
      end
      sleep 0.1
      snapshot
    end) do
      assert @overlay.delete_command("gone", scope: :project)[:ok]
    end

    assert saved.pop(timeout: 3), "the concurrent save must complete"
    manifest = @overlay.load_manifest(dir)
    assert manifest.key?("kept.rb"), "a concurrent overlay save must survive delete"
    refute manifest.key?("gone.rb"), "the deleted overlay entry must be gone"
  end
end
