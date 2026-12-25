# frozen_string_literal: true

require_relative "../test_helper"
require "json"
require "open3"
require "rbconfig"

class TestBufferIsolation < Minitest::Test
  LIB_DIR = File.expand_path("../../lib", __dir__)

  def setup
    @temp_dir = Dir.mktmpdir("rubik_buffer_isolation")
  end

  def teardown
    remove_temp_dir(@temp_dir)
  end

  def test_require_buffer_does_not_pull_security_guard_ast_or_full_config
    script = <<~RUBY
      require "json"
      require "rubik/buffer"
      puts JSON.generate($LOADED_FEATURES)
    RUBY

    stdout, stderr, status = Open3.capture3(RbConfig.ruby, "-I#{LIB_DIR}", "-e", script)
    assert status.success?, "Subprocess failed: #{stderr}"

    loaded = JSON.parse(stdout)
    rubik_loaded = loaded.select { |f| f.include?("/lib/rubik/") }

    forbidden = [
      "/lib/rubik/security/guard.rb",
      "/lib/rubik/security/command_gate.rb",
      "/lib/rubik/security/synthesis_gate.rb",
      "/lib/rubik/security/classifier/",
      "/lib/rubik/ast/"
    ]

    forbidden.each do |fragment|
      matches = rubik_loaded.select { |f| f.include?(fragment) }
      assert_empty matches, "rubik/buffer must not load #{fragment}, got: #{matches.inspect}"
    end

    config_loaded = rubik_loaded.select { |f| f.include?("/lib/rubik/config/") || f.end_with?("/lib/rubik/config.rb") }
    assert_empty config_loaded, "Expected zero config/ component files, got: #{config_loaded.inspect}"
    assert(rubik_loaded.any? { |f| f.end_with?("/lib/rubik/config_reader.rb") },
           "Expected core config_reader.rb to be loaded, got: #{rubik_loaded.inspect}")
  end

  def test_headless_manager_uses_path_policy_and_preserves_critical_write_parity
    home_dir = File.join(@temp_dir, "home")
    work_dir = File.join(@temp_dir, "work")
    FileUtils.mkdir_p([home_dir, work_dir])

    Rubik::Platform.stub(:home_dir, home_dir) do
      manager = Rubik::Buffer::Manager.new(root_dir: work_dir)
      assert_instance_of Rubik::Security::PathPolicy, manager.guard

      err = assert_raises(Rubik::Security::BlockedWriteError) do
        manager.guard.verify_path_write!(File.join(work_dir, ".env"))
      end
      assert_equal :critical_path_write, err.kind

      assert_raises(Rubik::Buffer::InvalidPathError) do
        manager.write(".git/config", "bad")
      end

      expected_audit = Rubik::Security::AuditLog.default_audit_log_path
      assert_equal File.join(home_dir, ".rubik", "audit.log"), expected_audit
      assert File.file?(expected_audit), "Expected audit log at #{expected_audit}"
      lines = File.readlines(expected_audit).map { |line| JSON.parse(line) }
      assert(lines.any? { |entry| entry["action"] == "blocked_write" && entry.dig("details", "reason") == "critical_path" })
    end
  end

  def test_headless_snapshot_store_uses_path_policy
    store = Rubik::Buffer::SnapshotStore.new(storage_dir: File.join(@temp_dir, "snaps"))
    assert_instance_of Rubik::Security::PathPolicy, store.instance_variable_get(:@guard)
    refute store.send(:safe_recovery_path?, ".env", @temp_dir)
    assert store.send(:safe_recovery_path?, "lib/app.rb", @temp_dir)
  end
end
