# frozen_string_literal: true

require_relative "../test_helper"

class TestSubagentEditingAndTestIsolation < Minitest::Test
  def setup
    @tmpdir = Dir.mktmpdir("rubik_subagent_editing_test")
    @root_context = Rubik::Runtime::Context.new
    @buffer_manager = Rubik::Buffer::Manager.new(root_dir: @tmpdir)
    @tool_registry = Rubik::Tools::Registry.build_default(
      buffer_manager: @buffer_manager,
      root_dir: @tmpdir
    )
    @config = Rubik::Config.new
    @config.set("subagents.auto_apply_buffer", true)
    @supervisor = Rubik::Orchestrator::Subagent::Supervisor.new(
      root_context: @root_context,
      buffer_manager: @buffer_manager,
      tool_registry: @tool_registry,
      config: @config,
      root_dir: @tmpdir
    )
  end

  def teardown
    @supervisor&.shutdown_all
    @root_context&.dispose unless @root_context&.disposed?
    # remove_temp_dir retries EACCES: a subagent worker thread's ensure
    # block (transcript save) can still hold a file when teardown fires.
    remove_temp_dir(@tmpdir) if File.directory?(@tmpdir)
  end

  def test_coder_archetype_includes_apply_buffer_in_toolset
    inst = @supervisor.spawn(
      type_name: "coder",
      role: "Editor Subagent",
      prompt: "Draft edits"
    )

    reg = inst.tool_registry
    refute_nil reg.get("apply_buffer"), "apply_buffer must be available in coder toolset"
    refute_nil reg.get("write_file"), "write_file must be available in coder toolset"
    refute_nil reg.get("replace_file_content"), "replace_file_content must be available in coder toolset"
    refute_nil reg.get("run_tests"), "run_tests must be available in coder toolset"

    # Research agent still must not have mutating tools
    research_inst = @supervisor.spawn(
      type_name: "research",
      role: "Explorer Subagent",
      prompt: "Find symbols"
    )
    assert_nil research_inst.tool_registry.get("apply_buffer"), "apply_buffer must be excluded from research subagent"
    assert_nil research_inst.tool_registry.get("write_file"), "write_file must be excluded from research subagent"
  end

  def test_subagent_auto_applies_buffer_before_run_tests
    target_file = File.join(@tmpdir, "code.rb")
    File.write(target_file, "def hello; :old; end\n")

    # Mock provider that stages edit then runs tests
    stage = 0
    provider = Object.new
    provider.define_singleton_method(:complete) do |_hist, _opts = {}|
      stage += 1
      if stage == 1
        Struct.new(:content, :tool_calls).new(
          "Updating code",
          [{ "id" => "c1", "tool" => "replace_file_content",
             "args" => { "path" => "code.rb", "start_line" => 1, "target_content" => ":old", "replacement_content" => ":new" } }]
        )
      elsif stage == 2
        Struct.new(:content, :tool_calls).new(
          "Running tests",
          [{ "id" => "c2", "tool" => "run_tests", "args" => { "language" => "ruby" } }]
        )
      else
        Struct.new(:content, :tool_calls).new("All done", [])
      end
    end

    inst = @supervisor.spawn(
      type_name: "coder",
      role: "Testing Subagent",
      prompt: "Fix code and test",
      provider: provider,
      max_steps: 5
    )

    # The real run_tests subprocess boot can exceed 4s under 4-worker load;
    # the deterministic success direction is preserved by a generous window.
    assert wait_until(20.0, step: 0.01) { !inst.running? && !inst.instance_variable_get(:@thread)&.alive? }

    # File on disk must reflect the new content because auto_apply_buffer applied before run_tests
    assert_includes File.read(target_file), ":new"
  end

  def test_subagent_auto_applies_buffer_on_completion
    target_file = File.join(@tmpdir, "persist_test.rb")
    File.write(target_file, "original content\n")

    # Hold the branch worker mid-flight, dirty its branch buffer, then
    # release it to a done response: the REAL completion choreography
    # fires with a dirty buffer in hand.
    gate = Queue.new
    provider = Object.new
    provider.define_singleton_method(:complete) { |_h, _o = {}| gate.pop }
    inst = @supervisor.spawn(
      type_name: "coder",
      role: "Finishing Subagent",
      prompt: "Write content and finish",
      workspace: "branch",
      provider: provider,
      max_steps: 3
    )
    wait_until { inst.executing? }
    inst.buffer_manager.write(target_file, "updated content from branch\n")
    gate << Struct.new(:content, :tool_calls).new("All done", [])
    wait_until { inst.terminal_and_settled? }

    assert_equal "updated content from branch\n", File.read(target_file)
  end

  def test_completion_applies_buffer_when_mode_on_finish_and_flag_off
    @config.set("subagents.auto_apply_buffer", false)
    @config.set("buffer.auto_apply", "on_finish")

    target_file = File.join(@tmpdir, "on_finish_persist.rb")
    File.write(target_file, "original content\n")

    gate = Queue.new
    provider = Object.new
    provider.define_singleton_method(:complete) { |_h, _o = {}| gate.pop }
    inst = @supervisor.spawn(
      type_name: "coder",
      role: "On-Finish Subagent",
      prompt: "Write content and finish",
      workspace: "branch",
      provider: provider,
      max_steps: 3
    )
    wait_until { inst.executing? }
    inst.buffer_manager.write(target_file, "applied via on_finish\n")
    gate << Struct.new(:content, :tool_calls).new("All done", [])
    wait_until { inst.terminal_and_settled? }

    assert_equal "applied via on_finish\n", File.read(target_file),
                 "completion must honor buffer.auto_apply=on_finish even with the subagents flag off"
  end

  # Issue #828: branch managers must carry a snapshot store so apply! is
  # crash-durable (forced pre-apply snapshot + intent log), scoped per
  # instance under "<home>/.rubik/snapshots/<slug>/branches/<id>".
  def test_branch_buffer_manager_gets_per_instance_snapshot_store
    home = Dir.mktmpdir("rubik_branch_home")
    Rubik::Platform.stub(:home_dir, home) do
      mgr = @supervisor.send(:branch_or_inherit_buffer, "branch", instance_id: "subagent-7")

      refute_nil mgr.snapshot_store, "issue #828: branch managers need a store for crash-durable apply!"
      expected = File.join(home, ".rubik", "snapshots",
                           Rubik::Storage::Layout.project_slug(@tmpdir, @config), "branches", "subagent-7")
      assert_equal File.expand_path(expected), File.expand_path(mgr.snapshot_store.storage_dir)

      sibling = @supervisor.send(:branch_or_inherit_buffer, "branch", instance_id: "subagent-8")
      refute_equal File.expand_path(mgr.snapshot_store.storage_dir),
                   File.expand_path(sibling.snapshot_store.storage_dir),
                   "each branch instance scopes its own store directory"
    end

    inherited = @supervisor.send(:branch_or_inherit_buffer, "inherit", instance_id: "subagent-7")
    assert_same @buffer_manager, inherited, "inherit/share workspaces still share the root manager"
  ensure
    remove_temp_dir(home) if home
  end

  # Issue #828: a snapshot-store construction failure must never prevent the
  # branch manager from working — the store degrades to nil and apply! falls
  # back to plain atomic writes (the same tolerance apply! has for a nil store).
  def test_branch_snapshot_store_failure_degrades_to_a_working_manager
    Rubik::Buffer::SnapshotStore.stub(:new, ->(*) { raise IOError, "snapshot dir unwritable" }) do
      mgr = @supervisor.send(:branch_or_inherit_buffer, "branch", instance_id: "subagent-9")

      refute_nil mgr, "a store failure must never prevent the branch manager"
      assert_nil mgr.snapshot_store, "store construction failure degrades to a nil store"

      target = File.join(@tmpdir, "degraded_apply.rb")
      File.write(target, "old\n")
      mgr.write("degraded_apply.rb", "new\n")
      assert_equal ["degraded_apply.rb"], mgr.apply!, "the degraded manager still applies"
      assert_equal "new\n", File.read(target)
    end
  end

  # A runtime `--rw` workspace grant lives only on the parent manager (it is
  # never persisted), so a branch spawn must carry the live grant set —
  # otherwise the subagent's writes to the granted root fail even though the
  # operator allowed them.
  def test_branch_buffer_manager_keeps_runtime_rw_grants
    granted_root = Dir.mktmpdir("rubik_branch_granted_root")
    home = Dir.mktmpdir("rubik_branch_home")
    @buffer_manager.add_root(granted_root, rw: true)

    Rubik::Platform.stub(:home_dir, home) do
      mgr = @supervisor.send(:branch_or_inherit_buffer, "branch", instance_id: "subagent-rw")

      assert_includes mgr.rw_roots.map { |d| File.expand_path(d) }, File.expand_path(granted_root),
                      "the branch spawn must carry the runtime --rw grant"

      target = File.join(granted_root, "granted_write.rb")
      File.binwrite(target, "old\n")
      mgr.write(target, "new\n")
      applied = mgr.apply!.map { |p| File.basename(p) }
      assert_equal ["granted_write.rb"], applied
      assert_equal "new\n", File.binread(target)
    end
  ensure
    remove_temp_dir(granted_root) if granted_root
    remove_temp_dir(home) if home
  end

  # Drives an Instance DIRECTLY (no supervisor completion handler): with the
  # supervisor wired, a regressed finish-tool apply would be masked by the
  # completion-time apply — this isolation pins the finish-tool site alone.
  def test_subagent_run_applies_buffer_on_finish_when_flag_off
    @config.set("subagents.auto_apply_buffer", false)
    @config.set("buffer.auto_apply", "on_finish")

    target_file = File.join(@tmpdir, "s2_finish.rb")
    File.write(target_file, "old\n")

    stage = 0
    provider = Object.new
    provider.define_singleton_method(:complete) do |_hist, _opts = {}|
      stage += 1
      if stage == 1
        Struct.new(:content, :tool_calls).new(
          "Updating code",
          [{ "id" => "c1", "tool" => "replace_file_content",
             "args" => { "path" => "s2_finish.rb", "start_line" => 1, "target_content" => "old",
                         "replacement_content" => "s2 applied" } }]
        )
      else
        Struct.new(:content, :tool_calls).new(
          "Done",
          [{ "id" => "c2", "tool" => "finish", "args" => { "message" => "complete" } }]
        )
      end
    end

    inst = Rubik::Orchestrator::Subagent::Instance.new(
      id: "subagent-s2", parent_id: "agent-0", role: "Finish Subagent", type_name: "coder",
      prompt: "Edit then finish", context: Rubik::Runtime::Context.new,
      tool_registry: Rubik::Tools::Registry.build_default(buffer_manager: @buffer_manager, root_dir: @tmpdir),
      provider: provider, buffer_manager: @buffer_manager, max_steps: 5,
      config: @config, root_dir: @tmpdir
    )

    inst.start_async
    assert wait_until(4.0, step: 0.01) { !inst.running? && !inst.instance_variable_get(:@thread)&.alive? }

    assert_includes File.read(target_file), "s2 applied",
                    "the subagent's own finish tool must apply under on_finish (no completion handler ran)"
  end

  def test_base_adapter_targeted_test_cmd_formatting
    adapter = Rubik::Adapter::BaseAdapter.new("ruby", "ruby")

    # Rake test formatting
    cmd = adapter.resolve_test_cmd(@tmpdir, path: "test/unit/test_foo.rb")
    assert_includes cmd, "TEST=test/unit/test_foo.rb"

    # Windows backslash normalisation
    cmd_win = adapter.resolve_test_cmd(@tmpdir, path: "test\\unit\\test_foo.rb")
    assert_includes cmd_win, "TEST=test/unit/test_foo.rb"
    refute_includes cmd_win, "\\"
  end

  def test_run_tests_tool_passes_path_and_timeout_to_adapter
    mock_adapter = Class.new(Rubik::Adapter::BaseAdapter) do
      attr_accessor :received_path, :received_timeout

      def available?
        true
      end

      def run_tests(_root_dir, path: nil, timeout: nil)
        @received_path = path
        @received_timeout = timeout
        { ok: true, output: "Targeted tests passed", duration: 0.1, exit_code: 0 }
      end
    end.new("ruby", "ruby")

    reg = Rubik::Adapter::Registry.new
    reg.register("ruby", mock_adapter)
    tool = Rubik::Tools::RunTestsTool.new(reg)

    output = tool.execute(language: "ruby", path: "test/unit/test_lsp_client.rb", timeout: 45)
    assert_includes output, "PASSED"
    assert_equal "test/unit/test_lsp_client.rb", mock_adapter.received_path
    assert_equal 45, mock_adapter.received_timeout
  end

  def test_run_tests_tool_legacy_adapter_signature_fallback
    legacy_adapter = Class.new(Rubik::Adapter::BaseAdapter) do
      attr_accessor :called

      def available?
        true
      end

      def run_tests(_root_dir)
        @called = true
        { ok: true, output: "Legacy 1-arg tests passed", duration: 0.1, exit_code: 0 }
      end
    end.new("ruby", "ruby")

    reg = Rubik::Adapter::Registry.new
    reg.register("ruby", legacy_adapter)
    tool = Rubik::Tools::RunTestsTool.new(reg)

    output = tool.execute(language: "ruby", path: "test/unit/test_foo.rb")
    assert_includes output, "PASSED"
    assert legacy_adapter.called, "Expected legacy 1-arg run_tests to be called via fallback"
  end

  def test_run_tests_tool_reraises_non_signature_argument_error
    faulty_adapter = Class.new(Rubik::Adapter::BaseAdapter) do
      def available?
        true
      end

      def run_tests(_root_dir, _path: nil, _timeout: nil)
        raise ArgumentError, "Invalid date format inside test framework"
      end
    end.new("ruby", "ruby")

    reg = Rubik::Adapter::Registry.new
    reg.register("ruby", faulty_adapter)
    tool = Rubik::Tools::RunTestsTool.new(reg)

    err = assert_raises(ArgumentError) do
      tool.execute(language: "ruby", path: "test/unit/test_foo.rb")
    end
    assert_equal "Invalid date format inside test framework", err.message
  end
end
