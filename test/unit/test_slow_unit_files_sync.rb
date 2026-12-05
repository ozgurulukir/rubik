# frozen_string_literal: true

require_relative "../test_helper"
require "open3"
require "rbconfig"
require "tmpdir"

require_relative "../../dev/slow_unit_files"
require_relative "../../dev/analyze_profile"

# Guards the test-stratification SSOT (issue #776): SLOW_UNIT_FILES lives in
# dev/slow_unit_files.rb, and dev/analyze_profile.rb reads that constant
# instead of scraping the Rakefile (the old regex always returned nil there).
class TestSlowUnitFilesSync < Minitest::Test
  ROOT = File.expand_path("../..", __dir__)
  ANALYZE_SCRIPT = File.join(ROOT, "dev", "analyze_profile.rb")

  def test_slow_list_is_a_frozen_nonempty_set_of_existing_unit_files
    assert_instance_of Array, SLOW_UNIT_FILES
    assert SLOW_UNIT_FILES.frozen?, "SLOW_UNIT_FILES must stay frozen"
    refute_empty SLOW_UNIT_FILES
    assert_equal SLOW_UNIT_FILES.uniq, SLOW_UNIT_FILES, "SLOW_UNIT_FILES must not carry duplicates"

    SLOW_UNIT_FILES.each do |file|
      assert file.start_with?("test/unit/"), "#{file} must be a unit test path"
      assert File.file?(File.join(ROOT, file)), "#{file} is listed as slow but does not exist"
    end
  end

  def test_rake_and_sync_check_read_the_dev_constant_instead_of_scraping
    rake = File.read(File.join(ROOT, "Rakefile"))
    refute_match(/SLOW_UNIT_FILES\s*=\s*%w\[/, rake,
                 "the slow list must live in dev/slow_unit_files.rb, not the Rakefile")
    assert_includes rake, 'require_relative "dev/slow_unit_files"'
    assert_includes File.read(ANALYZE_SCRIPT), 'require_relative "slow_unit_files"'
  end

  def test_sync_diff_reports_stale_and_missing_entries
    measured = SLOW_UNIT_FILES - [SLOW_UNIT_FILES.first] + ["test/unit/test_not_in_slow_list.rb"]

    diff = AnalyzeProfile.sync_diff(measured)

    assert_equal [SLOW_UNIT_FILES.first], diff[:stale]
    assert_equal ["test/unit/test_not_in_slow_list.rb"], diff[:missing]
  end

  def test_analyze_script_runs_sync_check_against_fixture_csv
    Dir.mktmpdir("rubik_profile") do |dir|
      csv = File.join(dir, "unit_profile.csv")
      write_fixture(csv)

      stdout, stderr, status = Open3.capture3(RbConfig.ruby, ANALYZE_SCRIPT, csv, chdir: ROOT)

      assert status.success?, "analyze_profile.rb exited #{status.exitstatus}:\n#{stderr}"
      assert_includes stdout, "in dev/slow_unit_files.rb but NOT >15s now"
      assert_includes stdout, ">15s but NOT in dev/slow_unit_files.rb"
      assert_includes stdout, SLOW_UNIT_FILES.first
      assert_includes stdout, "test/unit/test_not_in_slow_list.rb"
    end
  end

  private

  def write_fixture(path)
    rows = [
      [20.0, "test/unit/test_not_in_slow_list.rb"],
      [19.0, SLOW_UNIT_FILES[0]],
      [5.0, SLOW_UNIT_FILES[1]]
    ]
    File.write(path, rows.map { |time, file| "#{time},ok,#{file},\"1 runs, 1 assertions\"\n" }.join)
  end
end
