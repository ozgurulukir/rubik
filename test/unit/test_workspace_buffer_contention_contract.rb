# frozen_string_literal: true

require_relative "../test_helper"
require_relative "../../lib/rubik/tools/builtins/subagent"

# Regression guard for a real orchestration failure: the maestro spawned three
# `coder` subagents concurrently believing each had a private buffer. The
# archetype XML advertised `default_workspace="branch"` (a per-archetype
# hardcode in ContextBuilder) while the spawn path resolved `inherit`, so all
# three shared the root's mutable buffer and one agent's apply flushed the
# others' staged work to disk.
#
# Two things are pinned here, because either alone would have prevented it:
#   1. the rendered default equals the spawn path's real resolution — one
#      constant (WorkspaceMode::DEFAULT) feeds both, so they cannot drift;
#   2. the teaching surface names buffer contention as a second rationale for
#      `depends_on`, and states that SS does NOT serialize buffer access.
#      That subtlety is the clause most likely to be silently lost in a future
#      edit, so it gets its own positive assertions.
class TestWorkspaceBufferContentionContract < Minitest::Test
  WS = Rubik::Orchestrator::Subagent::WorkspaceMode

  def test_single_source_of_truth_for_workspace_default
    assert_equal "inherit", WS::DEFAULT,
                 "spawn-path default changed: update the doctrine/schema teaching in the same commit"
    assert_includes WS::VALID, WS::DEFAULT
  end

  def test_render_and_spawn_agree_on_the_default
    registry = Rubik::Orchestrator::Subagent::TypeRegistry.new
    xml = Rubik::Prompt::ContextBuilder.build_subagents_xml(registry)

    # Every archetype advertises the same default the spawn path resolves, so
    # an omitted `workspace` can never surprise the model.
    rendered = xml.scan(/default_workspace="([^"]*)"/).flatten.uniq
    assert_equal [WS::DEFAULT], rendered,
                 "archetype XML must advertise the real spawn default, got #{rendered.inspect}"

    # The coder archetype specifically: the documented case that was a lie.
    assert_includes xml, %(name="coder" tools="read_write_test" default_workspace="#{WS::DEFAULT}")
  end

  def test_every_spawn_path_resolves_the_shared_default
    # Path 1: args normalizer (spec_normalizer.rb) — the model-facing shape.
    normalizer = Class.new { include Rubik::Orchestrator::Subagent::SpecNormalizer }.new
    specs = normalizer.send(:extract_subagent_specs, { "role" => "coder", "prompt" => "do the thing" })
    assert_equal WS::DEFAULT, specs.first[:workspace],
                 "an omitted workspace must resolve to the documented shared default"

    # Path 2: the transactional spawn validator (spawn_transaction.rb) — the
    # one that actually decides which buffer a live subagent gets. `nil` is the
    # omitted case; an explicit unknown value must still be rejected.
    spawner = Class.new { include Rubik::Orchestrator::Subagent::SpawnSupervisor }.new
    assert_equal WS::DEFAULT, spawner.send(:normalize_workspace!, nil)
    assert_raises(ArgumentError) { spawner.send(:normalize_workspace!, "bogus") }

    # Path 3: queued/deferred specs (dependency.rb) — the path the maestro hit
    # when it staged three coders concurrently. It composes with the spawn
    # validator (normalize_workspace!), so the double includes both.
    deferrer = Class.new do
      include Rubik::Orchestrator::Subagent::DependencySupervisor
      include Rubik::Orchestrator::Subagent::SpawnSupervisor
    end.new
    spec = deferrer.send(:normalize_batch_spec, { role: "coder", prompt: "do the thing" }, 1)
    assert_equal WS::DEFAULT, spec.workspace
  end

  def test_doctrine_teaches_shared_buffer_hazard
    bullets = Rubik::Prompt::Doctrine.orchestration_guidance_bullets.join("\n")

    assert_includes bullets, "SAME mutable buffer",
                    "workspace bullet must say inheritors share ONE mutable buffer"
    assert_includes bullets, "can flush another's staged (unfinished) files to disk",
                    "workspace bullet must name the concrete hazard: an apply flushes a peer's staged work"
    refute_includes bullets, "merged atomically",
                    "the branch merge is conflict-aware, never atomic — do not re-introduce the false claim"
    assert_includes bullets, "conflicting paths are reported",
                    "workspace bullet must teach conflict-aware merge (conflicts reported, not overwritten)"
  end

  def test_doctrine_teaches_depends_on_as_buffer_serializer
    bullets = Rubik::Prompt::Doctrine.orchestration_guidance_bullets.join("\n")

    assert_includes bullets, "independent FILE SURFACES do not imply independent BUFFERS",
                    "the underlying principle must be stated verbatim"
    assert_includes bullets, "depends_on is ALSO the buffer-contention tool",
                    "depends_on must be taught as contention avoidance, not only scheduling"
  end

  def test_doctrine_states_ss_does_not_serialize_buffer_access
    bullets = Rubik::Prompt::Doctrine.orchestration_guidance_bullets.join("\n")

    assert_includes bullets, "SS does NOT protect",
                    "must warn that SS leaves both agents live on one buffer"
    assert_includes bullets, "SS orders launch, FS orders completion",
                    "must state the mechanism: SS orders launch, FS orders completion"
  end

  def test_tool_schema_teaches_the_same_hazard
    props = Rubik::Tools::InvokeSubagentTool
            .params_schema_for(Rubik::Orchestrator::Subagent::Budget::DEFAULT_MAX_STEPS)
            .dig(:properties, :subagents, :items, :properties)
    workspace = props[:workspace][:description]
    depends_on = props[:depends_on][:description]

    assert_includes workspace, "SAME mutable buffer"
    assert_includes workspace, "staged files"
    assert_includes workspace, "conflict-aware"
    assert_equal WS::VALID, props[:workspace][:enum],
                 "schema enum must come from the same vocabulary the spawn path validates"

    assert_includes depends_on, "serializes buffer access"
    assert_includes depends_on, "SS does NOT"
  end
end
