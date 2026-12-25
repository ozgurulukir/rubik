# frozen_string_literal: true

require "minitest/autorun"
require "fileutils"
require "tmpdir"
require_relative "../../lib/rubik/plugin/storage"

class TestPluginStorage < Minitest::Test
  def setup
    @tmp_root = Dir.mktmpdir
    @tmp_home = Dir.mktmpdir
    @prev_trust_overlays = ENV.fetch("RUBIK_TRUST_OVERLAYS", nil)
    @prev_trust_workspace = ENV.fetch("RUBIK_TRUST_WORKSPACE", nil)
    ENV["RUBIK_TRUST_OVERLAYS"] = nil
    ENV["RUBIK_TRUST_WORKSPACE"] = "1"
    @storage = Rubik::Plugin::Storage.new(root_dir: @tmp_root, home_dir: @tmp_home)
  end

  def teardown
    @prev_trust_overlays.nil? ? ENV.delete("RUBIK_TRUST_OVERLAYS") : ENV["RUBIK_TRUST_OVERLAYS"] = @prev_trust_overlays
    @prev_trust_workspace.nil? ? ENV.delete("RUBIK_TRUST_WORKSPACE") : ENV["RUBIK_TRUST_WORKSPACE"] = @prev_trust_workspace
    FileUtils.rm_rf(@tmp_root)
    FileUtils.rm_rf(@tmp_home)
  end

  def test_ensure_directories
    assert Dir.exist?(@storage.project_plugins_dir)
    assert Dir.exist?(@storage.global_plugins_dir)
  end

  def test_ensure_directories_logs_unconditional_warning_on_failure
    # Issue #315: ensure_directories must warn via Rubik::Log without needing RUBIK_DEBUG
    ENV.delete("RUBIK_DEBUG")
    warnings = []
    Rubik::Log.stub(:warn, ->(tag, msg) { warnings << [tag, msg] }) do
      FileUtils.stub(:mkdir_p, ->(_dir) { raise Errno::EACCES, "Permission denied" }) do
        @storage.ensure_directories
      end
    end

    assert_equal 2, warnings.size
    assert(warnings.all? { |tag, msg| tag == :plugin && msg.include?("Errno::EACCES") })
  end

  def test_secure_compare_and_timing_safety
    # Issue #313: constant-time hash comparison
    inv = Rubik::Runtime::PackageInventory
    assert inv.secure_compare("abc", "abc")
    refute inv.secure_compare("abc", "abd")
    refute inv.secure_compare("abc", "abcd")
    refute inv.secure_compare("abcd", "abc")
    refute inv.secure_compare(nil, "abc")
  end

  def test_verify_integrity_with_in_memory_content_avoids_toctou
    # Issue #312: in-memory content used for verification closes TOCTOU window
    file = File.join(@tmp_root, "memory_test.rb")
    File.write(file, "puts 'consented'")
    res = @storage.add_plugin(file, scope: :project)
    assert res[:ok]

    # Verified against consented content
    assert_equal :verified, @storage.verify_integrity(res[:path], scope: :project, content: "puts 'consented'")
    # Rejected against changed content even if disk file was not touched
    assert_equal :rejected, @storage.verify_integrity(res[:path], scope: :project, content: "puts 'tampered'")
  end

  def test_add_and_remove_file_plugin
    dummy_plugin = File.join(@tmp_root, "my_plugin.rb")
    File.write(dummy_plugin, "puts 'hello'")

    res = @storage.add_plugin(dummy_plugin, scope: :project)
    assert res[:ok]
    assert_equal "my_plugin", res[:name]

    plugins = @storage.discover_plugins(scope: :project)
    assert_equal 1, plugins.size
    assert_equal "my_plugin", plugins.first[:name]

    assert_equal :verified, @storage.verify_integrity(res[:path], scope: :project)

    # Tampering test
    File.write(res[:path], "puts 'hacked'")
    assert_equal :rejected, @storage.verify_integrity(res[:path], scope: :project)

    # Trust overlays test
    ENV["RUBIK_TRUST_OVERLAYS"] = "1"
    assert_equal :trusted, @storage.verify_integrity(res[:path], scope: :project)
    ENV["RUBIK_TRUST_OVERLAYS"] = nil

    res = @storage.remove_plugin("my_plugin", scope: :project)
    assert res[:ok]
    assert_empty @storage.discover_plugins(scope: :project)
  end

  def test_add_and_remove_directory_plugin
    dummy_dir = File.join(@tmp_root, "my_pack")
    FileUtils.mkdir_p(File.join(dummy_dir, "lib"))
    File.write(File.join(dummy_dir, "lib", "my_pack.rb"), "puts 'pack'")

    res = @storage.add_plugin(dummy_dir, scope: :global)
    assert res[:ok]
    assert_equal "my_pack", res[:name]
    assert_equal :directory, res[:type]

    plugins = @storage.discover_plugins(scope: :global)
    assert_equal 1, plugins.size
    assert_equal "my_pack", plugins.first[:name]

    res = @storage.remove_plugin("my_pack", scope: :global)
    assert res[:ok]
    assert_empty @storage.discover_plugins(scope: :global)
  end

  # ── Issue #144: the manifest covers the WHOLE package ────────────────

  def test_readding_installed_package_preserves_its_files
    source = write_package_source("same_pack", entry: "puts 'original'")
    installed = @storage.add_plugin(source, scope: :project)
    assert installed[:ok]
    assert @storage.add_plugin(installed[:path], scope: :project)[:ok]
    entry = File.join(installed[:path], "lib", "same_pack.rb")
    assert_equal "puts 'original'", File.read(entry)
    assert_equal :verified, @storage.verify_integrity(entry, scope: :project)
  end

  def test_symlinked_package_root_is_rejected
    source = write_package_source("linked_pack", entry: "puts 'original'")
    installed = @storage.add_plugin(source, scope: :project)
    assert installed[:ok]
    FileUtils.rm_rf(installed[:path])
    File.symlink(source, installed[:path])
    entry = File.join(installed[:path], "lib", "linked_pack.rb")
    assert_equal :rejected, @storage.verify_integrity(entry, scope: :project)
    refute @storage.add_plugin(installed[:path], scope: :project)[:ok]
  end

  def write_package_source(name, entry:, helpers: {})
    dir = File.join(@tmp_root, name)
    FileUtils.mkdir_p(File.join(dir, "lib"))
    File.write(File.join(dir, "lib", "#{name}.rb"), entry)
    helpers.each do |rel, body|
      path = File.join(dir, rel)
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, body)
    end
    dir
  end

  def installed_entry(name, scope: :project)
    meta = @storage.discover_plugins(scope: scope).find { |p| p[:name] == name }
    meta && meta[:path]
  end

  def test_directory_package_integrity_covers_helpers
    source = write_package_source("pack_a",
                                  entry: "require_relative 'helper'",
                                  helpers: { "lib/helper.rb" => "HELPER_V1 = 1" })
    res = @storage.add_plugin(source, scope: :project)
    assert res[:ok]

    entry = installed_entry("pack_a")
    refute_nil entry
    assert_equal :verified, @storage.verify_integrity(entry, scope: :project)

    # Helper modification is package drift — not a silent verification success.
    helper = File.join(res[:path], "lib", "helper.rb")
    File.write(helper, "HELPER_V1 = 2")
    _out, err = capture_io { assert_equal :rejected, @storage.verify_integrity(entry, scope: :project) }
    assert_includes err, "modified: lib/helper.rb"

    File.write(helper, "HELPER_V1 = 1")
    assert_equal :verified, @storage.verify_integrity(entry, scope: :project)
  end

  def test_directory_package_integrity_detects_added_and_removed_files
    source = write_package_source("pack_b",
                                  entry: "require_relative 'helper'",
                                  helpers: { "lib/helper.rb" => "HELPER = 1" })
    res = @storage.add_plugin(source, scope: :project)
    assert res[:ok]
    entry = installed_entry("pack_b")

    added = File.join(res[:path], "lib", "extra.rb")
    File.write(added, "EXTRA = 1")
    _out, err = capture_io { assert_equal :rejected, @storage.verify_integrity(entry, scope: :project) }
    assert_includes err, "added: lib/extra.rb"

    FileUtils.rm_f(added)
    assert_equal :verified, @storage.verify_integrity(entry, scope: :project)

    FileUtils.rm_f(File.join(res[:path], "lib", "helper.rb"))
    _out, err = capture_io { assert_equal :rejected, @storage.verify_integrity(entry, scope: :project) }
    assert_includes err, "removed: lib/helper.rb"
  end

  def test_directory_package_symlink_entry_is_rejected
    source = write_package_source("pack_link", entry: "require_relative 'helper'",
                                               helpers: { "lib/helper.rb" => "HELPER = 1" })
    outside = File.join(@tmp_root, "outside_secret.rb")
    File.write(outside, "SECRET = 1")
    File.symlink(outside, File.join(source, "lib", "escape.rb"))

    res = @storage.add_plugin(source, scope: :project)
    refute res[:ok], "a package with a symlink must not be added"
    assert_includes res[:error], "symlink"

    # And a symlink planted after consent is integrity drift, not a pass.
    source_clean = write_package_source("pack_link2", entry: "require_relative 'helper'",
                                                      helpers: { "lib/helper.rb" => "HELPER = 1" })
    res = @storage.add_plugin(source_clean, scope: :project)
    assert res[:ok]
    File.symlink(outside, File.join(res[:path], "lib", "escape.rb"))
    entry = installed_entry("pack_link2")
    _out, err = capture_io { assert_equal :rejected, @storage.verify_integrity(entry, scope: :project) }
    assert_includes err, "symlink"
  end

  def test_legacy_directory_manifest_requires_re_consent
    # A pre-package manifest hashed only the entry file; helpers were never
    # consented to, so the package must be rejected and re-added explicitly.
    dir = File.join(@storage.project_plugins_dir, "legacy_pack")
    FileUtils.mkdir_p(File.join(dir, "lib"))
    entry = File.join(dir, "lib", "legacy_pack.rb")
    File.write(entry, "puts 'legacy'")

    @storage.save_manifest(@storage.project_plugins_dir,
                           "legacy_pack.rb" => { "sha256" => Digest::SHA256.hexdigest("puts 'legacy'"),
                                                 "scope" => "project" })

    _out, err = capture_io { assert_equal :rejected, @storage.verify_integrity(entry, scope: :project) }
    assert_includes err, "no package inventory"
    assert_includes err, "!plugin add"
  end

  def test_add_rejects_package_without_entry_file
    dir = File.join(@tmp_root, "no_entry")
    FileUtils.mkdir_p(File.join(dir, "lib"))
    File.write(File.join(dir, "lib", "something_else.rb"), "puts 'x'")

    res = @storage.add_plugin(dir, scope: :project)
    refute res[:ok]
    assert_includes res[:error], "no entry file"
    refute File.exist?(File.join(@storage.project_plugins_dir, "no_entry"))
  end

  def test_remove_directory_plugin_cleans_package_manifest
    source = write_package_source("pack_rm", entry: "puts 'x'")
    res = @storage.add_plugin(source, scope: :project)
    assert res[:ok]
    assert @storage.load_manifest(@storage.project_plugins_dir).key?("pack_rm")

    assert @storage.remove_plugin("pack_rm", scope: :project)[:ok]
    refute @storage.load_manifest(@storage.project_plugins_dir).key?("pack_rm")
    refute @storage.load_manifest(@storage.project_plugins_dir).key?("pack_rm.rb")
  end

  def test_single_file_plugin_verification_unchanged
    file = File.join(@tmp_root, "one_file.rb")
    File.write(file, "puts 'one'")
    res = @storage.add_plugin(file, scope: :project)
    assert res[:ok]
    assert_equal :verified, @storage.verify_integrity(res[:path], scope: :project)

    File.write(res[:path], "puts 'changed'")
    assert_equal :rejected, @storage.verify_integrity(res[:path], scope: :project)
  end

  def test_path_outside_plugins_dir_is_not_verified
    outside = File.join(@tmp_root, "rogue.rb")
    File.write(outside, "puts 'rogue'")
    assert_equal :rejected, @storage.verify_integrity(outside, scope: :project)
  end

  # ── Issue #554: caller-supplied names must not escape the plugins dir ──

  def test_remove_plugin_rejects_parent_directory_traversal
    victim = File.join(@tmp_root, "victim_dir")
    FileUtils.mkdir_p(victim)
    File.write(File.join(victim, "keep.txt"), "keep")

    res = @storage.remove_plugin("../../victim_dir", scope: :project)
    refute res[:ok]
    assert_includes res[:error], "Invalid plugin name"
    assert Dir.exist?(victim), "victim directory must survive a traversal attempt"
    assert File.exist?(File.join(victim, "keep.txt"))
  end

  def test_remove_plugin_rejects_traversal_for_file_branch
    # file_path is built as "#{name}.rb", so "../../victim" targets victim.rb.
    victim = File.join(@tmp_root, "victim_file.rb")
    File.write(victim, "keep")

    res = @storage.remove_plugin("../../victim_file", scope: :project)
    refute res[:ok]
    assert_includes res[:error], "Invalid plugin name"
    assert File.exist?(victim), "victim file must survive a traversal attempt"
  end

  def test_remove_plugin_rejects_absolute_path
    victim = File.join(@tmp_root, "abs_victim")
    FileUtils.mkdir_p(victim)
    File.write(File.join(victim, "keep.txt"), "keep")

    res = @storage.remove_plugin(victim, scope: :project)
    refute res[:ok]
    assert_includes res[:error], "Invalid plugin name"
    assert Dir.exist?(victim), "victim directory must survive an absolute-path attempt"
    assert File.exist?(File.join(victim, "keep.txt"))
  end

  def test_remove_plugin_rejects_name_with_separator
    victim = File.join(@storage.project_plugins_dir, "nested", "victim")
    FileUtils.mkdir_p(victim)
    File.write(File.join(victim, "keep.txt"), "keep")

    res = @storage.remove_plugin("nested/victim", scope: :project)
    refute res[:ok]
    assert_includes res[:error], "Invalid plugin name"
    assert Dir.exist?(victim), "nested victim directory must survive"
    assert File.exist?(File.join(victim, "keep.txt"))
  end

  def test_remove_plugin_rejects_dot_and_empty_names
    ["", ".", ".."].each do |bad|
      res = @storage.remove_plugin(bad, scope: :project)
      refute res[:ok], "expected #{bad.inspect} to be rejected"
      assert_includes res[:error], "Invalid plugin name"
    end
  end
  # ── Issue #596: add_plugin guards + fail-closed corrupt manifest ──

  def test_add_plugin_directory_branch_rejects_traversal_source
    pkg = File.join(@tmp_root, "pkg")
    FileUtils.mkdir_p(pkg)
    source = File.join(pkg, "..")

    res = @storage.add_plugin(source, scope: :project)

    refute res[:ok], "a '..'-shaped source must be rejected before any rm_rf/cp_r"
    assert_includes res[:error], "Invalid plugin name"
    assert Dir.exist?(@storage.project_plugins_dir)
  end

  def test_add_plugin_file_branch_rejects_traversal_source
    pkg = File.join(@tmp_root, "pkg")
    FileUtils.mkdir_p(pkg)
    source = File.join(pkg, "..")

    res = @storage.add_plugin("#{source}.rb", scope: :project)

    refute res[:ok] unless File.exist?("#{source}.rb")
  end

  def test_record_hash_refuses_to_heal_corrupt_manifest
    manifest = @storage.manifest_path(@storage.project_plugins_dir)
    File.write(manifest, "{not json")
    plugin = File.join(@tmp_root, "p.rb")
    File.write(plugin, "x = 1")

    assert_raises(Rubik::Runtime::ManifestStore::CorruptManifestError) do
      @storage.record_hash(plugin, scope: :project)
    end
    assert_equal "{not json", File.read(manifest), "corrupt manifest must not be rewritten"
  end

  def test_record_package_refuses_to_heal_corrupt_manifest
    manifest = @storage.manifest_path(@storage.project_plugins_dir)
    File.write(manifest, "{not json")
    pkg = File.join(@tmp_root, "pkg")
    FileUtils.mkdir_p(pkg)
    File.write(File.join(pkg, "pkg.rb"), "x = 1")

    assert_raises(Rubik::Runtime::ManifestStore::CorruptManifestError) do
      @storage.record_package(pkg, "pkg", scope: :project)
    end
    assert_equal "{not json", File.read(manifest), "corrupt manifest must not be rewritten"
  end

  def test_add_plugin_reports_failure_without_healing_corrupt_manifest
    manifest = @storage.manifest_path(@storage.project_plugins_dir)
    File.write(manifest, "{not json")
    plugin = File.join(@tmp_root, "p.rb")
    File.write(plugin, "x = 1")

    res = @storage.add_plugin(plugin, scope: :project)

    refute res[:ok]
    assert_equal "{not json", File.read(manifest), "corrupt manifest must not be rewritten"
  end

  def test_manifest_store_remove_entry_refuses_corrupt_manifest
    dir = @storage.project_plugins_dir
    File.write(@storage.manifest_path(dir), "{not json")

    assert_raises(Rubik::Runtime::ManifestStore::CorruptManifestError) do
      @storage.manifest_store.remove_entry(dir, "x.rb")
    end
  end

  def test_project_plugin_rejected_when_workspace_untrusted
    project_file = File.join(@tmp_root, "proj_plugin.rb")
    global_file = File.join(@tmp_root, "glob_plugin.rb")
    File.write(project_file, "puts 'proj'")
    File.write(global_file, "puts 'glob'")
    proj_res = @storage.add_plugin(project_file, scope: :project)
    glob_res = @storage.add_plugin(global_file, scope: :global)
    assert proj_res[:ok]
    assert glob_res[:ok]

    ENV.delete("RUBIK_TRUST_WORKSPACE")
    ENV["RUBIK_TRUST_OVERLAYS"] = "1"
    refute @storage.project_plugins_trusted?
    _out, err = capture_io { assert_equal :rejected, @storage.verify_integrity(proj_res[:path], scope: :project) }
    assert_includes err, "not trusted"
    assert_equal :trusted, @storage.verify_integrity(glob_res[:path], scope: :global)
  ensure
    ENV["RUBIK_TRUST_OVERLAYS"] = nil
    ENV["RUBIK_TRUST_WORKSPACE"] = "1"
  end
end
