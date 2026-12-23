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
    manager = Rubik::Runtime::TaskManager.new(guard: @guard, context: @context)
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
    manager = Rubik::Runtime::TaskManager.new(guard: @guard, context: @context, init: init)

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
end
