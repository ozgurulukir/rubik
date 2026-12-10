# frozen_string_literal: true

require_relative "../test_helper"

class TestSubagentResilience < Minitest::Test
  MockResponse = Struct.new(:content, :tool_calls)

  class FlakyProvider
    attr_reader :calls

    def initialize(errors_to_raise: [], final_response: nil)
      @errors = errors_to_raise.dup
      @final_response = final_response || MockResponse.new("Success after recovery", [])
      @calls = 0
    end

    def complete(_history, _opts = {})
      @calls += 1
      err = @errors.shift
      raise err if err

      @final_response
    end

    def chat(history, **opts)
      complete(history, opts)
    end
  end

  def setup
    @ws_root = mint_test_root
    @root_context = Rubik::Runtime::Context.new
    @config = Rubik::Config.new
    @config.set("subagents.network_retry_count", 2)
    @config.set("subagents.network_backoff_base", 0.01)
    @config.set("subagents.error_wait_timeout", 0.1)
  end

  def teardown
    @root_context.dispose unless @root_context.disposed?
    remove_temp_dir(@ws_root) if @ws_root
  end

  def test_transient_error_classification_matches_real_world_failures
    res = Rubik::Orchestrator::Subagent::Resilience

    # Real-world user errors
    inferx_server_err = Rubik::LLM::ClientError.new(
      'HTTP Request failed with code 500: {"error":{"message":"failed to submit chat request: ' \
      'engine-core error: engine core reported fatal failure","type":"server_error","param":null,"code":"server_error"}}'
    )
    inferx_timeout = Rubik::LLM::ClientError.new(
      "Network error during stream from model.inferx.net: Net::ReadTimeout with #<TCPSocket:(closed)>"
    )
    read_timeout_err = Rubik::LLM::ClientError.new(
      "read timeout after 30s calling model.inferx.net (model/server still working? request not retried)"
    )

    assert res.transient_error?(inferx_server_err)
    assert res.transient_error?(inferx_timeout)
    assert res.transient_error?(read_timeout_err)

    # Standard networking exceptions
    assert res.transient_error?(Net::ReadTimeout.new("read timeout"))
    assert res.transient_error?(Net::OpenTimeout.new("open timeout"))
    assert res.transient_error?(SocketError.new("getaddrinfo failed"))
    assert res.transient_error?(Errno::ECONNRESET.new("Connection reset by peer"))
    assert res.transient_error?(Errno::ECONNREFUSED.new("Connection refused"))
    assert res.transient_error?(Errno::ECONNABORTED.new("Connection aborted"))
    assert res.transient_error?(Errno::ENETUNREACH.new("Network is unreachable"))
    assert res.transient_error?(Errno::EHOSTUNREACH.new("No route to host"))
    assert res.transient_error?(Errno::ETIMEDOUT.new("Connection timed out"))
    assert res.transient_error?(EOFError.new("end of file reached"))
    assert res.transient_error?(Rubik::LLM::RateLimitError.new("HTTP 429 rate limited"))

    # Non-transient errors must NOT be classified as transient
    refute res.transient_error?(ArgumentError.new("invalid argument"))
    refute res.transient_error?(NoMethodError.new("undefined method foo"))
    refute res.transient_error?(Rubik::LLM::ClientError.new("HTTP 401 Unauthorized: Invalid API key"))
    refute res.transient_error?(Rubik::LLM::ClientError.new("HTTP 400 Bad Request: Invalid JSON payload"))
  end

  # The subagent plane delegates class-shape matching to the shared LLM
  # predicate (llm/transient.rb). The predicate must stay a SUPERSET of the
  # client's rescue list — every error the client retries must also be
  # transient here, or a network flap the client survives would fail the
  # whole subagent step.
  def test_shared_transient_predicate_covers_the_client_retry_list
    Rubik::LLM::HTTPClient::RETRYABLE_ERRORS.each do |klass|
      assert Rubik::LLM.transient_error?(klass.new("probe")),
             "#{klass} must stay transient in the shared predicate (the client retries it)"
    end

    # Retry-policy differences stay deliberate: the client refuses to retry
    # a mid-body read timeout, the subagent plane treats it as transient.
    assert Rubik::LLM.transient_error?(Net::ReadTimeout.new("read timeout"))
    assert Rubik::LLM.transient_error?(Net::WriteTimeout.new("write timeout"))

    refute Rubik::LLM.transient_error?(ArgumentError.new("invalid argument"))
    refute Rubik::LLM.transient_error?(Rubik::LLM::ClientError.new("HTTP 401 Unauthorized: Invalid API key"))
  end

  # Issue #799: the typed ClientError#transient? flag is authoritative for
  # the subagent plane (parity with goal_session.rb's consumption of the
  # same flag), the "not transient" veto stays ABOVE the flag, and the
  # widened message arms stay free of the "512 tokens" false positive (#681).
  def test_typed_transient_flag_overrides_message_wording
    res = Rubik::Orchestrator::Subagent::Resilience

    issue_probe = ["HTTP 502 Bad Gateway", "Service Unavailable",
                   "upstream connect error or disconnect/reset before headers",
                   "overloaded_error", "rate limit exceeded", "Request timed out"]
    issue_probe.each do |msg|
      err = Rubik::LLM::ClientError.new(msg, transient: true)
      assert res.transient_error?(err),
             "a typed-transient error must classify transient regardless of wording: #{msg.inspect}"
    end

    # Permanent-by-flag stays permanent: no message arm matches, flag false.
    refute res.transient_error?(Rubik::LLM::ClientError.new("HTTP 401 Unauthorized: Invalid API key", transient: false))
    refute res.transient_error?(Rubik::LLM::ClientError.new("quota exceeded for project", transient: false))

    # The veto outranks the typed flag (an error that SAYS it is not
    # transient is not retried into a loop).
    refute res.transient_error?(Rubik::LLM::ClientError.new("exit code 502 not transient", transient: true))
  end

  def test_widened_transient_arms_hit_untyped_wording_without_false_positives
    res = Rubik::Orchestrator::Subagent::Resilience

    ["Service Unavailable", "upstream connect error or disconnect/reset before headers",
     "overloaded_error", "provider throttled the request", "empty stream from provider",
     "502 Bad Gateway", "504 Gateway Timeout", "Internal Server Error"].each do |msg|
      assert res.transient_error?(Rubik::LLM::ClientError.new(msg)),
             "untyped transient wording must classify transient: #{msg.inspect}"
    end

    # The #681 false positives stay dead: a number in the 500s next to an
    # unrelated noun is not a status.
    ["512 tokens remaining", "line 550 exceeded", "claude-500-turbo model", "task 504 of 1000 completed"].each do |msg|
      refute res.transient_error?(Rubik::LLM::ClientError.new(msg)),
             "non-status 5xx-shaped text must stay permanent: #{msg.inspect}"
    end
  end

  def test_retry_transient_retries_and_succeeds
    res = Rubik::Orchestrator::Subagent::Resilience
    attempts = 0
    err = Rubik::LLM::ClientError.new("HTTP Request failed with code 502: Bad Gateway")

    result = res.retry_transient(max_retries: 3, backoff_base: 0.001) do
      attempts += 1
      raise err if attempts < 3

      "success"
    end

    assert_equal "success", result
    assert_equal 3, attempts
  end

  def test_retry_transient_releases_gate_during_backoff
    res = Rubik::Orchestrator::Subagent::Resilience
    gate = Rubik::Orchestrator::Subagent::ConcurrencyGate.new(1)
    attempts = 0
    gate_free_during_sleep = false
    err = Rubik::LLM::ClientError.new("HTTP Request failed with code 500: Server Error")

    on_retry = lambda do |_att, _max, _delay, _err|
      # In another thread, check if gate is available while sleeping
      t = Thread.new { gate.synchronize { gate_free_during_sleep = true } }
      t.join(0.05)
    end

    res.retry_transient(gate: gate, max_retries: 1, backoff_base: 0.02, on_retry: on_retry) do
      attempts += 1
      raise err if attempts == 1

      "gate_released_ok"
    end

    assert_equal 2, attempts
    assert gate_free_during_sleep, "ConcurrencyGate must be released during retry backoff"
  end

  def test_subagent_transparently_recovers_from_transient_500_error
    sup = Rubik::Orchestrator::Subagent::Supervisor.new(root_context: @root_context, config: @config, root_dir: @ws_root)
    flaky = FlakyProvider.new(
      errors_to_raise: [Rubik::LLM::ClientError.new("HTTP Request failed with code 500: engine-core error")],
      final_response: MockResponse.new("Done after glitch", [])
    )

    inst = sup.spawn(role: "worker", prompt: "do task", provider: flaky)
    sup.wait_for([inst.id], timeout: 5)

    assert_equal :completed, inst.state
    assert_equal 2, flaky.calls
    assert_equal "Done after glitch", inst.result
    sup.shutdown_all
  end

  def test_persistent_network_error_pauses_subagent_preserving_context_and_can_be_resumed
    event_bus = Rubik::EventBus.new
    paused_events = []
    event_bus.subscribe(:subagent_error_paused) { |payload| paused_events << payload }

    cfg = @config.dup
    cfg.set("subagents.error_wait_timeout", 10)
    sup = Rubik::Orchestrator::Subagent::Supervisor.new(
      root_context: @root_context, config: cfg, event_bus: event_bus,
      root_dir: @ws_root
    )
    persistent_err = Rubik::LLM::ClientError.new("HTTP Request failed with code 500: engine-core error")
    flaky = FlakyProvider.new(errors_to_raise: [persistent_err, persistent_err, persistent_err])

    inst = sup.spawn(role: "worker", prompt: "do task", provider: flaky)

    # Poll on the payload, not the state: pause_on_error! flips the state
    # BEFORE emitting the event, so a state-based poll can observe
    # :paused_error before the subscriber ran (suite flake, 2026-09-27).
    deadline = Time.now + 3
    sleep 0.05 while paused_events.empty? && Time.now < deadline

    assert_equal :paused_error, inst.state
    assert_equal 1, paused_events.size
    assert_equal inst.id, paused_events.first[:id]
    assert_includes inst.last_error, "HTTP Request failed with code 500"
    refute inst.context.disposed?, "Sub-context must NOT be disposed when paused on error"

    # Status shows guidance
    tool = Rubik::Tools::ManageSubagentsTool.new(supervisor: sup)
    status_json = JSON.parse(tool.execute(action: "status", conversation_id: inst.id))
    assert_equal "paused_error", status_json["state"]
    assert_includes status_json["guidance"], "Subagent paused on provider/network error"

    # Resume the subagent
    resume_res = tool.execute(action: "resume", conversation_id: inst.id)
    assert_includes resume_res, "successfully resumed"

    # Wait for completion
    sup.wait_for([inst.id], timeout: 3)
    assert_equal :completed, inst.state
    assert_equal "Success after recovery", inst.result
    sup.shutdown_all
  end

  # bug-llm-timeout-observability ①: the pause must be queryable in the
  # kernel ring as level=err subsystem=subagent — the two natural dmesg
  # filters — and manage_subagents list must flag the stalled instance.
  def test_error_pause_surfaces_in_dmesg_as_err_subagent_event_and_list_flags_it
    dmesg = Rubik::Kernel::Dmesg.new
    dispatcher = Rubik::Kernel::Dispatcher.new(dmesg: dmesg)
    event_bus = Rubik::EventBus.new(dispatcher: dispatcher)
    @config.set("subagents.error_wait_timeout", 30)
    sup = Rubik::Orchestrator::Subagent::Supervisor.new(
      root_context: @root_context, config: @config, event_bus: event_bus, root_dir: @ws_root
    )
    persistent_err = Rubik::LLM::ClientError.new("HTTP Request failed with code 500: engine-core error")
    flaky = FlakyProvider.new(errors_to_raise: [persistent_err, persistent_err, persistent_err])

    inst = sup.spawn(role: "worker", prompt: "do task", provider: flaky)
    # Poll on the dmesg record itself (not the state): the sibling test's
    # 2026-09-27 lesson — state flips BEFORE the emit leaves the worker, so a
    # state-based poll can observe :paused_error with the event still in
    # flight. emit drains synchronously, so once the record exists it stays.
    stalls = []
    deadline = Time.now + 5
    while stalls.empty? && Time.now < deadline
      event_bus.drain!
      stalls = dmesg.tail(50, level: :err, subsystem: :subagent)
                    .select { |r| r.message == "event:subagent_error_paused" && r.data[:id] == inst.id }
      sleep 0.05 unless stalls.any?
    end
    assert_equal :paused_error, inst.state
    refute stalls.empty?, "paused_error must be visible to dmesg(level: 'err', subsystem: 'subagent')"

    tool = Rubik::Tools::ManageSubagentsTool.new(supervisor: sup)
    listing = tool.execute(action: "list")
    assert_includes listing, "need attention"
    assert_includes listing, "PAUSED_ERROR"
    assert_includes listing, inst.id
    assert_includes listing, "engine-core error"
    assert_includes listing, "action: 'resume'"

    sup.shutdown_all
    dispatcher.stop
  end

  def test_notices_emit_is_the_single_severity_subsystem_door
    bus = Object.new
    calls = []
    bus.define_singleton_method(:emit) { |name, payload, **kw| calls << [name, payload, kw] }

    n = Rubik::Orchestrator::Subagent::Notices
    n.emit(bus, n::ERROR_PAUSED_EVENT, { id: "s1" })
    n.emit(bus, n::BUDGET_EXHAUSTED_EVENT, { id: "s2" })
    n.emit(bus, n::AUTO_APPLY_FAILED_EVENT, { id: "s3" })
    n.emit(bus, n::COMPLETED_EVENT, { id: "s4" })
    n.emit(nil, n::COMPLETED_EVENT, { id: "s5" })

    assert_equal 4, calls.size
    assert_equal :err, calls[0][2][:level]
    assert_equal Rubik::Orchestrator::Subagent::Notices::SUBSYSTEM, calls[0][2][:subsystem]
    assert_equal :warn, calls[1][2][:level]
    assert_equal :warn, calls[2][2][:level]
    assert_equal :info, calls[3][2][:level]
  end

  def test_resume_all_resumes_multiple_paused_subagents
    cfg = @config.dup
    cfg.set("subagents.error_wait_timeout", 10)
    sup = Rubik::Orchestrator::Subagent::Supervisor.new(root_context: @root_context, config: cfg, root_dir: @ws_root)
    persistent_err = Rubik::LLM::ClientError.new("Net::ReadTimeout with #<TCPSocket:(closed)>")

    flaky1 = FlakyProvider.new(errors_to_raise: [persistent_err, persistent_err, persistent_err])
    flaky2 = FlakyProvider.new(errors_to_raise: [persistent_err, persistent_err, persistent_err])

    inst1 = sup.spawn(role: "sub1", prompt: "task 1", provider: flaky1)
    inst2 = sup.spawn(role: "sub2", prompt: "task 2", provider: flaky2)

    sleep 0.05 while inst1.state == :running || inst2.state == :running

    assert_equal :paused_error, inst1.state
    assert_equal :paused_error, inst2.state

    tool = Rubik::Tools::ManageSubagentsTool.new(supervisor: sup)
    resume_res = tool.execute(action: "resume")
    assert_includes resume_res, "Resumed subagent(s): #{inst1.id}, #{inst2.id}"

    sup.wait_for([inst1.id, inst2.id], timeout: 3)
    assert_equal :completed, inst1.state
    assert_equal :completed, inst2.state
    sup.shutdown_all
  end

  def test_non_transient_error_fails_immediately_without_pause
    sup = Rubik::Orchestrator::Subagent::Supervisor.new(root_context: @root_context, config: @config, root_dir: @ws_root)
    fatal_err = Rubik::LLM::ClientError.new("HTTP 401 Unauthorized: Invalid API key")
    fatal_provider = FlakyProvider.new(errors_to_raise: [fatal_err])

    inst = sup.spawn(role: "fatal_worker", prompt: "do task", provider: fatal_provider)
    sup.wait_for([inst.id], timeout: 2)

    assert_equal :failed, inst.state
    assert_includes inst.last_error, "HTTP 401 Unauthorized"
    sup.shutdown_all
  end

  def test_paused_error_transitions_to_failed_when_timeout_expires
    @config.set("subagents.error_wait_timeout", 0.05)
    sup = Rubik::Orchestrator::Subagent::Supervisor.new(root_context: @root_context, config: @config, root_dir: @ws_root)
    persistent_err = Rubik::LLM::ClientError.new("HTTP Request failed with code 503: Service Unavailable")
    flaky = FlakyProvider.new(errors_to_raise: [persistent_err, persistent_err, persistent_err])

    inst = sup.spawn(role: "worker", prompt: "task", provider: flaky)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5.0
    sleep 0.01 until inst.state == :failed || Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline

    assert_equal :failed, inst.state
    assert_includes inst.to_h[:state_note], "Subagent halted after"
    assert_nil inst.result, "result is terminal-only: the halt narrates through state_note"
  ensure
    sup&.shutdown_all
  end

  # Issue #800: auto_resume_after defaults to 0 — today's explicit-only
  # resume contract, and no reaper thread at all.
  def test_auto_resume_defaults_off_and_arms_no_reaper
    sup = Rubik::Orchestrator::Subagent::Supervisor.new(root_context: @root_context, config: @config, root_dir: @ws_root)
    assert_nil sup.auto_resume_thread, "auto_resume_after defaults to 0: no reaper thread is armed"
    assert_empty sup.auto_resume_sweep, "the sweep stays inert while disabled"
  ensure
    sup&.shutdown_all
  end

  # Issue #800: a parked unit is rescued by the supervisor's auto-resume
  # reaper instead of expiring to :failed on the bare error_wait_timeout
  # sleep. The park deadline extends while a sweep grant is pending, so the
  # expiry path never races the sweep.
  def test_auto_resume_reaper_rescues_parked_unit_before_expiry
    cfg = @config.dup
    cfg.set("subagents.error_wait_timeout", 0.3)
    cfg.set("subagents.auto_resume_after", 0.1)
    cfg.set("subagents.max_auto_resumes", 3)
    sup = Rubik::Orchestrator::Subagent::Supervisor.new(root_context: @root_context, config: cfg, root_dir: @ws_root)
    persistent_err = Rubik::LLM::ClientError.new("HTTP Request failed with code 500: engine-core error")
    # Three errors per park: the step's internal retryTransient (limit 2 from
    # setup) must exhaust BEFORE the park happens, twice.
    flaky = FlakyProvider.new(errors_to_raise: [persistent_err] * 6)

    inst = sup.spawn(role: "worker", prompt: "task", provider: flaky)
    refute_nil sup.auto_resume_thread, "an enabled config arms the reaper thread"

    deadline = Time.now + 15
    sleep 0.05 while !inst.settled? && Time.now < deadline

    assert_equal :completed, inst.state, "each park is rescued by the sweep before its expiry deadline"
    assert_equal 2, inst.auto_resumes, "the reaper — not an operator — resumed the parked unit"
    assert_equal "Success after recovery", inst.result

    reaper = sup.auto_resume_thread
    sup.shutdown_all
    refute reaper.alive?, "shutdown_all stops the reaper thread"
  end

  # Issue #800 dispatch pin: a parked unit still owes a result, so the
  # dispatched-work view keeps counting it while the goal-completion guard
  # (GoalWait#pending?) reads dispatched_count.
  def test_dispatched_count_counts_error_parked_units
    cfg = @config.dup
    cfg.set("subagents.error_wait_timeout", 30)
    sup = Rubik::Orchestrator::Subagent::Supervisor.new(root_context: @root_context, config: cfg, root_dir: @ws_root)
    persistent_err = Rubik::LLM::ClientError.new("HTTP Request failed with code 500: engine-core error")
    flaky = FlakyProvider.new(errors_to_raise: [persistent_err, persistent_err, persistent_err])

    inst = sup.spawn(role: "worker", prompt: "task", provider: flaky)
    deadline = Time.now + 5
    sleep 0.05 while inst.state == :running && Time.now < deadline

    assert_equal :paused_error, inst.state
    assert_equal 1, sup.dispatched_count, "a parked unit is dispatched work"
  ensure
    sup&.shutdown_all
  end
end
