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

  def test_discovery_sweeps_stale_install_directories
    dir = @storage.project_plugins_dir
    stale = File.join(dir, "srcA.tmp.#{Process.pid}.#{'a' * 16}")
    stale_backup = File.join(dir, "srcA.old.tmp.#{Process.pid}.#{'b' * 16}")
    FileUtils.mkdir_p(stale)
    FileUtils.mkdir_p(stale_backup)

    @storage.discover_plugins(scope: :project)

    refute File.exist?(stale), "stale staging directories must be swept at discovery"
    refute File.exist?(stale_backup), "stale backup directories must be swept at discovery"
  end
end
