# frozen_string_literal: true

require_relative "../test_helper"
require "stringio"

class TestTaskManager < Minitest::Test
  def setup
    # Plan 111 F1: `ruby` is database-less and fail-closed at the command
    # gate — these tests play the operator allowlisting the interpreter.
    @guard = Rubik::Security::Guard.new(command_allowlist: ["ruby"])
    @context = Rubik::Runtime::Context.new
    @task_manager = Rubik::Runtime::TaskManager.new(guard: @guard, context: @context)
  end

  def teardown
    @task_manager&.kill_all
    @context&.dispose unless @context&.disposed?
  end

  # =========================================================================
  # RingBuffer Tests
  # =========================================================================

  def test_ring_buffer_fifo_eviction
    buf = Rubik::Runtime::RingBuffer.new(5)
    10.times { |i| buf.push("line-#{i}") }

    assert_equal 5, buf.size
    assert_equal ["line-5", "line-6", "line-7", "line-8", "line-9"], buf.tail(10)
    assert_equal ["line-8", "line-9"], buf.tail(2)
  end

  def test_ring_buffer_thread_safety
    buf = Rubik::Runtime::RingBuffer.new(100)
    threads = 5.times.map do |t|
      Thread.new do
        20.times { |i| buf.push("t#{t}-#{i}") }
      end
    end
    threads.each(&:join)

    assert_equal 100, buf.size
  end

  def test_ring_buffer_clear_and_empty
    buf = Rubik::Runtime::RingBuffer.new(10)
    assert buf.empty?
    buf.push("hello")
    refute buf.empty?
    buf.clear
    assert buf.empty?
    assert_equal 0, buf.size
  end

  # =========================================================================
  # TaskManager Lifecycle Tests
  # =========================================================================

  def test_start_and_completion_of_successful_command
    task = @task_manager.start('ruby -e "puts %(RUBIK_TASK_OK)"')
    assert_equal "task-1", task.id
    assert task.pid.positive?

    # Wait briefly for process to finish
    assert wait_until(5.0, step: 0.01) { !task.running? }

    assert_equal :completed, task.status
    assert_equal 0, task.exit_code
    logs = @task_manager.logs(task.id)
    assert_includes logs, "RUBIK_TASK_OK"
  end

  def test_start_and_failure_of_erroneous_command
    task = @task_manager.start('ruby -e "exit 42"')

    assert wait_until(5.0, step: 0.01) { !task.running? }

    assert_equal :failed, task.status
    assert_equal 42, task.exit_code
  end

  def test_pipe_deadlock_immunity_with_large_output
    # Generate 5,000 lines (far exceeds typical OS pipe buffer capacity)
    task = @task_manager.start('ruby -e "5000.times { |i| puts %(chunk_line_) + i.to_s }"')

    assert wait_until(10.0, step: 0.01) { !task.running? }

    assert_equal :completed, task.status
    logs = @task_manager.logs(task.id, tail: 50)
    assert_equal 50, logs.size
    assert logs.last.start_with?("chunk_line_")
  end

  def test_stdin_data_interaction
    # The fixture must survive a POSIX shell: `$stdout` inside double quotes
    # is expanded by /bin/sh to the EMPTY string before ruby ever sees it,
    # leaving `.sync = true; ...` — an instant SyntaxError, exit 1 (#103).
    # STDOUT is the same object with no shell metacharacters; cmd.exe passes
    # it through byte-identically, so the fixture is platform-neutral.
    task = @task_manager.start('ruby -e "STDOUT.sync = true; puts %(READY); input = gets; puts %(RESPONSE:) + input.strip"')

    # State polling, not a fixed ready-sleep: READY in the ring buffer
    # proves the child booted and is blocked in gets — running? is then a
    # meaningful assertion even on a slow CI runner.
    assert wait_until(5.0, step: 0.01) { !task.ring_buffer.empty? }
    assert_includes @task_manager.logs(task.id), "READY"
    assert task.running?

    ok = @task_manager.send_input(task.id, "ping_from_test")
    assert ok

    assert wait_until(5.0, step: 0.01) { !task.running? }

    assert_equal :completed, task.status
    logs = @task_manager.logs(task.id)
    assert_includes logs, "RESPONSE:ping_from_test"
  end

  def test_kill_running_process
    task = @task_manager.start('ruby -e "sleep 30"')
    assert task.running?

    killed = @task_manager.kill(task.id)
    assert killed
    assert_equal :killed, task.status

    assert wait_until(2.0, step: 0.01) { !task.running? }
    refute task.running?
  end

  def test_spatiotemporal_context_rollback_kills_process
    scoped_ctx = @context.extend
    task = @task_manager.start('ruby -e "sleep 30"', ctx: scoped_ctx)
    assert task.running?

    # Disposing scoped context should trigger LIFO inverse kill
    scoped_ctx.dispose

    assert wait_until(2.0, step: 0.01) { !task.running? }
    assert_equal :killed, task.status
    refute task.running?
  end

  def test_security_guard_blocks_dangerous_command
    assert_raises(Rubik::Security::BlockedWriteError) do
      @task_manager.start("rm -rf /")
    end
    assert_empty @task_manager.list
  end

  # =========================================================================
  # ManageTaskTool Tests
  # =========================================================================

  def test_manage_task_tool_actions
    tool = Rubik::Tools::ManageTaskTool.new(task_manager: @task_manager, guard: @guard, runtime_context: @context)

    # 1. Action: start (STDOUT, not $stdout — the shell would expand the
    #    latter to nothing and the child would die with a SyntaxError, then
    #    lose the kill race as already-FAILED, #103)
    start_res = tool.execute("action" => "start", "command" => 'ruby -e "STDOUT.sync = true; puts %(TOOL_OK); sleep 10"')
    assert_includes start_res, "Task started: task-1"
    assert_includes start_res, "RUNNING"

    # 2. Action: list
    list_res = tool.execute("action" => "list")
    assert_includes list_res, "=== Background Tasks (1) ==="
    assert_includes list_res, "[task-1] RUNNING"

    # 3. Action: status
    status_res = tool.execute("action" => "status", "task_id" => "task-1")
    assert_includes status_res, "Task: task-1"
    assert_includes status_res, "Status: RUNNING"

    # 4. Action: logs
    task = @task_manager.get("task-1")
    assert wait_until(5.0, step: 0.01) { !task&.ring_buffer&.empty? }

    logs_res = tool.execute("action" => "logs", "task_id" => "task-1")
    assert_includes logs_res, "TOOL_OK"

    # 5. Action: kill
    kill_res = tool.execute("action" => "kill", "task_id" => "task-1")
    assert_includes kill_res, "Task 'task-1' killed."

    # 6. Action: status after kill
    status_after = tool.execute("action" => "status", "task_id" => "task-1")
    assert_includes status_after, "Status: KILLED"
  end

  def test_manage_task_tool_validation_and_errors
    tool = Rubik::Tools::ManageTaskTool.new(task_manager: @task_manager, guard: @guard, runtime_context: @context)

    # Missing command
    res1 = tool.execute("action" => "start", "command" => "")
    assert_includes res1, "Missing required parameter 'command'"

    # Missing task_id
    res2 = tool.execute("action" => "status")
    assert_includes res2, "Missing required parameter 'task_id'"

    # Nonexistent task
    res3 = tool.execute("action" => "status", "task_id" => "nonexistent-99")
    assert_includes res3, "not found"

    # Blocked command
    res4 = tool.execute("action" => "start", "command" => "rm -rf /")
    assert(res4.include?("Security blocked:") || res4.include?("Dangerous command execution blocked"))
  end

  # =========================================================================
  # RunCommandTool Background Delegation
  # =========================================================================

  def test_run_command_tool_background_delegation
    runner = Rubik::Sandbox::Runner.new(root_dir: Dir.pwd)
    run_cmd = Rubik::Tools::RunCommandTool.new(
      guard: @guard,
      runner: runner,
      task_manager: @task_manager,
      runtime_context: @context
    )

    res = run_cmd.execute(
      "command" => 'ruby -e "STDOUT.sync = true; puts %(RUN_CMD_BG); sleep 10"',
      "background" => true
    )
    assert_includes res.to_s, "Command dispatched to background task [task-1]"

    task = @task_manager.get("task-1")
    assert task
    assert task.running?

    @task_manager.kill(task.id)
  end

  # =========================================================================
  # REPL !tasks Command Tests
  # =========================================================================

  def test_repl_tasks_command
    temp_dir = mint_test_root
    out = StringIO.new
    shell = Rubik::REPL::Shell.new(output: out, root_dir: temp_dir)
    # Plan 111 F1: `ruby` is database-less and fail-closed — the fixture
    # plays the operator allowlisting the interpreter for this shell.
    shell.guard.set_allowed_commands(["ruby"])

    # List empty
    shell.execute_command(Rubik::REPL::CommandParser.parse("!tasks"))
    assert_includes out.string, "No background tasks currently running"

    # Start a task via tool (STDOUT: $stdout would be expanded away by the
    # POSIX shell — same fixture bug as #103)
    tool = shell.tool_registry.get("manage_task")
    tool.execute("action" => "start", "command" => 'ruby -e "STDOUT.sync = true; puts %(REPL_TASK); sleep 10"')

    out.reopen
    shell.execute_command(Rubik::REPL::CommandParser.parse("!tasks"))
    assert_includes out.string, "task-1"
    assert_includes out.string, "RUNNING"

    # Kill task via REPL command
    out.reopen
    shell.execute_command(Rubik::REPL::CommandParser.parse("!tasks kill task-1"))
    assert_includes out.string, "Task 'task-1' killed."

    # Status after kill via REPL
    out.reopen
    shell.execute_command(Rubik::REPL::CommandParser.parse("!tasks status task-1"))
    assert_includes out.string, "Task: task-1"
    assert_includes out.string, "Status:   killed"

    shell.stop
  ensure
    remove_temp_dir(temp_dir) if temp_dir
  end

  def test_start_with_empty_command_raises_argument_error
    assert_raises(ArgumentError) { @task_manager.start("   ") }
    assert_raises(ArgumentError) { @task_manager.start("") }
  end

  def test_task_uptime_freezes_on_completion
    task = @task_manager.start('ruby -e "sleep 0.05"')
    assert wait_until(5.0, step: 0.01) { !task.running? }

    refute task.running?
    uptime1 = task.uptime
    sleep 0.02
    uptime2 = task.uptime
    assert_equal uptime1, uptime2
  end

  def test_manage_task_tool_camel_case_and_aliases
    tool = Rubik::Tools::ManageTaskTool.new(task_manager: @task_manager, guard: @guard, runtime_context: @context)

    start_res = tool.execute("action" => "start", "cmd" => 'ruby -e "sleep 5"')
    assert_includes start_res, "Task started: task-1"

    status_res = tool.execute("action" => "status", "taskId" => "task-1")
    assert_includes status_res, "Task: task-1"

    kill_res = tool.execute("action" => "kill", "taskId" => "task-1")
    assert_includes kill_res, "killed"

    kill_again = tool.execute("action" => "kill", "taskId" => "task-1")
    assert_includes kill_again, "already KILLED"
  end

  def test_inspect_runtime_tasks_target
    runtime_mgr = Rubik::Runtime::Manager.new
    runtime_mgr.context.provide(Rubik::Coeffects::TASK_MANAGER, @task_manager)
    tool = Rubik::Tools::InspectRuntimeTool.new(runtime_mgr)

    @task_manager.start('ruby -e "sleep 5"')
    res = tool.execute("target" => "tasks")
    assert_includes res, "[Background Tasks (1 Tracked)]:"
    assert_includes res, "task-1"
  end

  def test_context_dispose_triggers_kill_all
    ctx = Rubik::Runtime::Context.new
    mgr = Rubik::Runtime::TaskManager.new(guard: @guard, context: ctx)

    task = mgr.start('ruby -e "sleep 10"')
    assert task.running?

    ctx.dispose
    refute task.running?, "Context disposal must invoke kill_all inverse and stop child process"
    assert_equal :killed, task.status
  end

  # =========================================================================
  # Scoped Task-Unit Context (js-tangram ContextDisposedError incident)
  #
  # Kernel::Init#reap_dead_units! disposes a dead unit's context by
  # contract, so a ProcessUnit carrying the SHARED runtime root tore the
  # whole runtime down whenever a background task terminated: services
  # wiped, every subagent cascade-killed, and every later turn failing
  # with ContextDisposedError on the next root extend.
  # =========================================================================

  def test_process_unit_carries_scoped_child_not_shared_root
    init = Rubik::Kernel::Init.new
    manager = Rubik::Runtime::TaskManager.new(guard: @guard, context: @context, init: init)

    task = manager.start('ruby -e "exit 0"', ctx: @context)
    unit = init.get(task.id)

    refute_nil unit, "Task must register a kernel unit when an Init is available"
    assert_same @context, unit.context.parent,
                "ProcessUnit must carry a scoped child of the caller's context"
    refute_same @context, unit.context
  ensure
    manager&.kill_all
    init&.reap_dead_units!
  end

  def test_completed_task_reaping_disposes_scoped_context_and_spares_shared_root
    init = Rubik::Kernel::Init.new
    manager = Rubik::Runtime::TaskManager.new(guard: @guard, context: @context, init: init)
    @context.provide("sentinel_service", Object.new)
    baseline = @context.disposable_count

    task = manager.start('ruby -e "exit 0"', ctx: @context)
    assert wait_until(5.0, step: 0.01) { !task.running? }

    reaped = init.reap_dead_units!
    assert_equal [task.id], reaped.map(&:id)

    # Issue #763: reaped units are evicted from the Init registry, so the
    # reaped unit is reached through the reap result rather than init.get.
    unit = reaped.first
    assert_predicate unit.context, :disposed?, "Reaping must dispose the unit's own scoped context"
    assert_nil init.get(task.id), "a reaped unit must be evicted from the Init registry"
    refute @context.disposed?, "Reaping a dead task must never dispose the shared runtime root"
    assert @context.has?("sentinel_service"), "Root services must survive task reaping"
    assert_equal baseline, @context.disposable_count,
                 "Reap must prune the per-task scope from the root accumulator (zero-restart)"
    @context.extend # the incident signature: ContextDisposedError if the root died
  ensure
    manager&.kill_all
  end

  def test_start_on_disposed_runtime_fails_fast_without_spawning
    @context.dispose

    assert_raises(Rubik::Runtime::ContextDisposedError) do
      @task_manager.start('ruby -e "sleep 30"')
    end
    assert_empty @task_manager.list, "A failed start must not leave a spawned task behind"
  end

  def test_spawn_failure_rolls_back_the_scoped_task_context
    init = Rubik::Kernel::Init.new
    manager = Rubik::Runtime::TaskManager.new(guard: @guard, context: @context, init: init)
    baseline = @context.disposable_count

    Open3.stub(:popen3, ->(*_args) { raise Errno::ENOENT, "stubbed spawn failure" }) do
      error = assert_raises(Errno::ENOENT) do
        manager.start('ruby -e "exit 0"', ctx: @context)
      end
      assert_includes error.message, "stubbed spawn failure", "the ORIGINAL spawn error must surface"
    end

    assert_empty manager.list
    assert_equal 0, init.size, "A failed spawn must not register a kernel unit"
    assert_equal baseline, @context.disposable_count,
                 "Failed spawn must roll back the child context (cascade inverse pruned)"
  end

  def test_start_refuses_missing_chdir_before_popen3_and_rolls_back_scope
    missing_dir = File.join(Dir.tmpdir, "rubik_missing_task_chdir_#{Process.pid}_#{object_id}")
    refute File.directory?(missing_dir)
    baseline = @context.disposable_count
    called = false
    boom = lambda do |*, **|
      called = true
      raise "popen3 must not be reached"
    end

    Rubik::Log.stub(:error, ->(*_args) {}) do
      Open3.stub(:popen3, boom) do
        error = assert_raises(Rubik::Platform::SpawnError) do
          @task_manager.start('ruby -e "exit 0"', chdir: missing_dir, ctx: @context)
        end
        assert_includes error.message, "working directory does not exist"
      end
    end

    refute called, "Open3.popen3 must be gated behind validate_chdir!"
    assert_empty @task_manager.list
    assert_equal baseline, @context.disposable_count
  end

  def test_assembly_failure_kills_process_and_rolls_back_scope
    init = Rubik::Kernel::Init.new
    manager = Rubik::Runtime::TaskManager.new(guard: @guard, context: @context, init: init)
    baseline = @context.disposable_count

    init.stop # Init#register now raises StateError mid-assembly, after the spawn
    error = assert_raises(Rubik::Kernel::Unit::StateError) do
      manager.start('ruby -e "sleep 30"', ctx: @context)
    end
    assert_includes error.message, "stopped"

    task = manager.get("task-1")
    assert_equal :killed, task.status, "Assembly failure must kill the already-spawned process"
    assert_equal baseline, @context.disposable_count,
                 "Assembly failure must dispose the per-task child context"
  ensure
    manager&.kill_all
  end

  # =========================================================================
  # Per-task scope eviction (issue #763)
  #
  # 150 completed tasks used to leave 150 undisposed child contexts and 151
  # inverses on the parent (no Init), and 150 lingering reaped units in the
  # Init registry (with Init). The spawn layer is stubbed — no real
  # processes — with fake stdio pipes and a duck-typed wait thread.
  # =========================================================================

  def stub_task_spawn(manager)
    manager.define_singleton_method(:open_task_pipes) do |_cmd, _chdir, _ctx, **_kwargs|
      rs, ws = IO.pipe
      ws.close
      ro, wo = IO.pipe
      re, we = IO.pipe
      wo.close
      we.close
      wait_thr = Thread.new do
        sleep 0.01
        Struct.new(:exitstatus, :success?).new(0, true)
      ensure
        begin; ro.close; rescue IOError; nil; end
        begin; re.close; rescue IOError; nil; end
      end
      wait_thr.define_singleton_method(:pid) { rand(4_000_000..4_099_999) }
      [rs, ro, re, wait_thr]
    end
    yield
  ensure
    manager.singleton_class.remove_method(:open_task_pipes) if manager.singleton_class.method_defined?(:open_task_pipes)
  end

  def test_completed_tasks_without_init_dispose_their_scoped_contexts
    # Issue #1385 cap: the 150-task loop drives concurrent starts, so this
    # retention test injects a cap above the loop size.
    manager = Rubik::Runtime::TaskManager.new(guard: @guard, context: @context, config: { "tasks" => { "max_running" => 200 } })
    baseline_children = @context.instance_variable_get(:@children).size
    baseline_inverses = @context.disposable_count

    stub_task_spawn(manager) do
      150.times { |i| manager.start("ruby -e 'exit 0' # #{i}") }
    end
    assert wait_until(5.0, step: 0.01) { manager.list.none?(&:running?) }
    # Issue #785: task status flips terminal BEFORE the watcher disposes the
    # scope, so wait on the disposal invariant itself instead of the status.
    assert wait_until(5.0, step: 0.01) { @context.disposable_count == baseline_inverses },
           "the completion watcher must dispose every manager-owned per-task scope"

    assert_operator manager.list.size, :<=, Rubik::Runtime::TaskRetention::LIMIT,
                    "the task registry stays within its retention cap"
    children = @context.instance_variable_get(:@children)
    assert_equal baseline_children, children.size,
                 "every per-task child context must be pruned from the parent once the task completes"
    assert children.all?(&:disposed?), "no live per-task child context may remain"
    assert_equal baseline_inverses, @context.disposable_count,
                 "the parent's Omega accumulator must return to its baseline (zero-restart)"
  ensure
    manager&.kill_all
  end

  def test_completed_tasks_with_init_evict_units_at_reap
    init = Rubik::Kernel::Init.new(context: @context)
    # Issue #1385 cap: see test_completed_tasks_without_init_* above.
    manager = Rubik::Runtime::TaskManager.new(guard: @guard, context: @context, init: init, config: { "tasks" => { "max_running" => 200 } })

    stub_task_spawn(manager) do
      150.times { |i| manager.start("ruby -e 'exit 0' # #{i}") }
    end
    assert wait_until(5.0, step: 0.01) { manager.list.none?(&:running?) }

    # An Init owns the units: the watcher stays hands-off and reaping (turn
    # boundary / Init#stop) owns the scope disposal and eviction.
    assert_equal 150, init.size
    init.reap_dead_units!
    assert_operator init.size, :<=, Rubik::Runtime::TaskRetention::LIMIT,
                    "reaping must evict the dead units (issue #763)"
    children = @context.instance_variable_get(:@children)
    assert children.all?(&:disposed?), "reaping must dispose every per-task scope"
  ensure
    manager&.kill_all
    init&.reap_dead_units!
  end

  # Issue #586: the ring buffer bounds line COUNT not BYTES — a single huge
  # line (binary dump, minified JSON, no trailing newline) must be truncated
  # to MAX_LINE_BYTES.
  def test_ring_buffer_truncates_oversized_lines_to_byte_cap
    buf = Rubik::Runtime::RingBuffer.new(5)
    buf.push("x" * (Rubik::Runtime::RingBuffer::MAX_LINE_BYTES * 4))

    lines = buf.lines
    assert_equal 1, lines.size
    assert_operator lines[0].bytesize, :<=, Rubik::Runtime::RingBuffer::MAX_LINE_BYTES
  end

  # Issue #586: every pushed line passes through Security::Redactor — the
  # single choke point covering logs/list consumers.
  def test_ring_buffer_redacts_secret_shaped_lines
    buf = Rubik::Runtime::RingBuffer.new(5)
    secret = "sk-#{'a' * 30}"
    buf.push("token #{secret} end")

    stored = buf.lines[0]
    refute_includes stored, secret
    assert_includes stored, Rubik::Security::Redactor::MASK_STRING
  end

  # Issue #586: spawned children must not inherit credential-shaped host env
  # vars (task logs are model-visible; readonly `env` children would dump
  # them into the output).
  def test_start_strips_credential_env_from_child
    ENV["RUBIK_TEST_API_KEY"] = "supersecret-value"
    ENV["RUBIK_TEST_BENIGN"] = "benign-ok"
    cmd = "ruby -e \"puts 'KEYSIZE=' + ENV['RUBIK_TEST_API_KEY'].to_s.size.to_s; puts 'BENIGN=' + ENV['RUBIK_TEST_BENIGN'].to_s\""
    task = @task_manager.start(cmd)

    assert wait_until(5.0, step: 0.01) { !task.running? }

    logs = @task_manager.logs(task.id).join("\n")
    refute_includes logs, "supersecret-value"
    assert_includes logs, "KEYSIZE=0", "credential-shaped env var must be stripped from the child"
    assert_includes logs, "BENIGN=benign-ok", "benign env vars must stay inheritable"
  ensure
    ENV.delete("RUBIK_TEST_API_KEY")
    ENV.delete("RUBIK_TEST_BENIGN")
  end

  # Issue #586: child output containing credential-shaped strings is
  # redacted at push time, so model-visible `task logs` never carries it.
  def test_task_logs_redact_secret_shaped_output
    cmd = "ruby -e \"puts 'sk-' + 'a' * 30\""
    task = @task_manager.start(cmd)

    assert wait_until(5.0, step: 0.01) { !task.running? }

    logs = @task_manager.logs(task.id)
    refute logs.join("\n").include?("a" * 30)
    assert_includes logs.join("\n"), Rubik::Security::Redactor::MASK_STRING
  end

  # =========================================================================
  # Running-task cap (issue #1385: tasks.max_running, default 8)
  # =========================================================================

  def capped_manager(cap)
    Rubik::Runtime::TaskManager.new(
      guard: @guard, context: @context, config: { "tasks" => { "max_running" => cap } }
    )
  end

  def test_start_refuses_at_max_running_cap_with_guidance
    manager = capped_manager(2)
    baseline = @context.disposable_count

    manager.start('ruby -e "sleep 30"')
    manager.start('ruby -e "sleep 30"')
    error = assert_raises(Rubik::Runtime::TaskLimitExceededError) do
      manager.start('ruby -e "sleep 30"')
    end

    assert_equal "Cannot start task because 2 tasks are already running (limit 2). To fix, kill or wait for one.",
                 error.message
    assert_equal 2, manager.list.count(&:running?), "a refusal must not register a task"
    assert_equal baseline + 2, @context.disposable_count, "a refusal must not create a per-task scope"
  ensure
    manager&.kill_all
  end

  def test_start_allowed_after_a_running_task_finishes
    manager = capped_manager(1)
    first = manager.start('ruby -e "sleep 30"')

    assert_raises(Rubik::Runtime::TaskLimitExceededError) { manager.start('ruby -e "sleep 30"') }

    manager.kill(first.id)
    assert wait_until(5.0, step: 0.01) { !first.running? }
    second = manager.start('ruby -e "sleep 30"')
    assert second.running?
  ensure
    manager&.kill_all
  end

  def test_max_running_defaults_to_eight_without_config
    # No injected config and no CONFIG coeffect on @context: the issue
    # default (8) applies, matching DEFAULT_CONFIG["tasks"]["max_running"].
    assert_equal 8, Rubik::Runtime::TaskManager::DEFAULT_MAX_RUNNING
    assert_equal 8, Rubik::Config::Defaults::DEFAULT_CONFIG.dig("tasks", "max_running")

    8.times { @task_manager.start("ruby -e \"sleep 30\"") }
    error = assert_raises(Rubik::Runtime::TaskLimitExceededError) { @task_manager.start('ruby -e "sleep 30"') }
    assert_equal "Cannot start task because 8 tasks are already running (limit 8). To fix, kill or wait for one.",
                 error.message
  end

  def test_max_running_reads_config_coeffect_when_uninjected
    @context.provide(Rubik::Coeffects::CONFIG, { "tasks" => { "max_running" => 1 } })

    @task_manager.start('ruby -e "sleep 30"')
    error = assert_raises(Rubik::Runtime::TaskLimitExceededError) { @task_manager.start('ruby -e "sleep 30"') }
    assert_includes error.message, "(limit 1)"
  end

  # Issue #1385 race fix (review subagent-7): concurrent starts must not
  # race past the cap. A thread parked inside the spawn (slot reserved,
  # task not yet registered) must already occupy the only slot, so a
  # second start is refused even though no task is registered yet. The
  # old check-then-release code counted only registered tasks and let
  # both starts through.
  def test_concurrent_start_inside_spawn_occupies_the_slot
    manager = capped_manager(1)
    entered_spawn = Queue.new
    release_spawn = Queue.new
    wait_release = Queue.new
    fake_wait_thr = nil
    manager.define_singleton_method(:open_task_pipes) do |_cmd, _chdir, _ctx, **_kwargs|
      entered_spawn << true
      release_spawn.pop
      rs, ws = IO.pipe
      ws.close
      ro, wo = IO.pipe
      re, we = IO.pipe
      wo.close
      we.close
      fake_wait_thr = Thread.new do
        wait_release.pop
        Struct.new(:exitstatus, :success?).new(0, true)
      ensure
        begin; ro.close; rescue IOError; nil; end # EOF for the collector threads
        begin; re.close; rescue IOError; nil; end
      end
      fake_wait_thr.define_singleton_method(:pid) { rand(4_000_000..4_099_999) }
      [rs, ro, re, fake_wait_thr]
    end

    started = nil
    starter = Thread.new { started = manager.start('ruby -e "sleep 30"') }
    entered_spawn.pop # first start is parked in spawn, slot reserved, unregistered
    assert_empty manager.list, "the parked start has not registered a task yet"

    error = assert_raises(Rubik::Runtime::TaskLimitExceededError) { manager.start('ruby -e "sleep 30"') }
    assert_includes error.message, "(limit 1)"

    release_spawn << true
    assert starter.join(5), "the parked start must complete once released"
    assert started.running?
    assert_equal 1, manager.list.count(&:running?)
  ensure
    release_spawn << true if starter&.alive?
    starter&.join(5)
    wait_release << true # let the fake wait thread finish so the watcher exits
    wait_release << true # a second token: harmless if the thread already exited
    fake_wait_thr&.join(5)
    manager&.kill_all
  end

  # A failed start must release its reservation: after a spawn failure at
  # cap 1, the next start succeeds instead of being refused by a leaked slot.
  def test_failed_spawn_releases_the_reserved_slot
    manager = capped_manager(1)
    Open3.stub(:popen3, ->(*_args) { raise Errno::ENOENT, "stubbed spawn failure" }) do
      assert_raises(Errno::ENOENT) { manager.start('ruby -e "exit 0"') }
    end

    task = manager.start('ruby -e "sleep 30"')
    assert task.running?
  ensure
    manager&.kill_all
  end

  # Duck-typed injected configs can still carry a non-positive cap (schema
  # validation forbids < 1 for file/env config); it must fall back to the
  # default 8, not silently disable enforcement.
  def test_non_positive_max_running_falls_back_to_default
    assert_equal 8, capped_manager(0).send(:max_running_cap, @context)
    assert_equal 8, capped_manager(-3).send(:max_running_cap, @context)
  end

  # =========================================================================
  # Completion wait (issue #1383)
  # =========================================================================

  def test_wait_returns_terminal_task_with_exit_code
    task = @task_manager.start('ruby -e "sleep 0.1; exit 3"')

    result = @task_manager.wait(task.id, timeout: 10)

    assert_same task, result
    assert_equal :failed, result.status
    assert_equal 3, result.exit_code
  end

  def test_wait_returns_immediately_for_already_terminal_task
    task = @task_manager.start('ruby -e "exit 0"')
    assert wait_until(5.0, step: 0.01) { !task.running? }

    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    result = @task_manager.wait(task.id, timeout: 60)
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

    assert_same task, result
    assert_equal :completed, result.status
    assert_operator elapsed, :<, 1.0, "an already-terminal task must not burn the timeout"
  end

  def test_wait_timeout_returns_still_running_task
    task = @task_manager.start('ruby -e "sleep 30"')

    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    result = @task_manager.wait(task.id, timeout: 0.5)
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

    assert_same task, result
    assert result.running?, "a timeout must return the still-running task, never raise"
    assert_operator elapsed, :>=, 0.45
    assert_operator elapsed, :<, 5.0
  end

  def test_wait_timeout_zero_returns_running_task_immediately
    task = @task_manager.start('ruby -e "sleep 30"')

    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    result = @task_manager.wait(task.id, timeout: 0)
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

    assert_same task, result
    assert result.running?
    assert_operator elapsed, :<, 1.0, "timeout: 0 must not wait for the deadline"
  end

  def test_wait_wakes_on_kill
    task = @task_manager.start('ruby -e "sleep 30"')
    outcome = Queue.new
    waiter = Thread.new { capture_wait_outcome(outcome) { @task_manager.wait(task.id, timeout: 60) } }
    assert_waiter_parked(waiter)

    @task_manager.kill(task.id)

    assert_equal :killed, joined_wait_outcome(waiter, outcome).status
  ensure
    waiter&.kill if waiter&.alive?
    waiter&.join(5)
  end

  def test_wait_wakes_on_dispose
    ctx = Rubik::Runtime::Context.new
    manager = Rubik::Runtime::TaskManager.new(guard: @guard, context: ctx)
    task = manager.start('ruby -e "sleep 30"')
    outcome = Queue.new
    waiter = Thread.new { capture_wait_outcome(outcome) { manager.wait(task.id, timeout: 60) } }
    assert_waiter_parked(waiter)

    manager.dispose

    assert_equal :killed, joined_wait_outcome(waiter, outcome).status
  ensure
    waiter&.kill if waiter&.alive?
    waiter&.join(5)
    ctx&.dispose unless ctx&.disposed?
  end

  def test_dispose_wakes_waiters_when_a_sibling_kill_fails
    first = @task_manager.start('ruby -e "sleep 30"')
    second = @task_manager.start('ruby -e "sleep 30"')
    real_kill_tree = Rubik::Platform.method(:kill_tree)
    failing_kill_tree = lambda do |pid, **kwargs|
      raise Errno::EPERM, "kill_tree denied" if pid == first.pid

      real_kill_tree.call(pid, **kwargs)
    end
    outcome = Queue.new
    waiter = Thread.new { capture_wait_outcome(outcome) { @task_manager.wait(second.id, timeout: 60) } }
    assert_waiter_parked(waiter)

    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    Rubik::Platform.stub(:kill_tree, failing_kill_tree) do
      error = assert_raises(Errno::EPERM) { @task_manager.dispose }
      assert_includes error.message, "kill_tree denied"
    end
    result = joined_wait_outcome(waiter, outcome)
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

    assert_same second, result
    assert_equal :killed, second.status, "a sibling kill failure must not leave later children unkilled"
    assert_operator elapsed, :<, 2.0, "dispose must wake parked waiters immediately, not at their 60s timeout"
  ensure
    # kill() marks the task :killed before calling kill_tree, so a retry via
    # kill_all cannot reach the child whose kill_tree raised — clean it up here.
    real_kill_tree&.call(first&.pid)
    await_task_threads_exit(first, second)
    waiter&.kill if waiter&.alive?
    waiter&.join(5)
  end

  def test_wait_after_shutdown_returns_promptly_for_still_running_task
    task = @task_manager.start('ruby -e "sleep 30"')
    @task_manager.dispose
    task.status = :running # simulate a task left running past teardown

    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    result = @task_manager.wait(task.id, timeout: 60)
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

    assert_same task, result
    assert_operator elapsed, :<, 1.0, "wait after shutdown must not re-park up to the timeout"
  ensure
    await_task_threads_exit(task)
  end

  def test_shutdown_broadcast_wakes_parked_waiter_on_still_running_task
    task = @task_manager.start('ruby -e "sleep 30"')
    outcome = Queue.new
    waiter = Thread.new { capture_wait_outcome(outcome) { @task_manager.wait(task.id, timeout: 60) } }
    assert_waiter_parked(waiter)

    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    @task_manager.send(:signal_shutdown)
    result = joined_wait_outcome(waiter, outcome)
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

    assert_same task, result
    assert task.running?, "shutdown alone must release the waiter even when the task stays :running"
    assert_operator elapsed, :<, 2.0, "a parked waiter must not re-park past teardown"
  ensure
    @task_manager&.kill_all
    await_task_threads_exit(task)
    waiter&.kill if waiter&.alive?
    waiter&.join(5)
  end

  def test_wait_rejects_unknown_task_id_with_guidance
    error = assert_raises(Rubik::Error) { @task_manager.wait("task-999", timeout: 1) }
    assert_includes error.message, "task-999"
    assert_includes error.message, "To fix"
  end

  def test_wait_validates_timeout_early
    ["abc", -1, Float::NAN, Float::INFINITY, true].each do |invalid|
      error = assert_raises(ArgumentError) { @task_manager.wait("task-1", timeout: invalid) }
      assert_includes error.message, "To fix", "timeout #{invalid.inspect} needs an actionable error"
    end
  end

  def test_wait_clamps_timeout_to_default_and_max
    assert_equal 60.0, @task_manager.send(:validate_wait_timeout, nil)
    assert_equal 600.0, @task_manager.send(:validate_wait_timeout, 10_000)

    task = @task_manager.start('ruby -e "exit 0"')
    assert_equal :completed, @task_manager.wait(task.id, timeout: 10_000).status
  end

  def test_multiple_waiters_wake_on_completion
    task = @task_manager.start('ruby -e "sleep 0.2; exit 7"')
    outcomes = Queue.new
    waiters = 3.times.map do
      Thread.new { capture_wait_outcome(outcomes) { @task_manager.wait(task.id, timeout: 10) } }
    end

    waiters.each { |w| assert w.join(5), "every waiter must wake on completion" }
    3.times do
      result = pop_wait_outcome(outcomes)
      assert_equal :failed, result.status
      assert_equal 7, result.exit_code
    end
  ensure
    waiters&.each do |w|
      w.kill if w.alive?
      w.join(5)
    end
  end

  private

  # Poll until the waiter thread is blocked on the completion cond (mirrors
  # Thread#status synchronization in test_ast_extractor.rb) instead of a fixed
  # sleep that can fire before the thread ever enters cond.wait.
  def assert_waiter_parked(waiter)
    assert wait_until(2.0, step: 0.01) { waiter.status == "sleep" || !waiter.alive? },
           "waiter must park on the completion cond"
    assert_equal "sleep", waiter.status, "waiter must still be parked before the signal"
  end

  # StandardError covers wait-raises regressions; non-StandardError thread
  # deaths (e.g. Interrupt) still surface through Thread#join.
  def capture_wait_outcome(outcome)
    outcome << yield
  rescue StandardError => e
    outcome << e
  end

  def joined_wait_outcome(waiter, outcome, timeout: 5)
    flunk "waiter did not return within #{timeout}s" unless waiter.join(timeout)

    pop_wait_outcome(outcome)
  end

  def await_task_threads_exit(*tasks)
    wait_until(5.0, step: 0.01) do
      tasks.all? { |task| task&.collector_threads&.none?(&:alive?) && !task.wait_thread.alive? }
    end
  end

  def pop_wait_outcome(outcome)
    result = outcome.pop(timeout: 1)
    flunk "waiter produced no outcome" if result.nil?
    flunk "waiter raised #{result.class}: #{result.message}" if result.is_a?(Exception)

    result
  end
end
