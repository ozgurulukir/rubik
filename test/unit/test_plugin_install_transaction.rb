# frozen_string_literal: true

require_relative "../test_helper"
require_relative "../../lib/rubik/plugin"
require "fileutils"

# Issue #748: a directory install interrupted between its two renames must
# restore the previous plugin (not leave it missing), and discovery must
# reclaim staging/backup directories an interrupted install left behind.
class TestPluginInstallTransaction < Minitest::Test
  def setup
    @tmp = Dir.mktmpdir("rubik_install_tx")
    @home = Dir.mktmpdir("rubik_install_tx_home")
    @storage = Rubik::Plugin::Storage.new(root_dir: @tmp, home_dir: @home)
    @seq = 0
  end

  def teardown
    remove_temp_dir(@tmp)
    remove_temp_dir(@home)
  end

  def write_source(name, body)
    @seq += 1
    dir = File.join(@tmp, "staging_#{@seq}", name)
    FileUtils.mkdir_p(File.join(dir, "lib"))
    File.write(File.join(dir, "lib", "#{name}.rb"), body)
    dir
  end

  def test_interrupt_between_renames_restores_the_previous_directory
    installed = @storage.add_plugin(write_source("srcA", "puts 'v1'"), scope: :project)
    assert installed[:ok], installed[:error]
    dest = installed[:path]
    entry = File.join(dest, "lib", "srcA.rb")
    dir = @storage.project_plugins_dir
    baseline = @storage.load_manifest(dir)

    original_mv = FileUtils.method(:mv)
    calls = 0
    FileUtils.stub(:mv, lambda { |src, target|
      calls += 1
      raise Interrupt, "interrupted between renames" if calls == 2

      original_mv.call(src, target)
    }) do
      assert_raises(Interrupt) do
        Rubik::Plugin::InstallTransaction.directory(write_source("srcA", "puts 'v2'"), dest, @storage, baseline, "srcA") do |staged|
          @storage.record_package(staged, "srcA", scope: :project)
        end
      end
    end

    assert File.directory?(dest), "the previous plugin directory must be restored"
    assert_equal "puts 'v1'", File.read(entry), "the previous plugin contents must survive"
    assert_equal baseline["srcA"], @storage.load_manifest(dir)["srcA"],
                 "the manifest entry must roll back to the pre-install snapshot"
    leftovers = Dir.children(dir).grep(/\.(?:old\.)?tmp\./)
    assert_empty leftovers, "no staging or backup directories may remain, got: #{leftovers.inspect}"
  end

  # A failed mv that left a partial destination behind must not strand the
  # old package at its backup path (#1009).
  def test_partial_move_failure_restores_previous_package_and_keeps_staging_until_rollback
    installed = @storage.add_plugin(write_source("srcA", "puts 'v1'"), scope: :project)
    assert installed[:ok], installed[:error]
    dest = installed[:path]
    dir = @storage.project_plugins_dir
    baseline = @storage.load_manifest(dir)

    original_mv = FileUtils.method(:mv)
    calls = 0
    staged_path = nil
    staged_alive_at_rollback = false
    original_rm_rf = FileUtils.method(:rm_rf)
    FileUtils.stub(:mv, lambda { |src, target|
      calls += 1
      if calls == 2
        staged_path = src
        # Simulate a partial rename: the new copy is already partly visible.
        FileUtils.mkdir_p(target)
        File.write(File.join(target, "partial.txt"), "half moved")
        raise Errno::EIO, "partial mv"
      end
      original_mv.call(src, target)
    }) do
      FileUtils.stub(:rm_rf, lambda { |path|
        staged_alive_at_rollback = true if path == staged_path && File.directory?(staged_path)
        original_rm_rf.call(path)
      }) do
        assert_raises(Errno::EIO) do
          Rubik::Plugin::InstallTransaction.directory(write_source("srcA", "puts 'v2'"), dest, @storage, baseline, "srcA") do |staged|
            @storage.record_package(staged, "srcA", scope: :project)
          end
        end
      end
    end

    assert_equal "puts 'v1'", File.read(File.join(dest, "lib", "srcA.rb")), "old package must be back at dest"
    refute File.exist?(File.join(dest, "partial.txt")), "partial new copy must be moved aside"
    assert staged_alive_at_rollback, "staging must not be deleted before rollback restores the old package"
    refute File.exist?(staged_path), "staging is cleaned only after a successful rollback"
    assert_equal baseline["srcA"], @storage.load_manifest(dir)["srcA"]
  end

  # A concurrent destination appearing during the backup→dest rename must
  # not turn the restore into a nested copy and then delete the backup.
  def test_concurrent_dest_during_backup_rename_never_loses_the_backup
    installed = @storage.add_plugin(write_source("srcA", "puts 'v1'"), scope: :project)
    assert installed[:ok], installed[:error]
    dest = installed[:path]
    suffix = ".old.tmp.#{Process.pid}.#{'c' * 16}"
    backup = "#{dest}#{suffix}"
    conflict = "#{dest}.conflict#{suffix}"
    FileUtils.mv(dest, backup)
    FileUtils.mkdir_p(dest)

    original_mv = FileUtils.method(:mv)
    FileUtils.stub(:mv, lambda { |src, target|
      if src == backup && target == dest
        FileUtils.mkdir_p(File.join(target, "intruder"))
        File.write(File.join(target, "intruder.txt"), "concurrent")
      end
      original_mv.call(src, target)
    }) do
      assert Rubik::Plugin::InstallTransaction.send(:rollback_directory, dest, backup, conflict, true)
    end

    assert_equal "puts 'v1'", File.read(File.join(dest, "lib", "srcA.rb"))
    refute File.exist?(File.join(dest, File.basename(backup))), "backup must not remain nested in dest"
    refute File.exist?(backup)
  end

  # Rollback's own backup→dest rename can fail too. The intact backup must
  # still be copied back and is deleted only after the copy is verified (#1009).
  def test_failed_backup_rename_keeps_and_restores_the_intact_backup
    installed = @storage.add_plugin(write_source("srcA", "puts 'v1'"), scope: :project)
    assert installed[:ok], installed[:error]
    dest = installed[:path]
    suffix = ".old.tmp.#{Process.pid}.#{'b' * 16}"
    backup = "#{dest}#{suffix}"
    conflict = "#{dest}.conflict#{suffix}"
    FileUtils.mv(dest, backup)
    FileUtils.mkdir_p(dest)
    File.write(File.join(dest, "partial.txt"), "half restored")

    original_mv = FileUtils.method(:mv)
    failed_renames = []
    copied_back = false
    original_cp_r = FileUtils.method(:cp_r)
    FileUtils.stub(:mv, lambda { |src, target|
      if src == backup && target == dest
        failed_renames << [src, target]
        raise Errno::EIO, "backup mv failed"
      end

      original_mv.call(src, target)
    }) do
      FileUtils.stub(:cp_r, lambda { |src, target, *rest|
        copied_back = true if src == backup && target == dest
        original_cp_r.call(src, target, *rest)
      }) do
        assert Rubik::Plugin::InstallTransaction.send(:rollback_directory, dest, backup, conflict, true)
      end
    end

    assert_equal 1, failed_renames.size, "the backup rename itself must be the injected fault"
    assert copied_back, "the intact backup must be copied back after its rename failed"
    assert_equal "puts 'v1'", File.read(File.join(dest, "lib", "srcA.rb")), "old package must be restored from backup"
    refute File.exist?(File.join(dest, "partial.txt")), "partial destination must be moved aside"
    refute File.exist?(backup), "restored backup must be cleaned up"
  end

  # When even the copy-back fails, the backup is the last copy of the old
  # package: it is moved out of the sweep's reach and never deleted.
  def test_failed_copy_back_preserves_the_backup_beyond_the_stale_sweep
    installed = @storage.add_plugin(write_source("srcA", "puts 'v1'"), scope: :project)
    assert installed[:ok], installed[:error]
    dest = installed[:path]
    suffix = ".old.tmp.#{Process.pid}.#{'d' * 16}"
    backup = "#{dest}#{suffix}"
    conflict = "#{dest}.conflict#{suffix}"
    FileUtils.mv(dest, backup)
    FileUtils.mkdir_p(dest)
    File.write(File.join(dest, "partial.txt"), "half restored")
    original_mv = FileUtils.method(:mv)
    original_cp_r = FileUtils.method(:cp_r)
    errors = []
    Rubik::Log.stub(:error, ->(*args) { errors << args }) do
      FileUtils.stub(:cp_r, lambda { |src, target, *rest|
        raise Errno::EIO, "copy-back failed" if src == backup

        original_cp_r.call(src, target, *rest)
      }) do
        FileUtils.stub(:mv, lambda { |src, target|
          raise Errno::EIO, "backup mv failed" if src == backup && target == dest

          original_mv.call(src, target)
        }) do
          refute Rubik::Plugin::InstallTransaction.send(:rollback_directory, dest, backup, conflict, true)
        end
      end
    end

    preserved = "#{backup}.preserved"
    assert File.directory?(preserved), "the intact backup must survive under a name the sweep ignores"
    assert_equal "puts 'v1'", File.read(File.join(preserved, "lib", "srcA.rb"))
    assert errors.flatten.join(" ").include?(preserved),
           "the operator must be told where the previous package was preserved"

    old = Time.now - Rubik::Plugin::InstallTransaction::HEARTBEAT_FRESH_SECONDS - 60
    File.utime(old, old, preserved)
    Rubik::Plugin::InstallTransaction.sweep_stale_dirs(@storage.project_plugins_dir)

    assert File.directory?(preserved), "a preserved backup must never be reclaimed as stale"
  end

  # A backup is stamped as live when created (#1009).
  def test_backup_is_heartbeated_when_created
    installed = @storage.add_plugin(write_source("srcA", "puts 'v1'"), scope: :project)
    assert installed[:ok], installed[:error]
    dest = installed[:path]
    baseline = @storage.load_manifest(@storage.project_plugins_dir)

    touched = []
    original_touch = Rubik::Plugin::InstallTransaction.method(:touch_heartbeat)
    original_mv = FileUtils.method(:mv)
    calls = 0
    Rubik::Plugin::InstallTransaction.stub(:touch_heartbeat, lambda { |path|
      touched << path
      original_touch.call(path)
    }) do
      FileUtils.stub(:mv, lambda { |src, target|
        calls += 1
        raise Errno::EIO, "install mv failed" if calls == 2

        original_mv.call(src, target)
      }) do
        assert_raises(Errno::EIO) do
          Rubik::Plugin::InstallTransaction.directory(write_source("srcA", "puts 'v2'"), dest, @storage, baseline, "srcA") { |_staged| nil }
        end
      end
    end

    assert touched.any? { |path| path.include?(".old.tmp.") }, "backup must be stamped as live when created"
  end

  # A concurrent process creates dest between our mv(dest, backup) and
  # mv(staged, dest): the old package must still be restored.
  def test_concurrent_destination_does_not_strand_the_backup
    installed = @storage.add_plugin(write_source("srcA", "puts 'v1'"), scope: :project)
    assert installed[:ok], installed[:error]
    dest = installed[:path]
    dir = @storage.project_plugins_dir
    baseline = @storage.load_manifest(dir)

    original_mv = FileUtils.method(:mv)
    calls = 0
    FileUtils.stub(:mv, lambda { |src, target|
      calls += 1
      if calls == 2
        FileUtils.mkdir_p(target)
        File.write(File.join(target, "intruder.txt"), "concurrent install")
        raise Errno::EEXIST, "destination appeared"
      end
      original_mv.call(src, target)
    }) do
      assert_raises(Errno::EEXIST) do
        Rubik::Plugin::InstallTransaction.directory(write_source("srcA", "puts 'v2'"), dest, @storage, baseline, "srcA") { |_staged| nil }
      end
    end

    assert_equal "puts 'v1'", File.read(File.join(dest, "lib", "srcA.rb"))
    leftovers = Dir.children(dir).grep(/\.old\.tmp\./)
    assert_empty leftovers, "backup dirs must not linger after a successful rollback: #{leftovers.inspect}"
    # The concurrent copy is preserved as forensic evidence under a distinct
    # conflict name; the old package occupies dest again.
    assert(Dir.children(dir).any? { |e| e.include?(".conflict.tmp.") })
  end

  def test_discovery_sweeps_stale_install_directories
    dir = @storage.project_plugins_dir
    installed = @storage.add_plugin(write_source("srcC", "puts 'installed'"), scope: :project)
    assert installed[:ok], installed[:error]
    stale = File.join(dir, "srcC.tmp.#{Process.pid}.#{'a' * 16}")
    stale_backup = "#{installed[:path]}.old.tmp.#{Process.pid}.#{'b' * 16}"
    FileUtils.mkdir_p(stale)
    FileUtils.mkdir_p(stale_backup)
    # An interrupted install leaves no fresh heartbeat behind.
    old = Time.now - Rubik::Plugin::InstallTransaction::HEARTBEAT_FRESH_SECONDS - 60
    File.utime(old, old, stale)
    File.utime(old, old, stale_backup)

    @storage.discover_plugins(scope: :project)

    refute File.exist?(stale), "stale staging directories must be swept at discovery"
    refute File.exist?(stale_backup), "a stale backup must be swept once its package is installed"
  end

  # Without its destination a backup is the last copy of the old package.
  def test_discovery_keeps_the_last_copy_of_an_uninstalled_package
    dir = @storage.project_plugins_dir
    last_copy = File.join(dir, "srcC.old.tmp.#{Process.pid}.#{'b' * 16}")
    FileUtils.mkdir_p(File.join(last_copy, "lib"))
    File.write(File.join(last_copy, "lib", "srcC.rb"), "puts 'v1'")
    old = Time.now - Rubik::Plugin::InstallTransaction::HEARTBEAT_FRESH_SECONDS - 60
    File.utime(old, old, last_copy)

    @storage.discover_plugins(scope: :project)

    assert File.exist?(last_copy), "a backup whose package is not installed must never be swept"
  end

  def stage_foreign(dir, pid, age_seconds: 0)
    path = File.join(dir, "srcB.tmp.#{pid}.#{'c' * 16}")
    FileUtils.mkdir_p(path)
    File.utime(Time.now - age_seconds, Time.now - age_seconds, path)
    path
  end

  # A fresh heartbeat keeps a staging directory out of the sweep even when
  # its recorded owner is this process (#1009).
  def test_fresh_heartbeat_protects_a_slow_live_install
    dir = @storage.project_plugins_dir
    live = stage_foreign(dir, Process.pid, age_seconds: 0)

    @storage.discover_plugins(scope: :project)

    assert File.directory?(live), "a heartbeat-fresh staging directory belongs to a live install"
  end

  def test_unknown_owner_with_fresh_heartbeat_is_never_swept
    dir = @storage.project_plugins_dir
    live = stage_foreign(dir, 999_995, age_seconds: 0)
    old = stage_foreign(dir, 999_996, age_seconds: Rubik::Plugin::InstallTransaction::UNKNOWN_OWNER_MAX_AGE_SECONDS + 60)

    Rubik::Platform.stub(:process_liveness, :unknown) { @storage.discover_plugins(scope: :project) }

    assert File.directory?(live), "a fresh heartbeat must outrank the unknowable-owner age check"
    refute File.exist?(old)
  end

  def test_unknown_liveness_sweeps_only_old_directories
    dir = @storage.project_plugins_dir
    fresh = stage_foreign(dir, 999_991)
    old = stage_foreign(dir, 999_992, age_seconds: Rubik::Plugin::InstallTransaction::UNKNOWN_OWNER_MAX_AGE_SECONDS + 60)

    Rubik::Platform.stub(:process_liveness, :unknown) { @storage.discover_plugins(scope: :project) }

    assert File.exist?(fresh), "a recent directory of an unknowable owner must be kept"
    refute File.exist?(old), "an old directory of an unknowable owner must be reclaimed"
  end

  def test_live_foreign_owner_is_kept_and_dead_owner_is_swept
    dir = @storage.project_plugins_dir
    live = stage_foreign(dir, 999_993, age_seconds: 10 * 24 * 3600)
    # A "dead" owner's old interrupted install has no heartbeat anymore.
    dead = stage_foreign(dir, 999_994, age_seconds: Rubik::Plugin::InstallTransaction::HEARTBEAT_FRESH_SECONDS + 60)

    liveness = ->(pid) { pid == 999_993 ? :alive : :dead }
    Rubik::Platform.stub(:process_liveness, liveness) { @storage.discover_plugins(scope: :project) }

    assert File.exist?(live)
    refute File.exist?(dead)
  end
end
