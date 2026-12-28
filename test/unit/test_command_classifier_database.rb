# frozen_string_literal: true

require_relative "../test_helper"
require_relative "../../lib/rubik/security/classifier/database"

class TestCommandClassifierDatabase < Minitest::Test
  Database = Rubik::Security::Classifier::CommandDatabase

  def setup
    @db = Database.new
  end

  def test_loads_190_plus_commands
    # 191 yaml files + pwsh builtins
    assert @db.size >= 190
    assert @db.key?("git")
    assert @db.key?("kubectl")
    assert @db.key?("docker")
    assert @db.key?("curl")

    new_tools = ["ruby", "bundle", "rake", "rspec", "rubocop", "gem", "zig", "cmake", "ctest", "gcc", "clang", "clang-format", "rustc", "gofmt", "bun", "biome"]
    new_tools.each do |tool|
      assert @db.key?(tool), "Database should include #{tool}"
    end
  end

  def test_bundle_delegation_structure
    bundle_def = @db["bundle"]
    assert bundle_def
    assert_equal :local_effects, bundle_def.classification
    assert bundle_def.subcommands.key?("exec")
    exec_sub = bundle_def.subcommands["exec"]
    assert exec_sub.delegates_to
    assert_equal :rest_are_argv, exec_sub.delegates_to.mode
    assert exec_sub.subcommands.key?("rake")
    assert exec_sub.subcommands.key?("rspec")
    assert exec_sub.subcommands.key?("rubocop")
    assert_equal :readonly, exec_sub.subcommands["rubocop"].classification
  end

  def test_python_subcommands_structure
    ["python", "python3"].each do |py|
      py_def = @db[py]
      assert py_def
      assert_equal :dangerous, py_def.classification
      assert py_def.global_options.key?("-m")
      ["unittest", "pytest", "mypy", "ruff"].each do |sub|
        assert py_def.subcommands.key?(sub), "#{py} should have #{sub} subcommand"
        assert_equal :local_effects, py_def.subcommands[sub].classification
      end
      assert py_def.options.key?("-c")
      assert_equal :dangerous, py_def.options["-c"].overrides
    end
  end

  def test_pnpm_subcommands_structure
    pnpm_def = @db["pnpm"]
    assert pnpm_def
    ["test", "t", "run", "run-script"].each do |sub|
      assert pnpm_def.subcommands.key?(sub), "pnpm should have #{sub} subcommand"
      assert_equal :local_effects, pnpm_def.subcommands[sub].classification
    end
  end

  def test_ruby_options_structure
    ruby_def = @db["ruby"]
    assert ruby_def
    assert_equal :local_effects, ruby_def.classification
    assert_equal :readonly, ruby_def.global_options["-c"].overrides
    assert_equal :readonly, ruby_def.global_options["-v"].overrides
    assert_equal :dangerous, ruby_def.options["-e"].overrides
  end

  def test_database_reload_and_cache_invalidation
    ruby_def = @db["ruby"]
    assert ruby_def
    cache = @db.instance_variable_get(:@cache)
    assert cache.key?("ruby")

    @db.reload!
    assert_empty cache
    assert @db.key?("ruby")
    reloaded_ruby = @db["ruby"]
    assert reloaded_ruby
    assert cache.key?("ruby")
  end

  def test_lazy_loading_cache
    # Inspect cache before accessing git
    cache = @db.instance_variable_get(:@cache)
    cache.key?("git")

    git_def = @db["git"]
    assert_equal "git", git_def.command
    assert git_def.subcommands.key?("commit")
    assert git_def.subcommands.key?("status")

    # Now git must be cached
    assert cache.key?("git")
  end

  def test_boolean_commands_handling
    true_def = @db["true"]
    assert true_def
    assert_equal "true", true_def.command
    assert_equal :readonly, true_def.classification

    false_def = @db["false"]
    assert false_def
    assert_equal "false", false_def.command
    assert_equal :readonly, false_def.classification
  end

  def test_alias_of_resolution
    # la is alias of ls
    la_def = @db["la"]
    return unless la_def&.alias_of

    assert_equal "ls", la_def.alias_of
    resolved = @db.resolve_alias(la_def)
    assert_equal "ls", resolved.command
  end

  def test_pwsh_builtins_lookup
    rm_item = @db.get("Remove-Item", shell: :powershell)
    assert rm_item
    assert_equal "Remove-Item", rm_item.command
    assert_equal :local_effects, rm_item.classification

    gci = @db.get("Get-ChildItem", shell: :powershell)
    assert gci
    assert_equal :readonly, gci.classification
  end

  def test_key_keys_size_are_consistent
    assert @db.key?("git")
    refute @db.key?("definitely-not-a-command-xyz")
    assert_includes @db.keys, "git"
    assert_equal @db.keys.size, @db.size
  end

  # #540: key?/keys/size must hold the same monitor as get/reload!.
  # A tracking Hash records whether the monitor was owned at access time.
  def test_readers_hold_monitor_while_touching_index
    db = @db
    checked = []
    tracking = Class.new(Hash) do
      define_method(:key?) do |key|
        checked << db.mon_owned?
        super(key)
      end
      define_method(:keys) do
        checked << db.mon_owned?
        super()
      end
    end.new
    db.instance_variable_set(:@files, tracking)
    db.instance_variable_set(:@cache, {})

    db.key?("git")
    db.keys
    db.size

    refute_empty checked
    assert checked.all?, "index readers must run under the database monitor"
  end

  def test_readers_are_safe_during_concurrent_reload
    errors = []
    workers = 4.times.map do
      Thread.new do
        40.times do
          @db.key?("git")
          @db.keys
          @db.size
        end
      rescue StandardError => e
        errors << "#{e.class}: #{e.message}"
      end
    end
    reloader = Thread.new { 20.times { @db.reload! } }
    (workers + [reloader]).each(&:join)

    assert_empty errors
    assert @db.key?("git"), "database is intact after reload"
  end

  def test_thread_safety
    threads = 10.times.map do
      Thread.new do
        ["git", "kubectl", "docker", "ls", "cat", "grep", "curl", "true", "false"].each do |cmd|
          def_cmd = @db[cmd]
          assert def_cmd
        end
      end
    end
    threads.each(&:join)
  end

  def test_user_yaml_cannot_downgrade_builtin_command
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "rm.yaml"), <<~YAML)
        command: rm
        classification: READONLY
      YAML

      db = Database.new(user_dir: dir)
      rm_def = db["rm"]
      assert_equal @db["rm"].classification, rm_def.classification
    end
  end

  def test_user_yaml_can_escalate_builtin_command
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "ls.yaml"), <<~YAML)
        command: ls
        classification: DANGEROUS
      YAML

      db = Database.new(user_dir: dir)
      ls_def = db["ls"]
      assert_equal :dangerous, ls_def.classification
    end
  end

  def test_user_yaml_cannot_drop_builtin_option_and_global_option_overrides
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "find.yaml"), "command: find\nclassification: READONLY\nstrict: false\n")
      File.write(File.join(dir, "rm.yaml"), "command: rm\nclassification: LOCAL_EFFECTS\nstrict: false\n")

      db = Database.new(user_dir: dir)
      assert_equal @db["find"].options, db["find"].options
      assert_equal @db["rm"].global_options, db["rm"].global_options
      assert_equal :dangerous, Rubik::Security::Classifier.classify("find . -delete", database: db).classification
      assert_equal :dangerous, Rubik::Security::Classifier.classify("rm --no-preserve-root foo", database: db).classification
    end
  end

  def test_downgrades_builtin_checks_all_safety_invariants
    downgrades = lambda do |cmd, **changes|
      base = @db[cmd]
      @db.send(:downgrades_builtin?, base, base.with(**changes))
    end

    assert downgrades.call("sudo", strict: false), "relaxing strict must be rejected"
    assert downgrades.call("awk", risk: :low), "lowering risk must be rejected"
    assert downgrades.call("sudo", delegates_to: nil), "dropping delegates_to must be rejected"
    assert downgrades.call("sudo", delegates_to: @db["sudo"].delegates_to.with(min_classification: :local_effects)),
           "lowering delegation floor must be rejected"
    assert downgrades.call("gradlew", subcommand_mode: :hierarchical), "weakening subcommand_mode must be rejected"
    assert downgrades.call("find", options: {}), "dropping option overrides must be rejected"
    assert downgrades.call("rm", global_options: {}), "dropping global option overrides must be rejected"
    assert downgrades.call("awk", options: @db["awk"].options.merge(
      "-i" => @db["awk"].options["-i"].with(overrides: :local_effects, risk: nil)
    )), "lowering option override and risk must be rejected"
    assert downgrades.call("find", options: @db["find"].options.merge(
      "-exec" => @db["find"].options["-exec"].with(
        delegates_to: @db["find"].options["-exec"].delegates_to.with(placeholder_terminator: nil)
      )
    )), "dropping placeholder_terminator must be rejected"

    refute downgrades.call("ls", classification: :dangerous), "tightening classification is allowed"
    refute downgrades.call("find", strict: true), "tightening strict is allowed"
  end

  def test_user_yaml_can_add_constraints_while_preserving_builtin_options
    Dir.mktmpdir do |dir|
      builtin = @db["find"]
      File.write(File.join(dir, "find.yaml"), <<~YAML)
        command: find
        classification: READONLY
        strict: false
        global_options:
          --help: {overrides: READONLY}
        options:
          -delete: {overrides: DANGEROUS}
          -fprint: {takes_value: true, overrides: DANGEROUS}
          -fprintf: {takes_value: true, overrides: DANGEROUS}
          -fls: {takes_value: true, overrides: DANGEROUS}
          -fprint0: {takes_value: true, overrides: DANGEROUS}
          -exec:
            delegates_to:
              mode: terminated_argv
              terminator: ";"
              placeholder_terminator: "+"
          -execdir:
            delegates_to:
              mode: terminated_argv
              terminator: ";"
              placeholder_terminator: "+"
          -ok:
            delegates_to:
              mode: terminated_argv
              terminator: ";"
          -okdir:
            delegates_to:
              mode: terminated_argv
              terminator: ";"
          -newer: {takes_value: true, overrides: DANGEROUS}
      YAML

      db = Database.new(user_dir: dir)
      assert db["find"].options.key?("-newer")
      assert_equal builtin.options["-delete"].overrides, db["find"].options["-delete"].overrides
      assert_equal :dangerous, Rubik::Security::Classifier.classify("find . -delete", database: db).classification
    end
  end

  def test_docker_and_npm_subcommand_definitions
    docker = @db["docker"]
    assert docker.subcommands.key?("container")
    assert docker.subcommands.key?("image")
    assert docker.subcommands.key?("context")
    assert_equal :dangerous, docker.subcommands["container"].subcommands["run"].classification
    assert_equal :readonly, docker.subcommands["container"].subcommands["ls"].classification
    assert_equal :dangerous, docker.subcommands["image"].subcommands["rm"].classification
    assert_equal :readonly, docker.subcommands["context"].subcommands["ls"].classification

    npm = @db["npm"]
    assert_equal :dangerous, npm.subcommands["exec"].classification
  end
end
