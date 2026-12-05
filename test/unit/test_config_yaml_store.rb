# frozen_string_literal: true

require_relative "../test_helper"

class TestConfigYamlStore < Minitest::Test
  def setup
    @temp_root = Dir.mktmpdir("rubik_project_yaml_store")
    @temp_home = Dir.mktmpdir("rubik_home_yaml_store")
  end

  def teardown
    FileUtils.remove_entry(@temp_root)
    FileUtils.remove_entry(@temp_home)
  end

  def test_store_for_caches_instances_by_path
    config = Rubik::Config.new(root_dir: @temp_root, home_dir: @temp_home)
    store1 = config.store_for(:global)
    store2 = config.store_for(:global)
    assert_same store1, store2

    proj_store1 = config.store_for(:project)
    proj_store2 = config.store_for(:project)
    assert_same proj_store1, proj_store2

    refute_same store1, proj_store1
  end

  def test_transaction_read_and_write
    config = Rubik::Config.new(root_dir: @temp_root, home_dir: @temp_home)

    config.transaction(:project) do |store|
      store["custom_section"] = { "enabled" => true, "count" => 42 }
    end

    res = config.transaction(:project, read_only: true) do |store|
      store["custom_section"]
    end

    assert_equal({ "enabled" => true, "count" => 42 }, res)
  end

  def test_transaction_abort_rollbacks_changes
    config = Rubik::Config.new(root_dir: @temp_root, home_dir: @temp_home)

    config.transaction(:global) do |store|
      store["initial_key"] = "original_value"
    end

    config.transaction(:global) do |store|
      store["initial_key"] = "modified_value"
      store["temp_key"] = "should_not_exist"
      store.abort
    end

    config.transaction(:global, read_only: true) do |store|
      assert_equal "original_value", store["initial_key"]
      assert_nil store["temp_key"]
    end
  end

  def test_save_atomic_merge_and_persistence
    config = Rubik::Config.new(root_dir: @temp_root, home_dir: @temp_home)

    # Pre-populate store with custom root
    config.transaction(:global) do |store|
      store["custom_root"] = "persisted_value"
    end

    config.set("model.name", "llama3.3", persist: :global)

    config.transaction(:global, read_only: true) do |store|
      assert_equal "llama3.3", store["model"]["name"]
      assert_equal "persisted_value", store["custom_root"]
    end
  end

  def test_save_handles_schema_validation_error_with_abort
    config = Rubik::Config.new(root_dir: @temp_root, home_dir: @temp_home)

    # Save a valid state first
    config.set("model.provider", "ollama", persist: :global)

    # Force an invalid non-hash data structure
    config.instance_variable_set(:@data, "invalid_non_hash")
    res = config.save!(:global)

    assert_equal false, res[:ok]
    assert_includes res[:error], "Configuration must be a Hash"

    # Reload and verify previous state was preserved
    reloaded = Rubik::Config.new(root_dir: @temp_root, home_dir: @temp_home)
    assert_equal "ollama", reloaded.fetch("model.provider")
  end

  def test_concurrent_transactions_thread_safety
    config = Rubik::Config.new(root_dir: @temp_root, home_dir: @temp_home)
    threads = []
    iterations = 20

    iterations.times do
      threads << Thread.new do
        config.transaction(:global) do |store|
          current = store["thread_counter"] || 0
          store["thread_counter"] = current + 1
        end
      end
    end

    threads.each(&:join)

    final_count = config.transaction(:global, read_only: true) do |store|
      store["thread_counter"]
    end

    assert_equal iterations, final_count
  end

  def test_root_deletion_via_transaction
    config = Rubik::Config.new(root_dir: @temp_root, home_dir: @temp_home)

    # Store initial roots
    config.transaction(:global) do |store|
      store["obsolete_root"] = { "temp" => true }
      store["keep_root"] = "value"
    end

    config.transaction(:global) do |store|
      store.delete("obsolete_root")
    end

    config.transaction(:global, read_only: true) do |store|
      assert_nil store["obsolete_root"]
      assert_includes store.roots, "keep_root"
      refute_includes store.roots, "obsolete_root"
    end
  end

  def test_backwards_compatibility_with_plain_yaml_files
    # Simulate a config.yml created by standard YAML.dump
    global_dir = File.join(@temp_home, ".rubik")
    FileUtils.mkdir_p(global_dir)
    raw_yaml = <<~YAML
      model:
        provider: custom_ollama
        name: llama3-custom
        host: http://localhost:11434
      tools:
        timeout_seconds: 45
    YAML
    File.write(File.join(global_dir, "config.yml"), raw_yaml)

    config = Rubik::Config.new(root_dir: @temp_root, home_dir: @temp_home)
    assert_equal "custom_ollama", config.fetch("model.provider")
    assert_equal "llama3-custom", config.fetch("model.name")
    assert_equal 45, config.fetch("tools.timeout_seconds")
  end

  def test_deep_stringify_keys_with_symbols_and_nested_structures
    config = Rubik::Config.new(root_dir: @temp_root, home_dir: @temp_home)
    input = {
      model: { provider: :custom, name: "model-x" },
      list: [{ nested_key: :nested_val }, 123, "text"]
    }
    stringified = config.send(:deep_stringify_keys, input)

    expected = {
      "model" => { "provider" => :custom, "name" => "model-x" },
      "list" => [{ "nested_key" => :nested_val }, 123, "text"]
    }
    assert_equal expected, stringified
  end

  def test_read_only_transaction_prevents_modifications
    config = Rubik::Config.new(root_dir: @temp_root, home_dir: @temp_home)

    assert_raises(PStore::Error) do
      config.transaction(:project, read_only: true) do |store|
        store["illegal_write"] = "fail"
      end
    end
  end

  def test_sidecar_lock_files_are_created_for_both_scopes
    config = Rubik::Config.new(root_dir: @temp_root, home_dir: @temp_home)

    assert config.set("ui.color", "never", persist: :global)[:ok]
    assert File.exist?("#{config.global_config_path}.lock"),
           "global saves must create (and keep) their sidecar lock file"

    assert config.set("ui.verbosity", "debug", persist: :project)[:ok]
    assert File.exist?("#{config.project_config_path}.lock"),
           "project saves must create (and keep) their sidecar lock file"
  end

  def test_save_blocks_until_the_sidecar_flock_is_released
    config = Rubik::Config.new(root_dir: @temp_root, home_dir: @temp_home)
    # A second open file description contends on the flock exactly like a
    # second rubik process would. The holder intentionally stays open across
    # the contention window, so the blockless form is load-bearing here.
    holder = File.open("#{config.global_config_path}.lock", File::RDWR | File::CREAT, 0o600) # rubocop:disable Style/FileOpen
    holder.flock(File::LOCK_EX)

    saver = Thread.new { config.set("ui.color", "never", persist: :global) }

    sleep 0.3
    refute_equal false, saver.status, "save! must wait on the sidecar flock while another holder keeps it"

    holder.flock(File::LOCK_UN)
    holder.close
    holder = nil

    refute_nil saver.join(10), "save! must complete after the lock is released"
    res = saver.value
    assert res[:ok]
    assert_equal "never", config.fetch("ui.color")
  ensure
    holder&.close
    saver&.join(5)
    saver&.kill
  end

  # Issue #772 lock-in (raised again by #807): save! ends in
  # Platform.atomic_write, so a failure during the write must surface as an
  # ok:false result while the previous on-disk bytes stay byte-identical —
  # never a truncated half-document that would fail to boot.
  def test_save_failure_mid_write_preserves_original_bytes
    config = Rubik::Config.new(root_dir: @temp_root, home_dir: @temp_home)
    assert config.set("model.provider", "ollama", persist: :global)[:ok]
    path = config.global_config_path
    original = File.binread(path)

    real_open = File.method(:open)
    result = nil
    File.stub(:open, lambda { |open_path, *args, &blk|
      if open_path.to_s.include?(".tmp.")
        blk.call(MidWriteBoomIO.new)
      else
        real_open.call(open_path, *args, &blk)
      end
    }) do
      result = config.set("model.provider", "mistral", persist: :global)
    end

    refute result[:ok], "a torn save must surface its failure instead of reporting ok"
    assert_includes result[:error], "power cut mid-write"
    assert_equal original, File.binread(path),
                 "a failed save must leave the original config bytes untouched"
    assert_empty Dir.glob("#{path}.tmp.*"), "the in-flight temp file must be cleaned up"

    reloaded = Rubik::Config.new(root_dir: @temp_root, home_dir: @temp_home)
    assert_equal "ollama", reloaded.fetch("model.provider")
  end

  # Fake target for File.open whose write explodes mid-atomic-write, mirroring
  # test_platform.rb's FsyncBoomIO seam fake.
  class MidWriteBoomIO
    def write(*)
      raise IOError, "power cut mid-write"
    end

    def flush = true

    def fsync = true

    def close = true
  end
end
