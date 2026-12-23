# frozen_string_literal: true

require_relative "../test_helper"

class TestContextIndex < Minitest::Test
  def setup
    @temp_dir = Dir.mktmpdir
    File.write(File.join(@temp_dir, "lib.rb"), "def hello; end")
    @index = Rubik::Context::Index.new(root_dir: @temp_dir)
  end

  def teardown
    FileUtils.remove_entry(@temp_dir)
  end

  def test_full_scan_and_status
    @index.full_scan
    summary = @index.status_summary

    assert_equal 1, summary[:file_count]
    assert_includes summary[:languages], "ruby"
  end

  def test_incremental_update
    @index.full_scan
    assert_equal "ruby", @index.files["lib.rb"][:language]

    File.write(File.join(@temp_dir, "lib.rb"), "def hello_v2; end")
    updated = @index.update_file("lib.rb")

    assert updated, "update_file should return true when file content changed"
  end

  def test_update_file_ignores_paths_matching_ignore_rules
    FileUtils.mkdir_p(File.join(@temp_dir, "vendor"))
    File.write(File.join(@temp_dir, "vendor", "lib.rb"), "def vendored; end")

    File.write(File.join(@temp_dir, ".gitignore"), "generated/\n*.tmp\n")
    FileUtils.mkdir_p(File.join(@temp_dir, "generated"))
    File.write(File.join(@temp_dir, "generated", "out.rb"), "def gen; end")
    File.write(File.join(@temp_dir, "scratch.tmp"), "temp")

    @index.full_scan
    assert_equal false, @index.update_file("vendor/lib.rb")
    assert_equal false, @index.update_file("generated/out.rb")
    assert_equal false, @index.update_file("scratch.tmp")
    refute_includes @index.files.keys, "vendor/lib.rb"
    refute_includes @index.files.keys, "generated/out.rb"
    refute_includes @index.files.keys, "scratch.tmp"
  end

  def test_update_file_removes_stale_entry_when_path_becomes_ignored
    File.write(File.join(@temp_dir, "temp_target.rb"), "def target; end")
    @index.full_scan
    assert_includes @index.files.keys, "temp_target.rb"

    File.write(File.join(@temp_dir, ".gitignore"), "temp_target.rb\n")
    assert_equal false, @index.update_file("temp_target.rb")
    refute_includes @index.files.keys, "temp_target.rb"
  end

  def test_update_file_accepts_absolute_path_under_additional_root
    external_dir = Dir.mktmpdir("rubik_extra")
    external_file = File.join(external_dir, "foo.rb")
    File.write(external_file, "def external; end")

    index = Rubik::Context::Index.new(root_dir: @temp_dir, additional_roots: [external_dir])
    index.full_scan

    assert index.update_file(external_file),
           "primary-root tmp/** must not prune an absolute path under an additional root"
    assert_equal "ruby", index.files[external_file][:language]
  ensure
    FileUtils.remove_entry(external_dir) if external_dir && File.exist?(external_dir)
  end

  def test_update_file_accepts_absolute_path_under_allowed_external_dir
    # allowed_external_dirs are intentionally excluded from additional_roots
    # (Zero-AST / Zero-Scanner); `!context add` still passes their absolute
    # path to update_file.
    external_dir = Dir.mktmpdir("rubik_allowed")
    external_file = File.join(external_dir, "foo.rb")
    File.write(external_file, "def allowed; end")

    assert @index.update_file(external_file),
           "an authorized external path outside all scan roots must not inherit primary-root ignores"
    assert_equal "ruby", @index.files[external_file][:language]
  ensure
    FileUtils.remove_entry(external_dir) if external_dir && File.exist?(external_dir)
  end

  def test_git_info_mock
    mock_runner = lambda do |cmd|
      if cmd.include?("status")
        [" M lib.rb\n", 0]
      else
        ["", 1]
      end
    end

    git_info = Rubik::Context::GitInfo.new(root_dir: @temp_dir, process_runner: mock_runner)
    FileUtils.mkdir_p(File.join(@temp_dir, ".git"))
    File.write(File.join(@temp_dir, ".git", "HEAD"), "ref: refs/heads/feature/test")

    status = git_info.status
    assert status[:git]
    assert_equal "feature/test", status[:branch]
    assert status[:dirty]
  end

  def test_clean_scan_flags_are_false_in_status_summary
    @index.full_scan

    summary = @index.status_summary

    assert_equal false, summary[:last_scan_aborted]
    assert_nil summary[:last_scan_error]
  end

  def test_aborted_scan_surfaces_in_status_summary_for_both_scan_kinds
    aborted_report = Rubik::Context::Scanner::ScanReport.new(
      aborted: true, reasons: ["directory walk failed under x: RuntimeError: boom"]
    )
    scanner = @index.scanner
    scanner.define_singleton_method(:scan) do |*_args|
      @last_scan_report = aborted_report
      { "lib.rb" => { size: 1, mtime: 1, hash: nil, language: "ruby" } }
    end

    @index.full_scan
    summary = @index.status_summary

    assert summary[:last_scan_aborted]
    assert_includes summary[:last_scan_error], "walk failed"

    @index.incremental_scan

    assert @index.status_summary[:last_scan_aborted], "incremental_scan records the same verdict"
  end

  def test_aborted_then_clean_scan_clears_the_flags
    scanner = @index.scanner
    scanner.define_singleton_method(:scan) do |*_args|
      @last_scan_report = Rubik::Context::Scanner::ScanReport.new(aborted: true, reasons: ["boom"])
      {}
    end
    @index.full_scan
    assert @index.status_summary[:last_scan_aborted]

    scanner.singleton_class.send(:remove_method, :scan)
    @index.full_scan

    assert_equal false, @index.status_summary[:last_scan_aborted]
    assert_nil @index.status_summary[:last_scan_error]
  end

  def test_scanner_without_report_reader_is_treated_as_clean
    bare = Object.new
    def bare.scan(_prev = {}) = {}
    def bare.detect_languages(_files) = []
    @index.instance_variable_set(:@bare_scanner, bare)
    def @index.scanner
      @bare_scanner
    end
    @index.full_scan

    assert_equal false, @index.status_summary[:last_scan_aborted]
  end
end
