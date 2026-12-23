# frozen_string_literal: true

require_relative "../test_helper"
require_relative "../../lib/rubik/tools/builtins/subagent"
require_relative "../../lib/rubik/tools/builtins/define_subagent"

# Unit pins for the subagent tool surface: the shared SubagentToolHelpers
# resolution chain and the error paths of Invoke/Manage/DefineSubagentTool.
# Happy-path orchestration (spawn formatting, wait/status rendering,
# extend/resume/redeploy/reap/kill, archetype inference) is pinned with a
# REAL supervisor in test_subagent_orchestration.rb, test_subagent_resilience.rb,
# test_subagent_narration.rb, test_session_review_bugfixes.rb and
# test_subagent_reuse_and_reap.rb — this file deliberately does not restate
# those; it covers the branches those suites never execute (missing
# supervisor, empty specs, spawn failure, missing params, empty list,
# attention states, status id guards).
class TestSubagentTools < Minitest::Test
  class DummyTypeRegistry
    attr_reader :defined_types

    def initialize
      @defined_types = []
    end

    def define_custom(name:, description:, system_prompt:, requires: [], grants: Rubik::Orchestrator::Subagent::ProfileContract::UNSET,
                      enable_write_tools: nil, enable_subagent_tools: nil, **_rest)
      profile = Rubik::Orchestrator::Subagent::ProfileContract.validate(
        name: name, description: description, system_prompt: system_prompt, requires: requires, grants: grants,
        enable_write_tools: enable_write_tools, enable_subagent_tools: enable_subagent_tools
      )
      write_enabled = profile.grants.include?("write")
      spawn_enabled = profile.grants.include?("subagent_spawn")
      type_def = Struct.new(:name, :description, :system_prompt, :requires, :grants,
                            :enable_write_tools, :enable_subagent_tools).new(
                              profile.name, profile.description, profile.system_prompt, profile.requires, profile.grants,
                              write_enabled, spawn_enabled
                            )
      @defined_types << type_def
      type_def
    end
  end

  class DummySubagentInstance
    attr_accessor :id, :role, :type_name, :type, :state, :max_steps, :current_step, :uptime, :history, :last_error, :transcript, :root_dir

    def initialize(id: "subagent-1", role: "Researcher", type_name: "research", state: :completed, max_steps: 10, current_step: 3, uptime: 1.5, root_dir: "/tmp/fake_ws")
      @id = id
      @role = role
      @type_name = type_name
      @type = type_name
      @state = state
      @max_steps = max_steps
      @current_step = current_step
      @uptime = uptime
      @history = ["msg1", "msg2"]
      @last_error = nil
      @transcript = "rubik://storage/test/transcripts/subagent-1.jsonl"
      @root_dir = root_dir
    end

    def running?
      @state == :running
    end

    def transcript_ref
      "rubik://subagent/#{@id}/transcript"
    end

    def to_h
      {
        id: @id,
        role: @role,
        type: @type_name,
        state: @state,
        max_steps: @max_steps,
        current_step: @current_step,
        uptime: @uptime
      }
    end
  end

  class DummySupervisor
    attr_accessor :default_max_steps, :spawn_batch_result, :instances, :wait_for_result,
                  :extend_budget_result, :resume_result, :resume_all_result,
                  :redeploy_result, :reap_result, :kill_result, :kill_all_result, :root_dir
    attr_reader :type_registry, :spawned_specs, :killed_ids, :provider_status, :wait_timeouts

    def initialize(root_dir: "/tmp/fake_ws")
      @default_max_steps = 15
      @provider_status = { capacity: 2, active: 1, available: 1 }
      @type_registry = DummyTypeRegistry.new
      @spawned_specs = []
      @spawn_batch_result = nil
      @instances = {}
      @wait_for_result = []
      @wait_timeouts = []
      @extend_budget_result = true
      @resume_result = true
      @resume_all_result = { resumed: ["subagent-1"], expired: [] }
      @redeploy_result = nil
      @reap_result = ["subagent-1"]
      @kill_result = true
      @killed_ids = []
      @kill_all_result = true
      @root_dir = root_dir
    end

    def spawn_batch(specs, owner: nil)
      @last_owner = owner
      @spawned_specs << specs
      return @spawn_batch_result if @spawn_batch_result

      specs.map.with_index do |s, i|
        inst = DummySubagentInstance.new(
          id: "subagent-#{i + 1}",
          role: s[:role] || "Worker",
          type_name: s[:type_name] || "research",
          state: :running,
          root_dir: @root_dir
        )
        [:launched, inst]
      end
    end

    def list
      @instances.values
    end

    def get(id)
      @instances[id]
    end

    def wait_for(_ids, timeout: 5)
      @wait_timeouts << timeout
      @wait_for_result
    end

    def extend_budget(id, steps)
      inst = get(id)
      inst.max_steps += steps if inst && @extend_budget_result
      @extend_budget_result
    end

    def resume(id, additional_steps: nil) # rubocop:disable Lint/UnusedMethodArgument
      inst = get(id)
      inst.state = :running if inst && @resume_result
      @resume_result
    end

    def resume_all
      @resume_all_result
    end

    def redeploy(id, prompt:, max_steps: nil) # rubocop:disable Lint/UnusedMethodArgument
      raise StandardError, "Subagent not found" if @redeploy_result.is_a?(StandardError)

      inst = get(id) || DummySubagentInstance.new(id: id, state: :running, root_dir: @root_dir)
      inst.state = :running
      inst.max_steps = max_steps || inst.max_steps
      inst
    end

    def reap_finished!(force: false) # rubocop:disable Lint/UnusedMethodArgument
      @reap_result
    end

    def kill(id, cascade: true) # rubocop:disable Lint/UnusedMethodArgument
      @killed_ids << id
      @kill_result
    end

    def kill_all
      @kill_all_result
    end
  end

  class DummyContext
    def initialize(coeffects = {})
      @coeffects = coeffects
    end

    def get(key)
      @coeffects[key]
    end

    def respond_to?(msg, include_all = false) # rubocop:disable Style/OptionalBooleanParameter
      msg == :get || super
    end
  end

  class DummyToolWithHelpers
    include Rubik::Tools::SubagentToolHelpers
  end

  # =========================================================================
  # 1. SubagentToolHelpers
  # =========================================================================

  def test_resolve_supervisor_prefers_the_direct_argument_over_the_context
    direct = DummySupervisor.new(root_dir: "/tmp/fake_ws")
    contextual = DummySupervisor.new(root_dir: "/tmp/ctx_ws")
    ctx = DummyContext.new(Rubik::Coeffects::SUBAGENT_SUPERVISOR => contextual)
    helper = DummyToolWithHelpers.new

    assert_equal direct, helper.resolve_supervisor(direct, ctx)
  end

  def test_resolve_supervisor_from_runtime_context_coeffect
    sup = DummySupervisor.new(root_dir: "/tmp/fake_ws")
    ctx = DummyContext.new(Rubik::Coeffects::SUBAGENT_SUPERVISOR => sup)
    helper = DummyToolWithHelpers.new

    assert_equal sup, helper.resolve_supervisor(nil, ctx)
  end

  def test_resolve_supervisor_returns_nil_when_unresolvable
    helper = DummyToolWithHelpers.new

    assert_nil helper.resolve_supervisor(nil, nil)
    assert_nil helper.resolve_supervisor(nil, Object.new), "objects without #get are not a coeffect context"
  end

  # =========================================================================
  # 2. InvokeSubagentTool
  # =========================================================================

  def test_invoke_subagent_missing_supervisor
    tool = Rubik::Tools::InvokeSubagentTool.new
    res = tool.execute(role: "Researcher", prompt: "Investigate bug")

    assert res.error?
    assert_includes res.to_s, "SubagentSupervisor is not available"
  end

  def test_invoke_subagent_missing_specs
    sup = DummySupervisor.new(root_dir: "/tmp/fake_ws")
    tool = Rubik::Tools::InvokeSubagentTool.new(supervisor: sup)

    res = tool.execute({})
    assert res.error?
    assert_includes res.to_s, "No valid subagents specified"

    res_empty_arr = tool.execute(subagents: [])
    assert res_empty_arr.error?, "an explicit empty array is the same contract violation"
  end

  def test_invoke_subagent_handles_spawn_error
    sup = DummySupervisor.new(root_dir: "/tmp/fake_ws")
    def sup.spawn_batch(_specs, **_kwargs)
      raise StandardError, "Max concurrency limit reached"
    end

    tool = Rubik::Tools::InvokeSubagentTool.new(supervisor: sup)
    res = tool.execute(role: "Tester", prompt: "Run tests")

    assert res.error?
    assert_includes res.to_s, "Failed to invoke subagent(s): Max concurrency limit reached"
  end

  # Issue #812: the batch and single shapes are disjoint. A blended call used
  # to drop the outer keys silently — the item's missing role crashed with
  # "Subagent role cannot be empty", and an outer type_name was discarded,
  # turning a write-capable coder request into a read-only research agent.
  def test_invoke_subagent_rejects_blended_batch_and_single_shapes
    sup = DummySupervisor.new(root_dir: "/tmp/fake_ws")
    tool = Rubik::Tools::InvokeSubagentTool.new(supervisor: sup)

    res = tool.execute(role: "Retitle", prompt: "Retitle [HIGH] issues", type_name: "coder",
                       subagents: [{ prompt: "Retitle [HIGH] issues", max_steps: 12 }])
    assert res.error?, "role/prompt blended onto a batch call must be rejected"
    assert_includes res.to_s, "Ambiguous invoke_subagent call"

    # The quieter half: an outer type_name alone is dropped by the batch
    # branch — the write-capable tier must never silently downgrade.
    res_tier = tool.execute(type_name: "coder", subagents: [{ role: "Fixer", prompt: "Fix the parser" }])
    assert res_tier.error?
    assert_includes res_tier.to_s, "Ambiguous invoke_subagent call"
  end

  def test_invoke_subagent_names_the_offending_batch_index
    sup = DummySupervisor.new(root_dir: "/tmp/fake_ws")
    tool = Rubik::Tools::InvokeSubagentTool.new(supervisor: sup)

    res_role = tool.execute(subagents: [{ role: "Worker", prompt: "Do it" }, { prompt: "No role here" }])
    assert res_role.error?
    assert_includes res_role.to_s, "subagents[1].role"

    res_prompt = tool.execute(subagents: [{ role: "Worker", prompt: "   " }])
    assert res_prompt.error?
    assert_includes res_prompt.to_s, "subagents[0].prompt"

    res_non_hash = tool.execute(subagents: ["retitle everything"])
    assert res_non_hash.error?
    assert_includes res_non_hash.to_s, "subagents[0] must be an object"
  end

  # Valid input keeps its contract: batch -> Array of specs, single -> one
  # spec, nothing -> [] (the tool turns that into "No valid subagents").
  def test_invoke_subagent_valid_shapes_unchanged_by_contract_guard
    tool = Rubik::Tools::InvokeSubagentTool.new(supervisor: DummySupervisor.new(root_dir: "/tmp/fake_ws"))

    specs = tool.send(:extract_subagent_specs, subagents: [{ role: "Worker", prompt: "Fix it", type_name: "coder" }])
    assert_instance_of Array, specs
    assert_equal "coder", specs.first[:type_name]

    assert_empty tool.send(:extract_subagent_specs, {})
    assert_empty tool.send(:extract_subagent_specs, subagents: [])
  end

  # =========================================================================
  # 3. ManageSubagentsTool
  # =========================================================================

  def test_manage_subagents_missing_supervisor
    tool = Rubik::Tools::ManageSubagentsTool.new
    res = tool.execute(action: "list")

    assert res.error?
    assert_includes res.to_s, "SubagentSupervisor is not available"
  end

  def test_manage_subagents_list_empty
    sup = DummySupervisor.new(root_dir: "/tmp/fake_ws")
    tool = Rubik::Tools::ManageSubagentsTool.new(supervisor: sup)

    res = tool.execute(action: "list")
    assert_equal "No active or tracked subagents.", res.to_s
  end

  def test_manage_subagents_list_with_attention_states
    sup = DummySupervisor.new(root_dir: "/tmp/fake_ws")
    inst1 = DummySubagentInstance.new(id: "subagent-1", role: "Worker", state: :completed, root_dir: "/tmp/fake_ws")
    inst2 = DummySubagentInstance.new(id: "subagent-2", role: "Stalled", state: :budget_exhausted, root_dir: "/tmp/fake_ws")
    inst2.last_error = "Budget exceeded max limit"

    sup.instances = { "subagent-1" => inst1, "subagent-2" => inst2 }
    tool = Rubik::Tools::ManageSubagentsTool.new(supervisor: sup)

    res = tool.execute(action: "list")
    assert_includes res.to_s, "1 subagent(s) need attention:"
    assert_includes res.to_s, "[subagent-2] 'Stalled' — BUDGET_EXHAUSTED"
  end

  def test_manage_subagents_list_reports_provider_gate_occupancy
    sup = DummySupervisor.new(root_dir: "/tmp/fake_ws")
    inst = DummySubagentInstance.new(id: "subagent-1", state: :running, root_dir: "/tmp/fake_ws")
    sup.instances = { "subagent-1" => inst }

    res = Rubik::Tools::ManageSubagentsTool.new(supervisor: sup).execute(action: "list")
    assert_includes res.to_s, "Provider gate: 1/2 active, 1 available"
    assert_includes res.to_s, "1 instance(s) tracked"
  end

  def test_manage_subagents_list_surfaces_redeploy_for_finished_instances
    sup = DummySupervisor.new(root_dir: "/tmp/fake_ws")
    inst = DummySubagentInstance.new(id: "subagent-1", state: :completed, root_dir: "/tmp/fake_ws")
    def inst.redeployable? = true
    sup.instances = { "subagent-1" => inst }

    res = Rubik::Tools::ManageSubagentsTool.new(supervisor: sup).execute(action: "list")
    assert_includes res.to_s, "redeploy"
    assert_includes res.to_s, "context preserved"
  end

  def test_manage_subagents_status_includes_provider_gate
    sup = DummySupervisor.new(root_dir: "/tmp/fake_ws")
    inst = DummySubagentInstance.new(id: "subagent-1", state: :running, root_dir: "/tmp/fake_ws")
    sup.instances = { "subagent-1" => inst }

    tool = Rubik::Tools::ManageSubagentsTool.new(supervisor: sup)
    res = tool.execute(action: "status", conversation_id: "subagent-1")
    data = JSON.parse(res.to_s)
    assert_equal({ "capacity" => 2, "active" => 1, "available" => 1 }, data["provider_gate"])
  end

  def test_manage_subagents_wait_clamps_timeout_to_maximum
    sup = DummySupervisor.new(root_dir: "/tmp/fake_ws")
    tool = Rubik::Tools::ManageSubagentsTool.new(supervisor: sup)

    tool.execute(action: "wait", timeout: 2_000_000)

    assert_equal [Rubik::Orchestrator::Subagent::Notices::MAX_WAIT_TIMEOUT], sup.wait_timeouts,
                 "model-supplied wait timeouts must not reach the supervisor unbounded"
  end

  def test_manage_subagents_kill_all_reports_success_even_on_falsy_kill_all
    # kill_all's success message must not depend on the truthiness of the
    # supervisor's return value (it flows through a ConditionVariable today).
    sup = DummySupervisor.new(root_dir: "/tmp/fake_ws")
    sup.kill_all_result = nil

    res = Rubik::Tools::ManageSubagentsTool.new(supervisor: sup).execute(action: "kill_all")
    assert_includes res.to_s, "All active subagents have been terminated."
  end

  def test_manage_subagents_status_clamps_timeout_to_maximum
    sup = DummySupervisor.new(root_dir: "/tmp/fake_ws")
    inst = DummySubagentInstance.new(id: "subagent-1", state: :running, root_dir: "/tmp/fake_ws")
    sup.instances = { "subagent-1" => inst }
    tool = Rubik::Tools::ManageSubagentsTool.new(supervisor: sup)

    tool.execute(action: "status", conversation_id: "subagent-1", timeout: 3600)

    assert_equal [Rubik::Orchestrator::Subagent::Notices::MAX_WAIT_TIMEOUT], sup.wait_timeouts
  end

  def test_invoke_subagent_reports_an_inferred_type_tier
    sup = DummySupervisor.new(root_dir: "/tmp/fake_ws")
    tool = Rubik::Tools::InvokeSubagentTool.new(supervisor: sup)

    inferred = tool.execute(role: "Researcher", prompt: "Explore the project tree")
    assert_includes inferred.to_s, "Type tier inferred"
    assert_includes inferred.to_s, "research×1"

    explicit = tool.execute(role: "Fixer", prompt: "Fix the bug", type_name: "coder")
    refute_includes explicit.to_s, "Type tier inferred"
  end

  def test_manage_subagents_status_requires_a_known_id
    sup = DummySupervisor.new(root_dir: "/tmp/fake_ws")
    tool = Rubik::Tools::ManageSubagentsTool.new(supervisor: sup)

    res_err = tool.execute(action: "status")
    assert res_err.error?
    assert_includes res_err.to_s, "Missing required parameter 'conversation_id'"

    res_not_found = tool.execute(action: "status", conversation_id: "subagent-99")
    assert res_not_found.error?
    assert_includes res_not_found.to_s, "Subagent 'subagent-99' not found"
  end

  def test_manage_subagents_extend_budget_when_limit_reached
    sup = DummySupervisor.new(root_dir: "/tmp/fake_ws")
    inst = DummySubagentInstance.new(id: "subagent-1", role: "Worker", state: :budget_exhausted, root_dir: "/tmp/fake_ws")
    def inst.max_total_steps = 100
    inst.max_steps = 100
    sup.instances = { "subagent-1" => inst }
    def sup.extend_budget(_id, _steps) = false

    tool = Rubik::Tools::ManageSubagentsTool.new(supervisor: sup)
    res = tool.execute(action: "extend_budget", conversation_id: "subagent-1", steps: 20)
    assert res.error?
    assert_includes res.to_s, "reached its lifetime step limit (100)"
  end

  def test_manage_subagents_risk_is_execute_and_allowed_for_maestro
    decl = Rubik::Tools::ManageSubagentsTool::DECLARATION
    assert_equal :execute, decl.risk
    assert_equal false, decl.maestro_blocked
  end

  # =========================================================================
  # 4. DefineSubagentTool
  # =========================================================================

  def test_define_subagent_missing_supervisor
    tool = Rubik::Tools::DefineSubagentTool.new
    res = tool.execute(name: "custom", description: "desc", system_prompt: "prompt")

    assert res.error?
    assert_includes res.to_s, "SubagentSupervisor is not available"
  end

  def test_define_subagent_missing_required_params
    sup = DummySupervisor.new(root_dir: "/tmp/fake_ws")
    tool = Rubik::Tools::DefineSubagentTool.new(supervisor: sup)

    res = tool.execute(name: "custom", description: "")
    assert res.error?
    payload = JSON.parse(res.to_s)
    assert_equal "invalid_subagent_profile", payload.fetch("error")
    assert_includes payload.fetch("errors").map { |item| item.fetch("code") }, "required"
  end

  # =========================================================================
  # 5. Provider gate snapshot
  # =========================================================================

  def test_provider_gate_status_is_one_consistent_snapshot
    gate = Rubik::Orchestrator::Subagent::ConcurrencyGate.new(3)

    assert_equal({ capacity: 3, active: 0, available: 3 }, gate.status)
    gate.synchronize do
      assert_equal({ capacity: 3, active: 1, available: 2 }, gate.status)
    end
    assert_equal({ capacity: 3, active: 0, available: 3 }, gate.status)
  end

  # =========================================================================
  # 6. Schema vocabulary pins (issue #869)
  # =========================================================================

  # The model enum is the model-facing contract; MODEL_ROLE_ALIASES is the
  # runtime truth. Pin the DERIVATION (not the literal values) so a future
  # tier added to the vocabulary flows into the schema automatically and a
  # hand-written enum can never lag the supervisor again.
  def test_invoke_subagent_model_enum_is_derived_from_the_supervisor_tier_vocabulary
    props = Rubik::Tools::InvokeSubagentTool
            .params_schema_for(Rubik::Orchestrator::Subagent::Budget::DEFAULT_MAX_STEPS)
            .dig(:properties, :subagents, :items, :properties)

    assert_equal ["inherit", *Rubik::Orchestrator::Subagent::Supervisor::MODEL_ROLE_ALIASES.keys],
                 props[:model][:enum],
                 "invoke_subagent model enum must come from the supervisor tier vocabulary"
    assert_same Rubik::Orchestrator::Subagent::ModelTiers::ROLE_ALIASES,
                Rubik::Orchestrator::Subagent::Supervisor::MODEL_ROLE_ALIASES,
                "Supervisor::MODEL_ROLE_ALIASES must alias the ModelTiers leaf object, not copy it"
  end
end
