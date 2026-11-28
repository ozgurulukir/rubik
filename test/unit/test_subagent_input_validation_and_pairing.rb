# frozen_string_literal: true

require_relative "../test_helper"
require "timeout"

# Input-boundary and pairing regressions (#681): invalid spawn inputs fail
# fast, transient classification stays narrow, and a grant-bearing steering
# message cannot lose an ask_question answer.
class TestSubagentInputValidationAndPairing < Minitest::Test
  def setup
    @ws_root = mint_test_root
    @root_context = Rubik::Runtime::Context.new
    @bus = Rubik::EventBus.new
    @supervisors = []
  end

  def teardown
    @supervisors.each(&:shutdown_all)
    @root_context.dispose unless @root_context.disposed?
    remove_temp_dir(@ws_root) if @ws_root
  end

  def new_supervisor
    sup = Rubik::Orchestrator::Subagent::Supervisor.new(
      root_context: @root_context, event_bus: @bus, root_dir: @ws_root, provider: done_provider
    )
    @supervisors << sup
    sup
  end

  def done_provider(content = "All done")
    resp = Struct.new(:content, :tool_calls).new(content, [])
    provider = Object.new
    provider.define_singleton_method(:complete) { |_hist, _opts = {}| resp }
    provider
  end

  def test_invalid_max_steps_is_rejected_by_the_tool
    sup = new_supervisor
    tool = Rubik::Tools::InvokeSubagentTool.new(supervisor: sup)

    ["abc", "2.7", "-5x"].each do |raw|
      res = tool.execute(role: "Worker", prompt: "work", max_steps: raw)
      assert res.error?, "#{raw.inspect} must be refused, not silently truncated"
      assert_includes res.to_s, "max_steps must be an integer"
    end
    assert_empty sup.instances, "a bad budget must fail before any worker is reserved"
  end

  def test_non_positive_max_steps_clamps_to_one_step
    sup = new_supervisor

    [0, -5, "0", "-5"].each do |raw|
      inst = sup.spawn(role: "Worker", prompt: "work", max_steps: raw)
      assert_equal 1, inst.max_steps, "#{raw.inspect} must clamp to a usable step"
      wait_until { inst.terminal_and_settled? }
    end
  end

  def test_unknown_archetype_and_workspace_are_refused
    sup = new_supervisor
    tool = Rubik::Tools::InvokeSubagentTool.new(supervisor: sup)

    error = assert_raises(ArgumentError) { sup.spawn(role: "Worker", prompt: "work", type_name: "reserch") }
    assert_includes error.message, "Unknown subagent archetype"
    error = assert_raises(ArgumentError) { sup.spawn(role: "Worker", prompt: "work", workspace: "bogus") }
    assert_includes error.message, "workspace"

    res = tool.execute(role: "Worker", prompt: "work", type_name: "reserch")
    assert res.error?
    assert_includes res.to_s, "Unknown subagent archetype"
    assert_empty sup.instances
  end

  def test_transient_classification_ignores_unrelated_numbers_and_paths
    res = Rubik::Orchestrator::Subagent::Resilience
    permanent = [
      "max_tokens must be <= 512 for this model",
      "Error at line 550 of foo.rb",
      "exit code 502 not transient",
      "No such model: claude-500",
      "file /home/x/512/timeout.conf not found"
    ]
    permanent.each do |message|
      refute res.transient_error?(Rubik::LLM::ClientError.new(message)), "#{message} is permanent"
    end

    # The real transient shapes stay classified as transient.
    assert res.transient_error?(Rubik::LLM::ClientError.new("HTTP Request failed with code 502: Bad Gateway"))
    assert res.transient_error?(Rubik::LLM::ClientError.new("read timeout after 30s calling model"))
    assert res.transient_error?(Rubik::LLM::ClientError.new("Net::ReadTimeout with #<TCPSocket:(closed)>"))
  end

  def test_redeploy_starts_with_a_clean_grant_count
    sup = new_supervisor
    inst = sup.spawn(role: "Worker", prompt: "first task", max_steps: 2)
    wait_until { inst.terminal_and_settled? }

    inst.instance_variable_set(:@grants_received, 1)
    assert_equal 1, inst.to_h[:grants_received], "sanity: previous run consumed a grant"

    assert sup.redeploy(inst.id, prompt: "second task", max_steps: 2)
    assert_equal 0, inst.to_h[:grants_received], "a new lineage must not inherit the grant count"
  end

  def test_spawning_spec_reports_a_launching_outcome
    sup = new_supervisor
    spec = Rubik::Orchestrator::Subagent::DeferredSpec.new(
      id: "subagent-1", role: "Worker", prompt: "work", type_name: "research", deps: [], max_steps: 2
    )
    spec.mark_spawning!

    assert_equal [:launching, spec], sup.resolve_outcome(spec)
  end

  def test_steps_bearing_steer_does_not_break_question_answer_pairing
    inst = Rubik::Orchestrator::Subagent::Instance.new(
      id: "subagent-pair", parent_id: "agent-0", role: "Questioner", type_name: "research",
      prompt: "Work", context: @root_context, tool_registry: nil,
      max_steps: 10, root_dir: @ws_root, event_bus: @bus
    )
    inst.transition!(:running)

    answer = :unset
    thread = Thread.new { answer = inst.ask_init0("Which way?", options: ["A", "B"], timeout: 2) }
    wait_until { inst.state == :waiting_input }
    question_id = inst.pending_question_id

    inst.post_message("steer with steps", additional_steps: 5)
    assert_equal :waiting_input, inst.state, "a grant-bearing steer must not close the question window"
    assert_equal 15, inst.max_steps, "the grant itself still lands"

    inst.post_message("the real answer", in_reply_to: question_id)
    Timeout.timeout(3) { thread.join }
    assert_equal "the real answer", answer, "the answer still pairs after the state-changing steer"
  ensure
    inst&.cleanup
  end
end
