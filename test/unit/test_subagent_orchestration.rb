# frozen_string_literal: true

require_relative "../test_helper"
require "stringio"
require "digest"
require "timeout"

class TestSubagentOrchestration < Minitest::Test
  def setup
    @ws_root = mint_test_root
    @root_context = Rubik::Runtime::Context.new
    @buffer_manager = Rubik::Buffer::Manager.new(root_dir: Dir.pwd)
    @tool_registry = Rubik::Tools::Registry.build_default(
      buffer_manager: @buffer_manager,
      root_dir: Dir.pwd
    )
    @supervisor = Rubik::Orchestrator::Subagent::Supervisor.new(
      root_context: @root_context,
      buffer_manager: @buffer_manager,
      tool_registry: @tool_registry,
      root_dir: @ws_root
    )
  end

  def teardown
    @supervisor&.shutdown_all
    @root_context&.dispose unless @root_context&.disposed?
    remove_temp_dir(@ws_root) if @ws_root
  end

  # Event-bus double recording subscribe/unsubscribe pairs, shaped after
  # EventBus#subscribe/#unsubscribe.
  class RecordingEventBus
    attr_reader :subscribed_events, :unsubscribed_events

    def initialize
      @subscribed_events = []
      @unsubscribed_events = []
    end

    def subscribe(event_name, &block)
      @subscribed_events << event_name
      block
    end

    def unsubscribe(event_name, _listener)
      @unsubscribed_events << event_name
    end
  end

  class RecordingRouter
    attr_reader :task_types

    def initialize(model: "routed-model")
      @model = model
      @task_types = []
    end

    def route(task_type:)
      @task_types << task_type
      { provider: "stub-provider", model: @model }
    end
  end

  def build_supervisor(event_bus: nil, router: nil, root_context: @root_context)
    Rubik::Orchestrator::Subagent::Supervisor.new(
      root_context: root_context,
      buffer_manager: @buffer_manager,
      tool_registry: @tool_registry,
      root_dir: @ws_root,
      event_bus: event_bus,
      router: router
    )
  end

  # =========================================================================
  # 1. Linux Init Tree & Hierarchy Tests
  # =========================================================================

  def test_subagent_hierarchy_and_tree
    inst1 = @supervisor.spawn(role: "Codebase Researcher", prompt: "Search auth methods")
    assert_equal "subagent-1", inst1.id
    assert_equal "agent-0", inst1.parent_id
    assert_equal "Codebase Researcher", inst1.role

    inst2 = @supervisor.spawn(role: "Security Reviewer", prompt: "Review guards", parent_id: inst1.id)
    assert_equal "subagent-2", inst2.id
    assert_equal "subagent-1", inst2.parent_id
  end

  # =========================================================================
  # 2. Async Non-Blocking Start
  # =========================================================================

  def test_subagent_async_non_blocking_start
    t0 = Time.now
    inst = @supervisor.spawn(role: "Fast Worker", prompt: "Quick task")
    elapsed = Time.now - t0

    # Must return without waiting for the task. The old 100ms bound was too
    # tight under loaded CI runners (macOS measured 134ms); 500ms still
    # distinguishes a non-blocking spawn from a synchronous task run.
    assert elapsed < 0.5, "spawn must return asynchronously in < 500ms, took #{elapsed}s"
    assert_includes [:running, :completed], inst.state
  end

  # =========================================================================
  # 3. Reactive Completion Notification
  # =========================================================================

  def test_subagent_reactive_completion_notification
    bus = Rubik::EventBus.new
    supervisor = Rubik::Orchestrator::Subagent::Supervisor.new(
      root_context: @root_context,
      event_bus: bus,
      root_dir: @ws_root
    )
    completed_payload = nil
    paused_payload = nil
    # Raw symbols pin the public bus event names: third-party subscribers
    # subscribe to :subagent_completed / :subagent_budget_exhausted.
    bus.subscribe(:subagent_completed) { |p| completed_payload = p }
    bus.subscribe(:subagent_budget_exhausted) { |p| paused_payload = p }

    inst = supervisor.spawn(role: "Async Reporter", prompt: "Report test status")

    # Poll on the payload, not running?: the emit runs on the worker thread
    # AFTER the state flip (transcript save, cleanup, completion handling).
    assert wait_until(3.0, step: 0.01) { !completed_payload.nil? }

    assert_equal :completed, inst.state
    assert completed_payload, "Completion must arrive on the event bus"
    assert_equal inst.id, completed_payload[:id]
    assert_equal "Async Reporter", completed_payload[:role]
    assert_equal :completed, completed_payload[:state]
    refute completed_payload.key?(:result), "Notices announce only — results come via manage_subagents wait"
    refute paused_payload, "A completing worker must not emit a budget event"
    assert inst.uptime >= 0.0

    supervisor.shutdown_all
  end

  # =========================================================================
  # 4. Custom vs Inherited System Prompts
  # =========================================================================

  def test_custom_and_inherited_system_prompts
    inst_custom = @supervisor.spawn(
      role: "Custom Specialist",
      prompt: "Do special audit",
      system_prompt: "STRICT SECURITY RULES: Never allow eval."
    )
    assert_includes inst_custom.send(:build_effective_system_prompt), "STRICT SECURITY RULES: Never allow eval."

    inst_default = @supervisor.spawn(
      role: "Standard Explorer",
      prompt: "Explore codebase"
    )
    assert_includes inst_default.send(:build_effective_system_prompt), "Codebase Research Subagent"
  end

  # =========================================================================
  # 5. Research Role Tool Privilege Filtering (Least Privilege)
  # =========================================================================

  def test_research_role_tool_privilege_filtering
    inst = @supervisor.spawn(
      type_name: "research",
      role: "Read-Only Researcher",
      prompt: "Find all usages of TaskManager"
    )
    reg = inst.tool_registry
    assert reg, "Scoped registry must be created for subagent"

    # Must contain read tools
    assert reg.get("read_file"), "read_file must be present in research subagent"
    assert reg.get("grep_search"), "grep_search must be present in research subagent"
    assert reg.get("search_symbols"), "search_symbols must be present in research subagent"

    # Must NOT contain mutating or spawning tools
    assert_nil reg.get("write_file"), "write_file must be excluded from research subagent"
    assert_nil reg.get("replace_file_content"), "replace_file_content must be excluded"
    assert_nil reg.get("invoke_subagent"), "invoke_subagent must be excluded from subagent"
  end

  def test_coder_role_includes_all_four_ast_tools
    inst = @supervisor.spawn(
      type_name: "coder",
      role: "Coder",
      prompt: "Implement the change"
    )
    reg = inst.tool_registry
    assert reg, "Scoped registry must be created for subagent"

    ["search_symbols", "get_outline", "find_references", "get_symbol"].each do |name|
      assert reg.get(name), "#{name} must be present in coder subagent"
    end
  end

  # show_file subagent yüzeylerinde de YAYINDA (kullanıcı kararı
  # 2026-09-30: subagent'lar depo içeriğini kendi bağlamlarına yükleyebilmeli
  # — dispatch_subagent_tool display taşıyıcısının ham String'ini alır, yani
  # tam gövde ajanın bağlamına girer; ekrana basım kök ajana aittir).
  def test_show_file_available_on_subagent_surfaces
    @supervisor.type_registry.define_custom(
      name: "shower", description: "reads reports", system_prompt: "x",
      enable_write_tools: true, enable_subagent_tools: true
    )
    ["self", "shower"].each do |type_name|
      inst = @supervisor.spawn(type_name: type_name, role: "Surface #{type_name}", prompt: "work")
      assert inst.tool_registry&.get("show_file"),
             "show_file must be present on the #{type_name} subagent surface"
    end

    # research/coder allowlist'leri önceden tasarlanmış en-yetke ilkesiyle
    # show_file içermez — depo içeriğine read_file ile erişirler (kanıt:
    # read_file yayında).
    inst = @supervisor.spawn(type_name: "research", role: "Reader", prompt: "work")
    assert inst.tool_registry&.get("read_file"), "research loads stored content via read_file"
  end

  # =========================================================================
  # 6. Dynamic Archetype Definition
  # =========================================================================

  def test_dynamic_archetype_definition
    @supervisor.type_registry.define_custom(
      name: "tester",
      description: "Dedicated test runner subagent",
      system_prompt: "You run unit and integration tests.",
      enable_write_tools: false,
      enable_subagent_tools: false
    )

    inst = @supervisor.spawn(
      type_name: "tester",
      role: "Test Agent",
      prompt: "Run suite"
    )
    assert_equal "tester", inst.type_name
    assert_includes inst.send(:build_effective_system_prompt), "You run unit and integration tests."
  end

  # =========================================================================
  # 7. Recursion Depth Guard
  # =========================================================================

  def test_recursion_depth_guard
    inst1 = @supervisor.spawn(role: "Depth 1", prompt: "P1", parent_id: "agent-0")
    inst2 = @supervisor.spawn(role: "Depth 2", prompt: "P2", parent_id: inst1.id)

    # Spawning Depth 3 should raise DepthExceededError
    assert_raises(Rubik::Orchestrator::Subagent::DepthExceededError) do
      @supervisor.spawn(role: "Depth 3", prompt: "P3", parent_id: inst2.id)
    end
  end

  def test_recursion_depth_guard_fails_closed_for_an_unknown_parent
    assert_raises(Rubik::Orchestrator::Subagent::DepthExceededError) do
      @supervisor.spawn(role: "Ghost child", prompt: "P", parent_id: "agent-missing")
    end
  end

  # =========================================================================
  # 8. Concurrency Limit
  # =========================================================================

  def test_concurrency_limit
    provider, gate = gated_provider
    supervisor = Rubik::Orchestrator::Subagent::Supervisor.new(
      root_context: @root_context,
      config: { "subagents.max_concurrency" => 2 },
      root_dir: @ws_root,
      provider: provider
    )

    # Two gated workers genuinely hold their concurrency slots.
    inst1 = supervisor.spawn(role: "Worker 1", prompt: "W1")
    inst2 = supervisor.spawn(role: "Worker 2", prompt: "W2")
    assert_predicate inst1, :executing?
    assert_predicate inst2, :executing?

    assert_raises(Rubik::Orchestrator::Subagent::ConcurrencyExceededError) do
      supervisor.spawn(role: "Worker 3", prompt: "W3")
    end

    supervisor.shutdown_all
  ensure
    gate << :release
    gate << :release
  end

  # =========================================================================
  # 9. Inter-Agent Messaging
  # =========================================================================

  def test_inter_agent_messaging
    provider, gate = gated_provider
    inst = @supervisor.spawn(role: "Interactive Worker", prompt: "Awaiting inputs", provider: provider)
    assert_predicate inst, :executing?, "a gated provider holds the worker mid-flight for steering"

    ok = @supervisor.send_message(inst.id, "Here is an extra hint")
    assert ok
    # Delivery is asserted through the public drain path: the hint must land
    # in the worker's history once the inbox is drained.
    inst.drain_inbox_into_history
    assert inst.history_snapshot.any? { |entry| entry[:content].include?("extra hint") },
           "send_message must buffer the hint for the worker to consume"

    # Target invalid subagent
    refute @supervisor.send_message("nonexistent-99", "Hello")
  ensure
    gate << :release
  end

  # Issue #55 3.2: a message to a finished-but-unreaped subagent must not
  # vanish into a bare "no longer active" error while redeploy on the same
  # id succeeds — the supervisor buffers it and redeploy's inbox drain
  # delivers it into the reused context.
  def test_send_message_to_finished_subagent_queues_for_redeploy
    inst = @supervisor.spawn(role: "Finisher", prompt: "Work")
    assert wait_until { inst.terminal_and_settled? }, "nil-provider run must complete and settle"

    assert_equal :queued, @supervisor.send_message(inst.id, "follow-up steering")

    msg_tool = Rubik::Tools::SendMessageTool.new(supervisor: @supervisor, runtime_context: @root_context)
    queued_res = msg_tool.execute("recipient" => inst.id, "message" => "second follow-up")
    assert_includes queued_res, "QUEUED"
    assert_includes queued_res, "redeploy"

    # Unknown recipient keeps the actionable redeploy hint.
    err_res = msg_tool.execute("recipient" => "nonexistent-99", "message" => "Hello")
    assert_includes err_res, "not found or no longer active"
    assert_includes err_res, "redeploy"

    assert @supervisor.redeploy(inst.id, prompt: "Second task"), "redeploy must succeed on the settled instance"
    drained = inst.history.map { |m| m[:content].to_s }.join("\n")
    assert_includes drained, "follow-up steering", "redeploy's inbox drain delivers the queued message"
    assert_includes drained, "second follow-up"
  end

  # =========================================================================
  # 10. Init 0 Graceful Shutdown & LIFO Cleanup
  # =========================================================================

  def test_init_0_graceful_shutdown_and_lifo_cleanup
    inst1 = @supervisor.spawn(role: "Child 1", prompt: "Task 1")
    inst2 = @supervisor.spawn(role: "Child 2", prompt: "Task 2")

    assert @supervisor.get(inst1.id)
    assert @supervisor.get(inst2.id)

    # Shutdown all subagents in LIFO order
    @supervisor.shutdown_all
    assert_empty @supervisor.instances

    assert_equal :disposed, inst1.state
    assert_equal :disposed, inst2.state
    assert inst1.context.disposed?
    assert inst2.context.disposed?
  end

  # =========================================================================
  # 11. Tool Integration Tests
  # =========================================================================

  def test_invoke_subagent_tool
    tool = Rubik::Tools::InvokeSubagentTool.new(supervisor: @supervisor, runtime_context: @root_context)

    # 1. Single subagent format
    res1 = tool.execute("role" => "Single Researcher", "prompt" => "Investigate models")
    assert_includes res1, "Launched 1 background subagent(s):"
    assert_includes res1, "Single Researcher"

    # 2. Multi subagent array format
    res2 = tool.execute(
      "subagents" => [
        { "role" => "Worker A", "prompt" => "Task A" },
        { "role" => "Worker B", "prompt" => "Task B" }
      ]
    )
    assert_includes res2, "Launched 2 background subagent(s):"
    assert_includes res2, "Worker A"
    assert_includes res2, "Worker B"
  end

  def test_manage_subagents_tool
    tool = Rubik::Tools::ManageSubagentsTool.new(supervisor: @supervisor, runtime_context: @root_context)

    inst = @supervisor.spawn(role: "Manageable", prompt: "Run briefly")

    # List action
    list_res = tool.execute("action" => "list")
    assert_includes list_res, inst.id
    assert_includes list_res, "Manageable"

    # Status action
    status_res = tool.execute("action" => "status", "conversation_id" => inst.id)
    assert_includes status_res, inst.id
    status_data = JSON.parse(status_res)
    assert status_data.key?("result")
    assert status_data.key?("transcript")

    # Transcript action. Poll on the FILE, not running?: the state flips
    # terminal BEFORE save_transcript! finishes, so running? races the
    # on-disk file the rubik:// read below asserts on.
    expected_file = File.join(@ws_root, ".rubik", "subagents", inst.storage_id, "transcript.jsonl")
    assert wait_until(5.0, step: 0.01) { File.exist?(expected_file) }
    transcript_res = tool.execute("action" => "transcript", "conversation_id" => inst.id)
    assert_includes transcript_res, "[transcript] execution=#{inst.storage_id}",
                    "the canonical reader identifies the execution + snapshot it served (#123)"
    assert_includes transcript_res, "source=disk", "a settled run reads its persisted snapshot"
    assert_includes transcript_res, "Run briefly"

    # Read transcript via ReadFileTool using rubik:// URI — the URL carries
    # the unique storage dir name, and the read tool's buffer root must
    # coincide with the supervisor's minted root (Plan 110 root-alignment:
    # once the handler resolves via buffer_manager.root_dir, read and write
    # must root at the same place).
    read_tool = Rubik::Tools::ReadFileTool.new(Rubik::Buffer::Manager.new(root_dir: @ws_root))
    read_res = read_tool.execute("path" => "rubik://subagent/#{inst.storage_id}/transcript")
    refute_includes read_res, "FILE NOT FOUND"
    # Builtin spawn → kurulan prompt kalıcı kopyada meta stub olarak yaşar;
    # hash, dosyanın bu koşunun prompt kimliğini taşıdığını kanıtlar (id artık
    # prompt metninde değil, URL'deki storage-id dizininde).
    assert_includes read_res,
                    "[assembled system prompt omitted] prompt_sha256=" \
                    "#{Digest::SHA256.hexdigest(inst.send(:build_effective_system_prompt))[0, 16]}"
    assert_includes read_res, "Run briefly", "rubik:// round-trip must serve this run's transcript, not a stale id-collision"
    assert_equal inst.storage_id, File.basename(File.dirname(inst.to_h[:transcript])),
                 "the advertised transcript path must live under the storage-id dir"

    # Kill action: a run that already finished is reported truthfully and
    # left untouched (#680).
    kill_res = tool.execute("action" => "kill", "conversation_ids" => [inst.id])
    assert_includes kill_res, "Already finished subagent(s): #{inst.id}"
    assert_includes kill_res, "left untouched"
  end

  # Plan 110: storage ids are process-unique and the root is injected, so
  # transcripts land under the supervisor's own root — never the repo's real
  # .rubik (the 2026-09-27 phantom-subagent incident: a live agent-0 read
  # stale fixture transcripts as evidence about its own subagents).
  def test_transcripts_land_under_the_supervisor_root
    inst = @supervisor.spawn(role: "Iso Worker", prompt: "isolation probe")
    expected = File.join(@ws_root, ".rubik", "subagents", inst.storage_id, "transcript.jsonl")
    # Poll on the file: state flips terminal before the save lands.
    assert wait_until(5.0, step: 0.01) { File.exist?(expected) }

    assert File.exist?(expected), "transcript must land under the supervisor's injected root at #{expected}"
    refute Dir.exist?(File.join(Dir.pwd, ".rubik", "subagents", inst.storage_id)),
           "test runs must never write transcripts into the repo's real .rubik"
  end

  def test_instance_advertises_its_unique_transcript_path
    ctx = Rubik::Runtime::Context.new
    inst = Rubik::Orchestrator::Subagent::Instance.new(
      id: "subagent-pending", parent_id: "agent-0", role: "Pending Reader",
      type_name: "research", prompt: "P", context: ctx, tool_registry: nil,
      root_dir: @ws_root
    )

    assert_equal inst.transcript_uri, inst.to_h[:transcript]
    sep = Regexp.escape(File::SEPARATOR)
    assert_match(/\A#{Regexp.escape(@ws_root)}#{sep}\.rubik#{sep}subagents#{sep}subagent-pending-\d+-\d+-\d+#{sep}transcript\.jsonl\z/,
                 inst.to_h[:transcript],
                 "an unsaved instance advertises its intended absolute path — safe now that ids are unique")
  ensure
    ctx&.dispose
  end

  def test_read_file_tool_no_longer_takes_subagent_supervisor_kwarg
    assert_raises(ArgumentError) { Rubik::Tools::ReadFileTool.new(@buffer_manager, subagent_supervisor: Object.new) }
  end

  def test_rubik_transcript_read_refuses_bare_display_id
    ctx = Rubik::Runtime::Context.new
    inst = Rubik::Orchestrator::Subagent::Instance.new(
      id: "subagent-live", parent_id: "agent-0", role: "Live Reader",
      type_name: "research", prompt: "P", context: ctx, tool_registry: nil,
      root_dir: @ws_root
    )

    read_tool = Rubik::Tools::ReadFileTool.new(Rubik::Buffer::Manager.new(root_dir: @ws_root))
    res = read_tool.execute("path" => "rubik://subagent/#{inst.id}/transcript")
    assert_includes res.to_s, "No execution or transcript found",
                    "a bare display id resolves to no execution — the unique storage id is the only route"
    assert_includes res.to_s, "bare display id is not a transcript address"
  ensure
    ctx&.dispose
  end

  def test_send_message_and_define_subagent_tools
    msg_tool = Rubik::Tools::SendMessageTool.new(supervisor: @supervisor, runtime_context: @root_context)
    def_tool = Rubik::Tools::DefineSubagentTool.new(supervisor: @supervisor, runtime_context: @root_context)

    # Define subagent archetype
    def_res = def_tool.execute(
      "name" => "analyst",
      "description" => "Data analyst",
      "system_prompt" => "Analyze data"
    )
    assert_includes def_res, "Subagent archetype 'analyst' successfully defined"
    assert @supervisor.type_registry.get("analyst")

    # Spawn and send message
    inst = @supervisor.spawn(type_name: "analyst", role: "Metrics Analyst", prompt: "Gather stats")
    msg_res = msg_tool.execute("recipient" => inst.id, "message" => "Focus on memory")
    assert_includes msg_res, "Message successfully delivered"
  end

  # =========================================================================
  # 12. REPL !subagents Command Tests
  # =========================================================================

  def test_repl_subagents_command
    out = StringIO.new
    shell = Rubik::REPL::Shell.new(output: out, root_dir: @ws_root)

    # Empty list
    shell.execute_command(Rubik::REPL::CommandParser.parse("!subagents list"))
    assert_includes out.string, "No subagents currently running"

    # Spawn via tool
    tool = shell.tool_registry.get("invoke_subagent")
    tool.execute("role" => "REPL Worker", "prompt" => "Assist user")

    out.reopen
    shell.execute_command(Rubik::REPL::CommandParser.parse("!subagents list"))
    assert_includes out.string, "REPL Worker"

    # Types command
    out.reopen
    shell.execute_command(Rubik::REPL::CommandParser.parse("!subagents types"))
    assert_includes out.string, "research"
    assert_includes out.string, "self"
    assert_includes out.string, "coder"

    shell.stop
  end

  # =========================================================================
  # 13. Zero-Restart Context Cleanup & Disposable Count Invariant
  # =========================================================================

  def test_subagent_zero_restart_context_cleanup_and_disposable_count
    baseline_disposables = @root_context.disposable_count

    inst = @supervisor.spawn(role: "Leak Test Worker", prompt: "Complete fast")
    assert wait_until { !inst.running? && inst.context.disposed? },
           "Subagent must complete and its child context must be disposed"

    assert_equal :completed, inst.state
    assert inst.context.disposed?, "Child context must be disposed upon completion"
    assert_equal baseline_disposables, @root_context.disposable_count,
                 "Root context disposables must return to baseline after subagent completion"
  end

  # =========================================================================
  # 13b. Supervisor disposable pairing & model alias routing
  # =========================================================================

  def test_supervisor_dispose_unsubscribes_every_wake_subscription
    # Effects pair with their inverses at application: the wake subscriptions
    # and the shutdown disposable must be registered together, so disposing
    # the root context unsubscribes every event the supervisor created.
    bus = RecordingEventBus.new
    shutdowns = 0
    sup = Class.new(Rubik::Orchestrator::Subagent::Supervisor) do
      define_method(:shutdown_all) { shutdowns += 1 }
    end
    @supervisor = sup.new(
      root_context: @root_context,
      buffer_manager: @buffer_manager,
      tool_registry: @tool_registry,
      root_dir: @ws_root,
      event_bus: bus
    )

    subscribed = bus.subscribed_events.dup
    assert_equal 4, subscribed.length, "completed + error_paused + budget_exhausted + question wakes"
    assert_empty bus.unsubscribed_events

    @root_context.dispose
    assert_equal subscribed.sort, bus.unsubscribed_events.sort,
                 "disposing the root context must unsubscribe every wake subscription"
    assert_equal 1, shutdowns, "the disposable must run shutdown_all once"
  end

  def test_supervisor_without_disposable_context_never_subscribes
    # A root context that cannot hold the inverse must not accumulate
    # unpaired wake subscriptions — the guard precedes the subscribe block.
    bus = RecordingEventBus.new
    @supervisor = build_supervisor(event_bus: bus, root_context: Object.new)

    assert_empty bus.subscribed_events
    assert_empty @supervisor.instances
  end

  def test_model_alias_routing_maps_tier_aliases_to_router_roles
    router = RecordingRouter.new
    @supervisor = build_supervisor(router: router)

    assert_equal ["stub-provider", "routed-model"], @supervisor.send(:resolve_provider_and_model, "flash")
    assert_equal ["stub-provider", "routed-model"], @supervisor.send(:resolve_provider_and_model, "Flash_Lite")
    assert_equal ["stub-provider", "routed-model"], @supervisor.send(:resolve_provider_and_model, "fast")
    assert_equal ["stub-provider", "routed-model"], @supervisor.send(:resolve_provider_and_model, "pro")
    assert_equal ["stub-provider", "routed-model"], @supervisor.send(:resolve_provider_and_model, "advanced")
    assert_equal [:fast, :fast, :fast, :advanced, :advanced], router.task_types
  end

  def test_model_alias_routing_passes_unknown_models_through_as_custom
    router = RecordingRouter.new
    @supervisor = build_supervisor(router: router)

    assert_equal ["stub-provider", "my-fine-tune"], @supervisor.send(:resolve_provider_and_model, "my-fine-tune")
    assert_equal [:default], router.task_types

    # inherit / blank requests ride the routed model instead of passing through
    assert_equal ["stub-provider", "routed-model"], @supervisor.send(:resolve_provider_and_model, "inherit")
    assert_equal ["stub-provider", "routed-model"], @supervisor.send(:resolve_provider_and_model, "  ")
    assert_equal [:default, :default, :default], router.task_types
  end

  # =========================================================================
  # 14. Branch Workspace Isolation and Atomic Merge / Rollback
  # =========================================================================

  def test_branch_workspace_isolation_and_atomic_merge_on_success
    test_file = File.join(Dir.pwd, "tmp_test_branch.txt")
    inst = @supervisor.spawn(
      type_name: "coder",
      role: "Branch Worker",
      prompt: "Edit file in branch",
      workspace: "branch"
    )

    refute_same @buffer_manager, inst.buffer_manager
    assert wait_until(3.0, step: 0.01) { !inst.running? }
    inst.buffer_manager.write(test_file, "branch content")
    assert inst.buffer_manager.dirty?(test_file)

    @supervisor.send(:handle_subagent_completion, inst)
    assert @buffer_manager.dirty?(test_file)
    assert_equal "branch content", @buffer_manager.read(test_file)
  ensure
    @buffer_manager.dirty_files.delete(test_file)
  end

  def test_branch_workspace_rollback_on_failure
    test_file = File.join(Dir.pwd, "tmp_test_rollback.txt")
    gate = Queue.new
    provider = Object.new
    provider.define_singleton_method(:complete) do |_h, _o = {}|
      gate.pop
      raise "boom" # non-transient: the rescue fails the run, no error pause
    end
    inst = @supervisor.spawn(
      type_name: "coder",
      role: "Failing Branch Worker",
      prompt: "Crash after editing",
      workspace: "branch",
      provider: provider
    )
    assert wait_until { inst.executing? }, "gated worker must reach its provider call"

    inst.buffer_manager.write(test_file, "uncommitted changes")
    gate << :go
    # terminal_and_settled? implies the worker-thread ensure (and thus the
    # completion choreography) has fully run.
    assert wait_until { inst.terminal_and_settled? }, "the failing worker must land its outcome"
    assert_predicate inst, :failed?

    refute @buffer_manager.dirty?(test_file), "Failed branch workspace changes must not merge into parent buffer"
  end

  # Issue #826: a refused overwrite must retain BOTH sides as sidecar files
  # under the temp home's ~/.rubik/conflicts/<project-slug>/<instance-id>/
  # and the completion notice must carry the absolute ref per conflict, so
  # the losing branch content is never silently discarded.
  def test_branch_merge_conflict_retains_both_sides_and_notice_carries_refs
    temp_home = Dir.mktmpdir("rubik_conflict_home")
    env_snapshot = snapshot_env("HOME")
    ENV["HOME"] = temp_home
    notices = Queue.new
    bus = Object.new
    # Dual-shape emit: Notices.emit passes a positional payload hash, while the
    # raw BranchMerge event rides keywords — the bus must accept both.
    bus.define_singleton_method(:emit) { |event, payload = nil, **kw| notices << [event, payload || kw] }
    gate = Queue.new
    provider = Object.new
    provider.define_singleton_method(:complete) do |_h, _o = {}|
      gate.pop
      Struct.new(:content, :tool_calls).new("divergent", [])
    end
    supervisor = Rubik::Orchestrator::Subagent::Supervisor.new(
      root_context: @root_context, buffer_manager: @buffer_manager,
      tool_registry: @tool_registry, event_bus: bus, provider: provider, root_dir: @ws_root
    )
    conflict_path = "tmp_conflict_target.rb"
    inst = supervisor.spawn(type_name: "coder", role: "Conflict Worker", prompt: "Diverge",
                            workspace: "branch", provider: provider)
    assert wait_until { inst.executing? }, "gated worker must reach its provider call"

    @buffer_manager.write(conflict_path, "manager edit")
    inst.buffer_manager.write(conflict_path, "branch edit")
    gate << :go

    assert wait_until { inst.terminal_and_settled? }, "the worker must settle through the completion choreography"

    slug = Rubik::Storage::Layout.project_slug(@buffer_manager.root_dir, nil)
    base = File.join(temp_home, ".rubik", "conflicts", slug, inst.id)
    branch_sidecar = File.join(base, "#{conflict_path}.branch")
    manager_sidecar = File.join(base, "#{conflict_path}.manager")
    assert File.file?(branch_sidecar), "the losing branch content must be retained"
    assert_equal "branch edit", File.read(branch_sidecar)
    assert File.file?(manager_sidecar), "the manager side is retained too"
    assert_equal "manager edit", File.read(manager_sidecar)

    completed_payload = nil
    Timeout.timeout(5) do
      loop do
        event, payload = notices.pop
        next unless event == Rubik::Orchestrator::Subagent::Notices::COMPLETED_EVENT && Array(payload[:conflicts]).any?

        completed_payload = payload
        break
      end
    end
    conflicts = completed_payload[:conflicts]
    assert_equal 1, conflicts.size
    assert_equal conflict_path, conflicts.first["path"]
    assert_equal branch_sidecar, conflicts.first["ref"]
    assert_equal Digest::SHA256.hexdigest("branch edit"), conflicts.first["branch_digest"]
    assert_equal Digest::SHA256.hexdigest("manager edit"), conflicts.first["manager_digest"]

    normalized = Rubik::Orchestrator::Subagent::Notices.normalize(
      Rubik::Orchestrator::Subagent::Notices::COMPLETED_EVENT, completed_payload
    )
    assert_includes Rubik::Orchestrator::Subagent::Notices.user_line(normalized),
                    "1 file(s) had branch-merge conflicts (not applied): #{conflict_path}"
  ensure
    @buffer_manager.dirty_files.delete(conflict_path)
    restore_env(env_snapshot) if env_snapshot
    remove_temp_dir(temp_home) if temp_home
    supervisor&.shutdown_all
  end

  # A sidecar write failure must degrade to a nil ref — the completion notice
  # still carries the digests and the choreography must not stall (issue #826).
  def test_branch_merge_conflict_sidecar_failure_degrades_to_nil_ref
    temp_home = Dir.mktmpdir("rubik_conflict_home")
    env_snapshot = snapshot_env("HOME")
    ENV["HOME"] = temp_home
    notices = Queue.new
    bus = Object.new
    # Dual-shape emit: see test_branch_merge_conflict_retains_both_sides_and_notice_carries_refs.
    bus.define_singleton_method(:emit) { |event, payload = nil, **kw| notices << [event, payload || kw] }
    gate = Queue.new
    provider = Object.new
    provider.define_singleton_method(:complete) do |_h, _o = {}|
      gate.pop
      Struct.new(:content, :tool_calls).new("divergent", [])
    end
    supervisor = Rubik::Orchestrator::Subagent::Supervisor.new(
      root_context: @root_context, buffer_manager: @buffer_manager,
      tool_registry: @tool_registry, event_bus: bus, provider: provider, root_dir: @ws_root
    )
    conflict_path = "tmp_conflict_blocked.rb"
    inst = supervisor.spawn(type_name: "coder", role: "Blocked Sidecar Worker", prompt: "Diverge",
                            workspace: "branch", provider: provider)
    assert wait_until { inst.executing? }, "gated worker must reach its provider call"

    # Block the sidecar dir: a regular file where the instance directory belongs.
    slug = Rubik::Storage::Layout.project_slug(@buffer_manager.root_dir, nil)
    instance_dir = File.join(temp_home, ".rubik", "conflicts", slug, inst.id)
    FileUtils.mkdir_p(File.dirname(instance_dir))
    File.write(instance_dir, "not a directory")
    @buffer_manager.write(conflict_path, "manager edit")
    inst.buffer_manager.write(conflict_path, "branch edit")
    gate << :go

    assert wait_until { inst.terminal_and_settled? }, "the worker must settle through the completion choreography"

    completed_payload = nil
    Timeout.timeout(5) do
      loop do
        event, payload = notices.pop
        next unless event == Rubik::Orchestrator::Subagent::Notices::COMPLETED_EVENT

        completed_payload = payload
        break
      end
    end
    conflicts = Array(completed_payload[:conflicts])
    assert_equal 1, conflicts.size
    assert_equal conflict_path, conflicts.first["path"]
    assert_nil conflicts.first["ref"], "the failed sidecar degrades to a nil ref"

    normalized = Rubik::Orchestrator::Subagent::Notices.normalize(
      Rubik::Orchestrator::Subagent::Notices::COMPLETED_EVENT, completed_payload
    )
    user = Rubik::Orchestrator::Subagent::Notices.user_line(normalized)
    assert_includes user, "branch-merge conflicts (not applied)"
    refute_includes user, "preserved at", "no ref, no preserved clause"
  ensure
    @buffer_manager.dirty_files.delete(conflict_path)
    restore_env(env_snapshot) if env_snapshot
    remove_temp_dir(temp_home) if temp_home
    supervisor&.shutdown_all
  end

  # The happy path (conflict-free merge) must not create the conflicts dir.
  def test_branch_merge_without_conflict_writes_no_conflict_sidecars
    temp_home = Dir.mktmpdir("rubik_conflict_home")
    env_snapshot = snapshot_env("HOME")
    ENV["HOME"] = temp_home
    test_file = File.join(Dir.pwd, "tmp_test_clean_branch.txt")
    inst = @supervisor.spawn(type_name: "coder", role: "Clean Branch Worker", prompt: "Clean merge", workspace: "branch")
    assert wait_until(3.0, step: 0.01) { !inst.running? }
    inst.buffer_manager.write(test_file, "branch content")

    @supervisor.send(:handle_subagent_completion, inst)

    assert_equal "branch content", @buffer_manager.read(test_file)
    refute File.exist?(File.join(temp_home, ".rubik", "conflicts")),
           "a clean merge must not create the conflicts dir"
  ensure
    @buffer_manager.dirty_files.delete(test_file)
    restore_env(env_snapshot) if env_snapshot
    remove_temp_dir(temp_home) if temp_home
  end

  def test_orphan_reaping_and_reparenting_to_init0
    # Both workers must stay active until this test drives the kill. The
    # default (nil) provider completes synchronously, so the parent's
    # completion choreography would reap and reparent the child before the
    # parent link could be asserted — a load-dependent race in parallel CI.
    gates = Array.new(2) { Queue.new }
    blocking_provider = lambda do |gate|
      done = Struct.new(:content, :tool_calls).new("Working", [])
      Object.new.tap do |provider|
        provider.define_singleton_method(:complete) do |_history, _opts = {}|
          gate.pop
          done
        end
      end
    end

    inst1 = @supervisor.spawn(role: "Parent Worker", prompt: "P", provider: blocking_provider.call(gates[0]))
    inst2 = @supervisor.spawn(role: "Child Worker", prompt: "C", parent_id: inst1.id, provider: blocking_provider.call(gates[1]))

    assert_equal inst1.id, inst2.parent_id

    @supervisor.kill(inst1.id)
    @supervisor.reap_orphans

    assert_equal "agent-0", inst2.parent_id, "Active child must be reparented to root agent-0 when parent dies"
  ensure
    gates&.each { |gate| gate << :release }
  end

  def test_reap_orphans_preserves_the_true_parent_of_a_completed_child
    gate = Queue.new
    provider = Object.new
    provider.define_singleton_method(:complete) do |_history, _opts = {}|
      gate.pop
      Struct.new(:content, :tool_calls).new("Done", [])
    end

    parent = @supervisor.spawn(role: "Parent Worker", prompt: "P", provider: provider)
    child = @supervisor.spawn(role: "Child Worker", prompt: "C", parent_id: parent.id)
    assert wait_until { child.terminal_and_settled? }, "the child must settle before the parent"

    @supervisor.reap_orphans
    assert_equal parent.id, child.parent_id,
                 "a completed child keeps its parent while that parent is still known"

    gate << :release
    assert wait_until { parent.terminal_and_settled? }, "the parent must settle after release"
    @supervisor.reap_orphans
    assert_equal parent.id, child.parent_id, "reparenting must not rewrite a settled chain"
  ensure
    gate << :release if gate
  end

  # =========================================================================
  # 15. Subagent Step Budget Negotiation & Archetype Inference
  # =========================================================================

  def test_subagent_step_markers_injected_each_step
    call_count = 0
    resp_tool = Struct.new(:content, :tool_calls).new("Working", [{ "id" => "c1", "tool" => "dummy", "args" => {} }])
    resp_done = Struct.new(:content, :tool_calls).new("Done", [])

    provider = Object.new
    provider.define_singleton_method(:complete) do |_hist, _opts = {}|
      call_count += 1
      call_count < 4 ? resp_tool : resp_done
    end

    inst = @supervisor.spawn(
      role: "Marker Worker",
      prompt: "Step test",
      provider: provider,
      max_steps: 4
    )

    assert wait_until(3.0, step: 0.01) { !inst.running? }

    assert_equal :completed, inst.state
    markers = inst.history.select { |msg| msg[:content].to_s.start_with?("[Step ") }.map { |m| m[:content] }
    assert_equal ["[Step 1/4]", "[Step 2/4]", "[Step 3/4]", "[Step 4/4]"], markers
    assert_nil inst.history.find { |msg| msg[:content]&.include?("[Step budget warning]") },
               "Plan 109: the 75% latch is gone; per-step transparency markers replace it"
  end

  def test_subagent_budget_expansion_resumes_waiting_worker
    call_count = 0
    resp_tool = Struct.new(:content, :tool_calls).new("Working", [{ "id" => "c1", "tool" => "dummy", "args" => {} }])
    resp_done = Struct.new(:content, :tool_calls).new("Finished work", [])

    provider = Object.new
    provider.define_singleton_method(:complete) do |_hist, _opts = {}|
      call_count += 1
      call_count <= 2 ? resp_tool : resp_done
    end

    bus = Rubik::EventBus.new
    supervisor = Rubik::Orchestrator::Subagent::Supervisor.new(
      root_context: @root_context,
      event_bus: bus,
      root_dir: @ws_root
    )
    paused_payload = nil
    bus.subscribe(Rubik::Orchestrator::Subagent::Notices::BUDGET_EXHAUSTED_EVENT) { |p| paused_payload = p }

    inst = supervisor.spawn(
      role: "Extensible Worker",
      prompt: "Long task",
      provider: provider,
      max_steps: 2
    )

    assert wait_until(3.0, step: 0.01) { !paused_payload.nil? && inst.state == :waiting_budget }

    assert_equal :waiting_budget, inst.state
    assert paused_payload, "Budget pause must arrive on the event bus"
    assert_equal inst.id, paused_payload[:id]
    assert_equal :waiting_budget, paused_payload[:state]
    assert_equal 2, paused_payload[:max_steps]
    assert_equal 2, inst.current_step

    ok = supervisor.extend_budget(inst.id, 5)
    assert ok
    assert_equal 7, inst.max_steps

    assert wait_until(3.0, step: 0.01) { !inst.running? }

    assert_equal :completed, inst.state
    assert_equal "Finished work", inst.result

    supervisor.shutdown_all
  end

  def test_pause_and_await_budget_expansion_timeout
    resp_tool = Struct.new(:content, :tool_calls).new("Working", [{ "id" => "c1", "tool" => "dummy", "args" => {} }])
    provider = Object.new
    provider.define_singleton_method(:complete) { |_hist, _opts = {}| resp_tool }

    cfg = Rubik::Config.new
    cfg.set("subagents.budget_wait_timeout", 0.05)
    bus = Rubik::EventBus.new
    supervisor = Rubik::Orchestrator::Subagent::Supervisor.new(
      root_context: @root_context,
      event_bus: bus,
      config: cfg,
      root_dir: @ws_root
    )
    completed_payload = nil
    bus.subscribe(Rubik::Orchestrator::Subagent::Notices::COMPLETED_EVENT) { |p| completed_payload = p }

    inst = supervisor.spawn(role: "Timeout Worker", prompt: "Work", provider: provider, max_steps: 2)

    assert wait_until(3.0, step: 0.01) { !completed_payload.nil? }

    assert_equal :budget_exhausted, inst.state, "State must be :budget_exhausted, never :completed"
    refute inst.active?, "A budget-exhausted subagent is not active"
    refute inst.running?, "A budget-exhausted subagent is not running"
    assert_includes inst.to_h[:state_note], "Subagent reached step budget (2 steps) and halted: task was NOT completed."
    assert_includes inst.to_h[:state_note], "Budget expansion was not received from the maestro."
    assert_nil inst.result, "result is terminal-only: the halt narrates through state_note"
    assert completed_payload, "the terminal COMPLETED event must fire for the timed-out worker"
    assert_equal :budget_exhausted, completed_payload[:state]
    assert_equal 2, completed_payload[:max_steps], "COMPLETED carries max_steps for the count-bearing guidance"

    supervisor.shutdown_all
  end

  def test_manage_subagents_tool_extend_budget
    tool = Rubik::Tools::ManageSubagentsTool.new(supervisor: @supervisor, runtime_context: @root_context)
    inst = @supervisor.spawn(role: "Budget Agent", prompt: "Awaiting budget", max_steps: 5, provider: always_tool_provider)
    assert wait_until { inst.state == :waiting_budget }, "worker must genuinely park at its step budget"

    status_res = tool.execute("action" => "status", "conversation_id" => inst.id)
    assert_includes status_res, "waiting_budget"
    assert_includes status_res, "extend_budget"

    extend_res = tool.execute("action" => "extend_budget", "conversation_id" => inst.id, "steps" => 10)
    assert_includes extend_res, "successfully extended by 10 steps"
    assert_equal 15, inst.max_steps

    # A full budget burn proves the resume genuinely happened.
    assert wait_until { inst.state == :waiting_budget }, "worker must burn its grant and re-park"
    assert_equal inst.max_steps, inst.current_step, "re-park means the grant was fully consumed"
  end

  def test_send_message_tool_with_steps_grant
    msg_tool = Rubik::Tools::SendMessageTool.new(supervisor: @supervisor, runtime_context: @root_context)
    inst = @supervisor.spawn(role: "Waiting Agent", prompt: "Work", max_steps: 5, provider: always_tool_provider)
    assert wait_until { inst.state == :waiting_budget }, "worker must genuinely park at its step budget"

    res = msg_tool.execute(
      "recipient" => inst.id,
      "message" => "Take 10 more steps to finish",
      "steps" => 10
    )
    assert_includes res, "Message successfully delivered"
    assert_equal 15, inst.max_steps

    # A full budget burn proves the resume genuinely happened.
    assert wait_until { inst.state == :waiting_budget }, "worker must burn its grant and re-park"
    assert_equal inst.max_steps, inst.current_step, "re-park means the grant was fully consumed"
  end

  def test_manage_subagents_tool_extend_and_resume_budget_exhausted
    cfg = Rubik::Config.new
    cfg.set("subagents.budget_wait_timeout", 0.05)
    supervisor = Rubik::Orchestrator::Subagent::Supervisor.new(
      root_context: @root_context,
      config: cfg,
      root_dir: @ws_root,
      provider: always_tool_provider
    )
    tool = Rubik::Tools::ManageSubagentsTool.new(supervisor: supervisor, runtime_context: @root_context)
    inst = supervisor.spawn(role: "Exhausted Agent", prompt: "Work", max_steps: 5)
    assert wait_until { inst.state == :budget_exhausted }, "worker must genuinely time out its budget wait"

    # 1. extend_budget action
    extend_res = tool.execute("action" => "extend_budget", "conversation_id" => inst.id, "steps" => 15)
    assert_includes extend_res, "successfully extended by 15 steps"
    assert_equal 20, inst.max_steps
    # The worker burns the grant and re-exhausts; the next action needs the
    # parked-again state (resume refuses a mid-flight worker).
    assert wait_until { inst.state == :budget_exhausted }, "worker must burn its grant and re-exhaust"

    # 2. resume action on budget_exhausted
    resume_res = tool.execute("action" => "resume", "conversation_id" => inst.id, "steps" => 10)
    assert_includes resume_res, "successfully resumed"
    assert_equal 30, inst.max_steps
    assert wait_until { inst.state == :budget_exhausted }, "worker must burn its grant and re-exhaust"

    # 3. send_message action with steps on budget_exhausted
    msg_tool = Rubik::Tools::SendMessageTool.new(supervisor: supervisor, runtime_context: @root_context)
    msg_res = msg_tool.execute("recipient" => inst.id, "message" => "Finish task", "steps" => 10)
    assert_includes msg_res, "Message successfully delivered"
    assert_equal 40, inst.max_steps
    assert wait_until { inst.state == :budget_exhausted }, "worker must burn its grant and re-exhaust"
    assert_equal inst.max_steps, inst.current_step, "re-exhaustion means the final grant was fully consumed"

    supervisor.shutdown_all
  end

  def test_send_message_to_parent_agent
    bus = Rubik::EventBus.new
    supervisor = Rubik::Orchestrator::Subagent::Supervisor.new(
      root_context: @root_context,
      event_bus: bus,
      root_dir: @ws_root
    )
    msg_tool = Rubik::Tools::SendMessageTool.new(supervisor: supervisor, runtime_context: @root_context)
    parent_msgs = []
    bus.subscribe(:subagent_message_to_parent) { |p| parent_msgs << p }

    res = msg_tool.execute("recipient" => "agent-0", "message" => "Review complete with 3 findings")
    assert_includes res, "Message successfully delivered to the maestro supervisor"
    assert_equal 1, parent_msgs.size
    assert_equal "Review complete with 3 findings", parent_msgs.first[:message]
    assert_equal "agent-0", parent_msgs.first[:sender_id],
                 "root plane keeps the machine default sender (no sender coeffect there)"
  end

  # B5 tolerance adopted by send_message (arch-deepening 2026-10-08 #8):
  # the recipient goes through the same dialect normalizer as
  # manage_subagents, but a multi-id list is an explicit rejection.
  def test_send_message_rejects_multi_recipient_list_with_pinned_error
    msg_tool = Rubik::Tools::SendMessageTool.new(supervisor: @supervisor, runtime_context: @root_context)

    res = msg_tool.execute("recipient" => '["subagent-5", "subagent-6"]', "message" => "batch")
    assert_includes res, "send_message takes ONE recipient"
    assert_includes res, "got 2 (subagent-5, subagent-6)"
    assert_includes res, "Send one message per recipient"
  end

  def test_send_message_resolves_a_single_id_from_a_json_array_string
    bus = Rubik::EventBus.new
    supervisor = Rubik::Orchestrator::Subagent::Supervisor.new(
      root_context: @root_context, event_bus: bus, root_dir: @ws_root
    )
    msg_tool = Rubik::Tools::SendMessageTool.new(supervisor: supervisor, runtime_context: @root_context)
    parent_msgs = []
    bus.subscribe(:subagent_message_to_parent) { |p| parent_msgs << p }

    res = msg_tool.execute("recipient" => '["agent-0"]', "message" => "single-element dialect")
    assert_includes res, "Message successfully delivered to the maestro supervisor"
    assert_equal 1, parent_msgs.size
  end

  def test_send_message_tolerates_a_quoted_recipient
    msg_tool = Rubik::Tools::SendMessageTool.new(supervisor: @supervisor, runtime_context: @root_context)

    res = msg_tool.execute("recipient" => "'agent-0'", "message" => "quoted dialect")
    assert_includes res, "Message successfully delivered to the maestro supervisor"
  end

  def test_send_message_from_subagent_plane_attributes_real_sender
    bus = Rubik::EventBus.new
    supervisor = Rubik::Orchestrator::Subagent::Supervisor.new(
      root_context: @root_context,
      event_bus: bus,
      root_dir: @ws_root
    )
    child = @root_context.extend
    child.provide(Rubik::Coeffects::SUBAGENT_SENDER_ID, "subagent-9")
    msg_tool = Rubik::Tools::SendMessageTool.new(supervisor: supervisor, runtime_context: child)
    parent_msgs = []
    bus.subscribe(:subagent_message_to_parent) { |p| parent_msgs << p }

    res = msg_tool.execute("recipient" => "init-0", "message" => "Stage report")
    assert_includes res, "Message successfully delivered to the maestro supervisor"
    assert_equal 1, parent_msgs.size
    assert_equal "subagent-9", parent_msgs.first[:sender_id],
                 "subagent-plane messages must carry their REAL sender id, not the agent-0 default"
  ensure
    child&.dispose
  end

  def test_scoped_registry_rebinds_send_message_to_child_context
    source = Rubik::Tools::Registry.new
    source.register(Rubik::Tools::SendMessageTool.new(supervisor: @supervisor, runtime_context: @root_context))
    child = @root_context.extend
    scoped = Rubik::Orchestrator::Subagent::ScopedRegistry.build(
      source_registry: source, type_def: Rubik::Orchestrator::Subagent::TypeRegistry.new.get("self"),
      child_ctx: child, buffer: nil, parent_buffer: nil
    )

    rebound = scoped.get("send_message")
    refute_nil rebound, "self filter must keep send_message"
    assert_same child, rebound.instance_variable_get(:@runtime_context),
                "subagent plane binds the child ctx so sender attribution can resolve"
    refute_same source.get("send_message"), rebound, "a fresh tool instance is minted per spawn"
  ensure
    child&.dispose
  end

  # End-to-end pin for the SUBAGENT_SENDER_ID provides (init0-maestro plan
  # D3): the seam under test is supervisor#spawn/redeploy, NOT a hand-wired
  # coeffect — deleting either provide line must fail HERE instead of
  # silently reverting subagent messages to the agent-0 default. The gate
  # provider parks the worker mid-turn (RUNNING, child ctx alive), which is
  # when the scoped send_message is actually usable.
  def test_spawned_subagent_send_message_attributes_its_own_id_across_redeploy
    bus = Rubik::EventBus.new
    gate = Queue.new
    provider = Object.new
    provider.define_singleton_method(:complete) do |_h, _o = {}|
      gate.pop # park the worker mid-turn — RUNNING with a live child ctx
      Struct.new(:content, :tool_calls).new("ok", [])
    end
    supervisor = Rubik::Orchestrator::Subagent::Supervisor.new(
      root_context: @root_context, event_bus: bus, root_dir: @ws_root,
      provider: provider, tool_registry: @tool_registry, buffer_manager: @buffer_manager
    )
    @root_context.provide(Rubik::Coeffects::SUBAGENT_SUPERVISOR, supervisor)
    parent_msgs = []
    bus.subscribe(:subagent_message_to_parent) { |p| parent_msgs << p }
    inst = supervisor.spawn(role: "E2E Sender", prompt: "first", type_name: "self", max_steps: 5)
    wait_until { inst.state == :running }

    res = inst.tool_registry.get("send_message").execute("recipient" => "init-0", "message" => "stage report")
    assert_includes res, "Message successfully delivered to the maestro supervisor"
    assert_equal inst.id, parent_msgs.first[:sender_id],
                 "spawn's provide is load-bearing: scoped tool → coeffect → event payload carries the REAL id"

    gate << :release
    wait_until { inst.terminal_and_settled? }
    supervisor.redeploy(inst.id, prompt: "follow-up")
    wait_until { inst.state == :running }
    parent_msgs.clear
    res2 = inst.tool_registry.get("send_message").execute("recipient" => "root", "message" => "second report")
    assert_includes res2, "Message successfully delivered to the maestro supervisor"
    assert_equal inst.id, parent_msgs.first[:sender_id],
                 "redeploy re-provides the sender coeffect into the FRESH child ctx"
  ensure
    gate << :release
    supervisor&.shutdown_all
  end

  def test_post_message_sender_labels_the_drained_history_entry
    inst = Rubik::Orchestrator::Subagent::Instance.new(
      id: "subagent-label", parent_id: "agent-0", role: "Labeler", type_name: "research",
      prompt: "Work", context: @root_context, tool_registry: nil,
      max_steps: 10, root_dir: @ws_root
    )
    inst.transition!(:running)
    inst.post_message("Sibling handoff", sender: "subagent-3")
    inst.post_message("Root steering", sender: "agent-0")
    inst.post_message("Legacy root push")
    inst.drain_inbox_into_history

    contents = inst.history_snapshot.map { |h| h[:content] }
    assert_includes contents, "[Message from subagent-3]: Sibling handoff",
                    "sibling messages must carry their REAL sender id"
    assert_includes contents, "[Message from maestro]: Root steering",
                    "the agent-0 machine name renders as the maestro persona"
    assert_includes contents, "[Message from maestro]: Legacy root push"
  ensure
    inst&.cleanup
  end

  def test_smart_archetype_inference
    tool = Rubik::Tools::InvokeSubagentTool.new(supervisor: @supervisor, runtime_context: @root_context)

    coder_specs = [
      { "role" => "Debugger", "prompt" => "Fix auth token expiration bug" },
      { "role" => "Developer", "prompt" => "Patch security guard rule in guard.rb" },
      { "role" => "Engineer", "prompt" => "Implement budget negotiation protocol" },
      { "role" => "Refactorer", "prompt" => "Refactor context manager methods" },
      { "role" => "Writer", "prompt" => "Write new test cases for subagent" },
      { "role" => "Editor", "prompt" => "Edit prompt builder templates" },
      { "role" => "Engineer", "prompt" => "Please implement retry support" },
      { "role" => "Developer", "prompt" => "Can you fix the parser?" }
    ]

    coder_specs.each do |args|
      specs = tool.send(:extract_subagent_specs, args)
      assert_equal "coder", specs.first[:type_name], "Expected 'coder' archetype for: #{args['prompt']}"
    end

    research_specs = [
      { "role" => "Researcher", "prompt" => "Explore the project file tree and architecture" },
      { "role" => "Analyst", "prompt" => "Check status of open background tasks" },
      { "role" => "Researcher", "prompt" => "Research how to create a plugin" },
      { "role" => "Researcher", "prompt" => "Research how to fix the auth bug" },
      { "role" => "Analyst", "prompt" => "Explain how to implement retries" },
      { "role" => "Reviewer", "prompt" => "Review the patch that fixes the crash" }
    ]

    research_specs.each do |args|
      specs = tool.send(:extract_subagent_specs, args)
      assert_equal "research", specs.first[:type_name], "Expected 'research' archetype for: #{args['prompt']}"
    end

    explicit_spec = tool.send(:extract_subagent_specs, "type_name" => "custom", "role" => "Worker", "prompt" => "Fix bug")
    assert_equal "custom", explicit_spec.first[:type_name]
  end

  def test_repl_subagents_extend_command
    out = StringIO.new
    shell = Rubik::REPL::Shell.new(output: out, root_dir: @ws_root)
    sup = Rubik::REPL::Commands::Subagents.resolve_supervisor(shell)

    inst = sup.spawn(role: "REPL Worker", prompt: "Work", max_steps: 5, provider: always_tool_provider)
    assert wait_until { inst.state == :waiting_budget }, "worker must genuinely park at its step budget"

    shell.execute_command(Rubik::REPL::CommandParser.parse("!subagents extend #{inst.id} 15"))
    assert_includes out.string, "Extended budget for #{inst.id} by 15 steps"
    assert_equal 20, inst.max_steps

    # A full budget burn proves the resume genuinely happened.
    assert wait_until { inst.state == :waiting_budget }, "worker must burn its grant and re-park"
    assert_equal inst.max_steps, inst.current_step, "re-park means the grant was fully consumed"

    shell.stop
  end

  def test_repl_subagents_extend_command_defaults_to_grant_constant
    resp = Struct.new(:content, :tool_calls).new("Working", [{ "id" => "c1", "tool" => "dummy", "args" => {} }])
    provider = Object.new
    provider.define_singleton_method(:complete) { |_hist, _opts = {}| resp }
    sup = Rubik::Orchestrator::Subagent::Supervisor.new(root_context: @root_context, provider: provider, root_dir: @ws_root)

    inst = sup.spawn(role: "REPL Default Grant", prompt: "Work", max_steps: 5)
    assert wait_until(3.0, step: 0.01) { inst.state == :waiting_budget }
    assert_equal :waiting_budget, inst.state, "worker must genuinely pause at its step budget first"

    out = StringIO.new
    Rubik::REPL::Commands::Subagents.handle_extend(Struct.new(:out).new(out), sup, inst.id, nil)

    assert_includes out.string, "by 20 steps", "no-arg extend grants Budget::DEFAULT_GRANT_STEPS, not the old drifted 10"
    assert_equal 25, inst.max_steps

    sup.shutdown_all
  end

  def test_supervisor_wait_for
    inst1 = @supervisor.spawn(role: "Fast Worker 1", prompt: "P1")
    inst2 = @supervisor.spawn(role: "Fast Worker 2", prompt: "P2")

    results = @supervisor.wait_for([inst1.id, inst2.id], timeout: 3)
    assert_equal 2, results.size
    assert_equal "completed", results.first[:state]
    assert_equal "completed", results.last[:state]
  end

  def test_manage_subagents_tool_wait_action
    tool = Rubik::Tools::ManageSubagentsTool.new(supervisor: @supervisor, runtime_context: @root_context)
    inst = @supervisor.spawn(role: "Waitable Worker", prompt: "Do quick work")

    res = tool.execute("action" => "wait", "conversation_ids" => [inst.id], "timeout" => 3)
    assert_includes res, "Subagents wait finished"
    assert_includes res, inst.id
    assert_includes res, "COMPLETED"
  end

  def test_repl_subagents_wait_command
    out = StringIO.new
    shell = Rubik::REPL::Shell.new(output: out, root_dir: @ws_root)
    sup = Rubik::REPL::Commands::Subagents.resolve_supervisor(shell)

    inst = sup.spawn(role: "REPL Waitable", prompt: "Quick work")

    shell.execute_command(Rubik::REPL::CommandParser.parse("!subagents wait #{inst.id} 3"))
    assert_includes out.string, "Subagents Wait Finished"
    assert_includes out.string, inst.id

    shell.stop
  end

  def test_default_max_steps_from_config
    # Default without explicit config should be 88
    inst_default = @supervisor.spawn(role: "Default Budget Worker", prompt: "Work")
    assert_equal 88, inst_default.max_steps

    # Custom config
    custom_cfg = Rubik::Config.new
    custom_cfg.set("subagents.default_max_steps", 42)
    sup_custom = Rubik::Orchestrator::Subagent::Supervisor.new(
      root_context: @root_context,
      config: custom_cfg,
      root_dir: @ws_root
    )
    assert_equal 42, sup_custom.default_max_steps
    inst_custom = sup_custom.spawn(role: "Custom Budget Worker", prompt: "Work")
    assert_equal 42, inst_custom.max_steps

    sup_custom.shutdown_all
  end

  def test_manage_subagents_wait_with_budget_pause_guidance
    tool = Rubik::Tools::ManageSubagentsTool.new(supervisor: @supervisor, runtime_context: @root_context)
    inst = @supervisor.spawn(role: "Exhausted Worker", prompt: "Work", max_steps: 5, provider: always_tool_provider)
    assert wait_until { inst.state == :waiting_budget }, "worker must genuinely park at its step budget"

    res = tool.execute("action" => "wait", "conversation_ids" => [inst.id], "timeout" => 1)
    assert_includes res, "WAITING_BUDGET"
    assert_includes res, "Guidance: Subagent reached step budget (5 steps) and paused."
    assert_includes res, "manage_subagents(action: 'extend_budget', conversation_id: '#{inst.id}', steps: 20)"

    # budget_exhausted guidance, on a worker that genuinely timed out
    cfg = Rubik::Config.new
    cfg.set("subagents.budget_wait_timeout", 0.05)
    sup_timed_out = Rubik::Orchestrator::Subagent::Supervisor.new(
      root_context: @root_context,
      config: cfg,
      root_dir: @ws_root,
      provider: always_tool_provider
    )
    exhausted = sup_timed_out.spawn(role: "Timed-Out Worker", prompt: "Work", max_steps: 5)
    assert wait_until { exhausted.state == :budget_exhausted }, "worker must genuinely time out its budget wait"
    timed_out_tool = Rubik::Tools::ManageSubagentsTool.new(supervisor: sup_timed_out, runtime_context: @root_context)

    res_exhausted = timed_out_tool.execute("action" => "wait", "conversation_ids" => [exhausted.id], "timeout" => 1)
    assert_includes res_exhausted, "BUDGET_EXHAUSTED"
    assert_includes res_exhausted, "Guidance: Subagent reached step budget (5 steps) and halted: task was NOT completed. Inspect transcript or spawn a new subagent."

    sup_timed_out.shutdown_all
  end

  def test_shell_subagent_notices_buffered_during_active_loop
    temp_dir = mint_test_root
    out = StringIO.new
    shell = Rubik::REPL::Shell.new(output: out, root_dir: temp_dir)
    # The routing gate reads @running (only Shell#run sets it); drive the seam
    # as a running shell would.
    shell.instance_variable_set(:@running, true)

    received = []
    mock_loop = Object.new
    mock_loop.define_singleton_method(:enqueue_subagent_notice) { |notice| received << notice }
    shell.active_loop = mock_loop

    # Drive the REAL seam end-to-end: emit contract -> bus -> subscriber -> route.
    shell.event_bus.emit(Rubik::Orchestrator::Subagent::Notices::COMPLETED_EVENT,
                         { id: "subagent-99", role: "Worker", state: :completed })

    # Output must NOT have the notice while @active_loop is running; the model
    # channel is buffered into the loop queue instead.
    refute_includes out.string, "subagent-99"
    assert_equal 1, received.size
    assert_equal :completed, received.first[:kind]
    assert_equal "subagent-99", received.first[:id]

    # End of turn clears the active loop and flushes the buffered user channel
    shell.active_loop = nil
    shell.flush_subagent_notices!

    assert_includes out.string, "subagent-99"
    assert_includes out.string, "⚡ [Subagent Completed]"

    shell.stop
  ensure
    remove_temp_dir(temp_dir) if temp_dir
  end

  # Issue #619: a failing merge must not skip the remaining choreography,
  # the terminal notice, or the broadcast that releases a blocked waiter.
  def test_completion_failure_still_notifies_and_wakes_waiters
    notices = Queue.new
    bus = Object.new
    bus.define_singleton_method(:emit) do |event, payload, **_kw|
      notices << [event, payload]
    end
    gate = Queue.new
    provider = Object.new
    provider.define_singleton_method(:complete) do |_h, _o = {}|
      gate.pop
      Struct.new(:content, :tool_calls).new("done", [])
    end
    supervisor = Rubik::Orchestrator::Subagent::Supervisor.new(
      root_context: @root_context, buffer_manager: @buffer_manager,
      tool_registry: @tool_registry, event_bus: bus, provider: provider, root_dir: @ws_root
    )
    later_steps = Queue.new
    supervisor.define_singleton_method(:merge_branch_buffer) { |_inst| raise "merge exploded" }
    original_reap = supervisor.method(:reap_orphans)
    supervisor.define_singleton_method(:reap_orphans) do
      later_steps << :reaped
      original_reap.call
    end

    inst = supervisor.spawn(role: "Broken Merge Worker", prompt: "Finish", workspace: "branch")
    waiter = Thread.new { supervisor.wait([inst.id], timeout: 2) }
    sleep 0.05 # park the waiter on the condition before the worker settles
    released_at = Time.now
    gate << :go

    outcome = Timeout.timeout(5) { waiter.value }
    assert outcome.settled?, "waiter must observe a settled execution"
    assert_operator Time.now - released_at, :<, 1.0, "waiter must be woken by the completion broadcast, not its timeout"
    assert_equal :reaped, Timeout.timeout(2) { later_steps.pop }, "later choreography steps must still run"
    event, payload = Timeout.timeout(2) { notices.pop }
    assert_equal Rubik::Orchestrator::Subagent::Notices::COMPLETED_EVENT, event
    assert_equal inst.id, payload[:id]
    assert_equal :completed, payload[:state]
  ensure
    gate << :go if gate
    waiter&.join(1)
    supervisor&.shutdown_all
  end

  private

  # A provider whose every answer asks for another tool call: a worker
  # driven by it never finishes and parks at its step budget.
  def always_tool_provider
    resp = Struct.new(:content, :tool_calls).new("Working", [{ "id" => "c1", "tool" => "dummy", "args" => {} }])
    provider = Object.new
    provider.define_singleton_method(:complete) { |_h, _o = {}| resp }
    provider
  end

  # A provider that blocks until released through the returned gate.
  def gated_provider
    gate = Queue.new
    provider = Object.new
    provider.define_singleton_method(:complete) { |_h, _o = {}| gate.pop }
    [provider, gate]
  end
end
