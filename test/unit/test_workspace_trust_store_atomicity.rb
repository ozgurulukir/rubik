# frozen_string_literal: true

require_relative "../test_helper"
require "minitest/mock"
require "yaml"
require "yaml/store"
require "rubik/security/workspace_trust_store"
require "rubik/cli/workspace_trust"

# Issue #807: the trust store used to be saved through YAML::Store's
# in-place truncating strategy, so a crash mid-write tore the document and
# the fail-closed trusted? silently demoted every workspace at once. These
# tests pin crash durability rather than just content: a failed save must
# leave the previous bytes untouched, trusted? must survive an interrupted
# save, corrupt reads must stay fail-closed, and the store must stay
# owner-only (0600) across atomic renames.
class TestWorkspaceTrustStoreAtomicity < Minitest::Test
  KEY = Rubik::Security::WorkspaceTrustStore::TRUSTED_WORKSPACES_KEY

  def setup
    @workspace_a = File.realpath(Dir.mktmpdir("rubik_trust_ws_a"))
    @workspace_b = File.realpath(Dir.mktmpdir("rubik_trust_ws_b"))
    @home = Dir.mktmpdir("rubik_trust_store_home")
    @store_path = File.join(@home, ".rubik", "trusted_workspaces.yml")
  end

  def teardown
    remove_temp_dir(@workspace_a)
    remove_temp_dir(@workspace_b)
    remove_temp_dir(@home)
  end

  def test_failed_save_leaves_previous_store_bytes_untouched
    Rubik::Security::WorkspaceTrustStore.add_trusted_workspace(@workspace_a, store_path: @store_path)
    original = File.binread(@store_path)

    assert_raises(IOError) do
      with_power_cut_mid_write do
        Rubik::Security::WorkspaceTrustStore.add_trusted_workspace(@workspace_b, store_path: @store_path)
      end
    end

    assert_equal original, File.binread(@store_path),
                 "a failed save must not truncate or rewrite the previously trusted bytes"
    assert_empty Dir.glob("#{@store_path}.tmp.*"), "the in-flight temp file must be cleaned up"
  end

  def test_trusted_survives_simulated_interrupted_save
    Rubik::Security::WorkspaceTrustStore.add_trusted_workspace(@workspace_a, store_path: @store_path)

    assert_raises(IOError) do
      with_power_cut_mid_write do
        Rubik::Security::WorkspaceTrustStore.add_trusted_workspace(@workspace_b, store_path: @store_path)
      end
    end

    assert Rubik::Security::WorkspaceTrustStore.trusted?(@workspace_a, store_path: @store_path),
           "an interrupted save must not demote a previously trusted workspace"
    refute Rubik::Security::WorkspaceTrustStore.trusted?(@workspace_b, store_path: @store_path)
  end

  def test_cli_trust_failure_keeps_prior_trust_intact
    Rubik::CLI::WorkspaceTrust.trust!(@workspace_a, store_path: @store_path)
    original = File.binread(@store_path)

    assert_raises(IOError) do
      with_power_cut_mid_write do
        Rubik::CLI::WorkspaceTrust.trust!(@workspace_b, store_path: @store_path)
      end
    end

    assert_equal original, File.binread(@store_path)
    assert Rubik::CLI::WorkspaceTrust.trusted?(@workspace_a, store_path: @store_path)
  end

  def test_store_stays_owner_only_across_saves
    skip if Rubik::Platform.windows?

    Rubik::CLI::WorkspaceTrust.trust!(@workspace_a, store_path: @store_path)
    assert_equal 0o600, File.stat(@store_path).mode & 0o777

    Rubik::Security::WorkspaceTrustStore.add_trusted_workspace(@workspace_b, store_path: @store_path)
    assert_equal 0o600, File.stat(@store_path).mode & 0o777,
                 "atomic_write must carry the 0600 mode onto its temp file before the rename"

    fresh = File.join(@home, ".rubik", "fresh_store.yml")
    Rubik::Security::WorkspaceTrustStore.add_trusted_workspace(@workspace_b, store_path: fresh)
    assert_equal 0o600, File.stat(fresh).mode & 0o777,
                 "a brand-new store inherits the temp file's 0600 without an explicit pre-create"
  end

  def test_corrupt_store_reads_fail_closed_without_raising
    FileUtils.mkdir_p(File.dirname(@store_path))
    ["\xFF\xFE{{{not yaml",
     "---\n#{KEY}:\n- \"/unterminated",
     "just a scalar",
     "",
     "---\n- a\n- b\n"].each do |content|
      File.write(@store_path, content)
      assert_equal false, Rubik::Security::WorkspaceTrustStore.trusted?(@workspace_a, store_path: @store_path),
                   "corrupt store (#{content.inspect}) must read as untrusted, not raise"
    end
  end

  def test_reads_stay_compatible_with_legacy_yaml_store_files
    FileUtils.mkdir_p(File.dirname(@store_path))
    legacy = YAML::Store.new(@store_path, true)
    legacy.transaction { |store| store[KEY] = [@workspace_a] }

    assert Rubik::Security::WorkspaceTrustStore.trusted?(@workspace_a, store_path: @store_path),
           "stores written by older Rubik versions must stay readable"

    Rubik::Security::WorkspaceTrustStore.add_trusted_workspace(@workspace_b, store_path: @store_path)

    assert Rubik::Security::WorkspaceTrustStore.trusted?(@workspace_a, store_path: @store_path)
    assert Rubik::Security::WorkspaceTrustStore.trusted?(@workspace_b, store_path: @store_path)
  end

  def test_written_document_stays_plain_yaml_with_the_legacy_shape
    Rubik::Security::WorkspaceTrustStore.add_trusted_workspace(@workspace_a, store_path: @store_path)

    table = YAML.safe_load_file(@store_path)
    assert_equal({ KEY => [@workspace_a] }, table)

    legacy = YAML::Store.new(@store_path, true)
    assert_equal [@workspace_a], legacy.transaction(true) { Array(legacy[KEY]) },
                 "the atomic write must stay byte-format compatible with the YAML::Store reader"
  end

  def test_rubik_trust_workspace_override_stays_scoped_to_default_store_path
    snapshot = snapshot_env("RUBIK_TRUST_WORKSPACE")
    ENV["RUBIK_TRUST_WORKSPACE"] = "1"

    refute Rubik::Security::WorkspaceTrustStore.trusted?(@workspace_a, store_path: @store_path),
           "the env override must not cover arbitrary store paths"
    assert Rubik::Security::WorkspaceTrustStore.trusted?(
      @workspace_a, store_path: Rubik::Security::WorkspaceTrustStore.default_store_path
    ), "the env override must keep covering the default store path"

    ENV.delete("RUBIK_TRUST_WORKSPACE")
    refute Rubik::Security::WorkspaceTrustStore.trusted?(
      @workspace_a, store_path: Rubik::Security::WorkspaceTrustStore.default_store_path
    )
  ensure
    restore_env(snapshot)
  end

  # Mirrors test_platform.rb's fsync-failure seam fake: File.open is stubbed so
  # the atomic_write temp file reports a partial write and dies, exercising the
  # cleanup guard instead of merely reasoning about it.
  class PowerCutIO
    def write(*)
      raise IOError, "power cut mid-write"
    end

    def flush = true

    def fsync = true

    def close = true
  end

  private

  def with_power_cut_mid_write(&)
    real_open = File.method(:open)
    File.stub(:open, lambda { |path, *args, &blk|
      if path.to_s.include?(".tmp.")
        blk.call(PowerCutIO.new)
      else
        real_open.call(path, *args, &blk)
      end
    }, &)
  end
end
