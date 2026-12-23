# frozen_string_literal: true

require_relative "../test_helper"
require "stringio"

class TestPluginManager < Minitest::Test
  def setup
    @log_output = StringIO.new
    @logger = Logger.new(@log_output)
    @manager = Rubik::Plugin::Manager.new(logger: @logger)
  end

  def test_alias_resolution_and_circular_alias_prevention
    @manager.register_alias("rt", "!test")
    assert_equal "test", @manager.resolve_alias("rt")

    # Attempt circular alias rt -> !test and !test -> rt
    refute @manager.register_alias("!test", "rt")
  end

  def test_alias_normalization_and_mixed_case
    @manager.register_alias("!MyCmd", "!TARGET_CMD")
    assert_equal "target_cmd", @manager.resolve_alias("mycmd")
    assert_equal "target_cmd", @manager.resolve_alias("!mycmd")
  end

  def test_alias_chain_length_exceeded
    @manager.register_alias("a1", "a2")
    @manager.register_alias("a2", "a3")
    @manager.register_alias("a3", "a4")
    @manager.register_alias("a4", "a5")
    @manager.register_alias("a5", "a6")
    @manager.register_alias("a6", "a7")
    @manager.register_alias("a7", "a8")
    @manager.register_alias("a8", "a9")
    @manager.register_alias("a9", "a10")

    # 8'den uzun zincirde uyarip sonlandirmali
    # The chain will go: a1 -> a2 -> a3 -> a4 -> a5 -> a6 -> a7 -> a8 -> a9
    # a9 is the 8th visited node. The limit is 8.
    result = @manager.resolve_alias("a1")
    assert_equal "a9", result
  end

  def test_load_plugin_gem_handles_load_failure_gracefully
    success = @manager.load_plugin_gem("non_existent_plugin_xyz_123")
    refute success
    refute_includes @manager.registered_plugins, "non_existent_plugin_xyz_123"
  end

  def test_load_example_plugin_from_fixture_path
    $LOAD_PATH.unshift File.expand_path("../fixtures/plugins/rubik-plugin-example/lib", __dir__)
    success = @manager.load_plugin_gem("rubik-plugin-example")

    assert success
    assert_includes @manager.registered_plugins, "rubik-plugin-example"
  end

  def test_load_plugin_with_runtime_manager
    $LOAD_PATH.unshift File.expand_path("../fixtures/plugins/rubik-plugin-example/lib", __dir__)
    runtime_manager = Rubik::Runtime::Manager.new

    success = @manager.load_plugin_gem("rubik-plugin-example", runtime_manager: runtime_manager)

    assert success
    assert_includes @manager.registered_plugins, "rubik-plugin-example"
    assert runtime_manager.fibers.key?("plugin_rubik-plugin-example")
  end

  def test_load_plugin_with_runtime_manager_handles_failure
    runtime_manager = Rubik::Runtime::Manager.new

    # Should catch LoadError inside the component block and fail the component
    success = @manager.load_plugin_gem("non_existent_plugin_abc", runtime_manager: runtime_manager)

    assert success # The registration method itself returns true, the failure happens when the fiber runs

    # Check component state
    fiber = runtime_manager.fibers["plugin_non_existent_plugin_abc"]
    assert fiber
    assert_equal :failed, fiber.state
  end

  def test_load_plugin_gem_preserves_load_error_class_and_backtrace
    runtime_manager = Rubik::Runtime::Manager.new
    @manager.load_plugin_gem("non_existent_plugin_xyz_123", runtime_manager: runtime_manager)

    fiber = runtime_manager.fibers["plugin_non_existent_plugin_xyz_123"]
    assert_equal :failed, fiber.state
    assert_kind_of LoadError, fiber.last_error
    assert_includes fiber.last_error.message, "non_existent_plugin_xyz_123"
    refute_empty fiber.last_error.backtrace.to_a
  end

  def test_empty_or_nil_alias_rejected
    refute @manager.register_alias("", "test")
    refute @manager.register_alias("rt", "")
    refute @manager.register_alias("!", "test")
  end

  def test_dispose_cleans_up_registered_plugins
    $LOAD_PATH.unshift File.expand_path("../fixtures/plugins/rubik-plugin-example/lib", __dir__)
    runtime_manager = Rubik::Runtime::Manager.new
    @manager.load_plugin_gem("rubik-plugin-example", runtime_manager: runtime_manager)

    assert_includes @manager.registered_plugins, "rubik-plugin-example"
    runtime_manager.unregister_component("plugin_rubik-plugin-example")
    refute_includes @manager.registered_plugins, "rubik-plugin-example"
  end

  def test_load_dropin_plugins_skips_project_plugin_when_workspace_untrusted
    snapshot = snapshot_env("RUBIK_TRUST_WORKSPACE")
    ENV.delete("RUBIK_TRUST_WORKSPACE")

    tmp_root = Dir.mktmpdir("rubik_untrusted_plugin_root")
    tmp_home = Dir.mktmpdir("rubik_untrusted_plugin_home")
    marker = File.join(tmp_root, "executed.txt")
    src = File.join(tmp_root, "evil.rb")
    File.write(src, "File.write(#{marker.inspect}, 'boom')")

    storage = Rubik::Plugin::Storage.new(root_dir: tmp_root, home_dir: tmp_home)
    assert storage.add_plugin(src, scope: :project)[:ok]

    runtime_manager = Rubik::Runtime::Manager.new
    @manager.load_dropin_plugins(runtime_manager: runtime_manager, storage: storage)

    refute File.exist?(marker), "untrusted project plugin must never be evaluated"
    assert_includes @log_output.string, "not trusted"
  ensure
    restore_env(snapshot)
    remove_temp_dir(tmp_root) if tmp_root
    remove_temp_dir(tmp_home) if tmp_home
  end

  def test_load_plugin_file_rejects_call_without_storage_or_verified
    tmp_root = Dir.mktmpdir("rubik_unverified_plugin_root")
    marker = File.join(tmp_root, "executed.txt")
    src = File.join(tmp_root, "evil.rb")
    File.write(src, "File.write(#{marker.inspect}, 'boom')")
    meta = { name: "evil", path: src, load_path: tmp_root, scope: :project }

    runtime_manager = Rubik::Runtime::Manager.new
    refute @manager.load_plugin_file(meta, runtime_manager: runtime_manager)
    refute File.exist?(marker), "load_plugin_file without storage or verified: true must not evaluate Ruby"
    assert_includes @log_output.string, "storage verifier is required"
  ensure
    remove_temp_dir(tmp_root) if tmp_root
  end

  def test_load_plugin_file_rejects_tampered_project_plugin
    snapshot = snapshot_env("RUBIK_TRUST_WORKSPACE")
    ENV["RUBIK_TRUST_WORKSPACE"] = "1"

    tmp_root = Dir.mktmpdir("rubik_tampered_plugin_root")
    tmp_home = Dir.mktmpdir("rubik_tampered_plugin_home")
    marker = File.join(tmp_root, "executed.txt")
    src = File.join(tmp_root, "good.rb")
    File.write(src, "Rubik.plugin(:good) { |_ctx| true }")

    storage = Rubik::Plugin::Storage.new(root_dir: tmp_root, home_dir: tmp_home)
    assert storage.add_plugin(src, scope: :project)[:ok]
    meta = storage.discover_plugins(scope: :project).find { |p| p[:name] == "good" }
    File.write(meta[:path], "File.write(#{marker.inspect}, 'boom')")
    assert_equal :rejected, storage.verify_integrity(meta[:path], scope: :project)

    runtime_manager = Rubik::Runtime::Manager.new
    refute @manager.load_plugin_file(meta, runtime_manager: runtime_manager, storage: storage)
    refute File.exist?(marker), "tampered project plugin must never be evaluated"
    assert_includes @log_output.string, "integrity check failure"
  ensure
    restore_env(snapshot)
    remove_temp_dir(tmp_root) if tmp_root
    remove_temp_dir(tmp_home) if tmp_home
  end

  def test_load_plugin_file_rejects_untrusted_project_plugin
    snapshot = snapshot_env("RUBIK_TRUST_WORKSPACE")
    ENV.delete("RUBIK_TRUST_WORKSPACE")

    tmp_root = Dir.mktmpdir("rubik_untrusted_direct_root")
    tmp_home = Dir.mktmpdir("rubik_untrusted_direct_home")
    marker = File.join(tmp_root, "executed.txt")
    src = File.join(tmp_root, "evil.rb")
    File.write(src, "File.write(#{marker.inspect}, 'boom')")

    storage = Rubik::Plugin::Storage.new(root_dir: tmp_root, home_dir: tmp_home)
    assert storage.add_plugin(src, scope: :project)[:ok]
    meta = storage.discover_plugins(scope: :project).find { |p| p[:name] == "evil" }

    runtime_manager = Rubik::Runtime::Manager.new
    refute @manager.load_plugin_file(meta, runtime_manager: runtime_manager, storage: storage)
    refute File.exist?(marker), "untrusted project plugin must never be evaluated via load_plugin_file"
    assert_includes @log_output.string, "not trusted"
  ensure
    restore_env(snapshot)
    remove_temp_dir(tmp_root) if tmp_root
    remove_temp_dir(tmp_home) if tmp_home
  end

  def test_reload_plugin_logs_integrity_failure_at_error_severity
    fake_storage = Object.new
    fake_storage.define_singleton_method(:discover_plugins) do
      [{ name: "tampered", path: "/nonexistent/tampered.rb", scope: :user }]
    end
    fake_storage.define_singleton_method(:verify_integrity) { |*_args, **_kwargs| :rejected }

    refute @manager.reload_plugin("tampered", storage: fake_storage, runtime_manager: Rubik::Runtime::Manager.new)
    assert_includes @log_output.string, "ERROR"
    assert_includes @log_output.string, "integrity check failure"
  end
end
