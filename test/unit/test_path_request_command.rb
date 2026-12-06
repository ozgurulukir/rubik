# frozen_string_literal: true

require_relative "../test_helper"

# Issue #806: the agent-visible path surface.
#
# - `!request-dir` (audience :both) is published in the agent command XML;
#   executed with ctx.agent_caller it FILES a structured operator-approval
#   request (session PathRequestLog) and mutates NOTHING — no manager root
#   set, no config, no sandbox. Least-privilege default scope is :ro.
# - `!requests` (human-only audience default) lists the pending requests so
#   the operator can act with `!allow-dir`.
# - Defense in depth: the operator-only grant commands (`!allow-dir`,
#   `!workspace`) refuse to mutate anything when the caller is the agent —
#   the request verb is the only agent-visible door.
class TestPathRequestCommand < Minitest::Test
  def setup
    @tmp = Dir.mktmpdir("rubik_pathreq_test")
    @out = StringIO.new
    @cfg = Rubik::Config.new(root_dir: @tmp, home_dir: File.join(@tmp, "home"))
    @shell = Rubik::REPL::Shell.new(config: @cfg, output: @out, root_dir: @tmp)
  end

  def teardown
    FileUtils.remove_entry(@tmp) if @tmp && File.directory?(@tmp)
  rescue StandardError
    nil
  end

  # Everything a path grant could possibly touch, snapshotted for the
  # zero-mutation assertions.
  def grant_state
    bm = @shell.buffer_manager
    [bm.additional_roots.dup, bm.rw_roots.dup, bm.allowed_external_dirs.dup, bm.rw_allowed_dirs.dup,
     @cfg.fetch("workspace.additional_roots"), @cfg.fetch("workspace.allowed_external_dirs"),
     @cfg.fetch("workspace.rw_allowed_dirs"), @cfg.fetch("security.command_allowlist")]
  end

  def as_agent
    @shell.agent_caller = true
    yield
  ensure
    @shell.agent_caller = false
  end

  def test_agent_command_xml_publishes_request_dir_but_not_the_grant_commands
    xml = Rubik::Prompt::ContextBuilder.build_agent_commands_xml(@shell.commands)
    assert_includes xml, "!request-dir"
    refute_includes xml, "!allow-dir", "the write-grant valve must stay human-only"
    refute_includes xml, "!requests", "the operator queue must stay human-only"
  end

  def test_agent_request_dir_files_a_request_and_grants_nothing
    registry = Rubik::Tools::Registry.new
    registry.register(Rubik::Tools::ExecReplCommandTool.new(@shell))
    before = grant_state

    result = registry.get("exec_repl_command").execute("command" => "!request-dir #{@tmp}/scratch --rw")

    assert_includes result, "Request filed"
    assert_includes result, "NO new access"
    assert_includes result, "Continue your task"

    entries = @shell.pending_path_requests.entries
    assert_equal 1, entries.size
    entry = entries.first
    assert_equal File.expand_path("#{@tmp}/scratch"), entry.path
    assert_equal "rw", entry.scope
    assert_equal "agent", entry.requested_by
    assert_equal "pending", entry.status

    assert_equal before, grant_state, "filing a request must not touch manager root sets or config"
  end

  def test_agent_request_dir_defaults_to_read_only_scope
    as_agent { @shell.execute_input("!request-dir #{@tmp}/docs") }

    entry = @shell.pending_path_requests.entries.first
    assert_equal "ro", entry.scope
  end

  def test_agent_request_dir_without_path_prints_usage_and_files_nothing
    as_agent { @shell.execute_input("!request-dir") }

    assert_includes @out.string, "Usage: !request-dir"
    assert @shell.pending_path_requests.empty?
  end

  def test_human_request_dir_files_nothing_and_hints_at_the_grant_command
    @shell.execute_input("!request-dir #{@tmp}/scratch --rw")

    assert_includes @out.string, "Operator hint"
    assert_includes @out.string, "!allow-dir"
    assert @shell.pending_path_requests.empty?, "a human invocation is a grant, not a request"
  end

  def test_requests_lists_pending_requests_with_the_grant_hint
    as_agent { @shell.execute_input("!request-dir #{@tmp}/rq-a") }
    @out.reopen

    @shell.execute_input("!requests")

    assert_includes @out.string, "Pending Path Access Requests"
    assert_includes @out.string, "#{@tmp}/rq-a"
    assert_includes @out.string, "scope: ro"
    assert_includes @out.string, "requested by agent"
    assert_includes @out.string, "!allow-dir"
  end

  def test_requests_empty_queue_is_honest
    @shell.execute_input("!requests")
    assert_includes @out.string, "(No pending path access requests)"
  end

  def test_agent_caller_allow_dir_rw_makes_no_mutation
    before = grant_state

    as_agent { @shell.execute_input("!allow-dir #{@tmp}/evil --rw") }

    assert_includes @out.string, "Security Error"
    assert_equal before, grant_state, "the issue's AC: agent_caller must not widen any root set"
    assert @shell.pending_path_requests.empty?, "the grant command must not file a request either"
  end

  def test_agent_caller_workspace_add_rw_makes_no_mutation
    before = grant_state

    as_agent { @shell.execute_input("!workspace add #{@tmp}/evil --rw") }

    assert_includes @out.string, "Security Error"
    assert_equal before, grant_state
  end

  def test_agent_caller_allow_dir_remove_makes_no_mutation
    # A real operator grant first (human path), then an agent must not
    # retract it.
    @shell.execute_input("!allow-dir #{@tmp}/ops-granted --ro")
    before = grant_state
    @out.reopen

    as_agent { @shell.execute_input("!allow-dir remove #{@tmp}/ops-granted") }

    assert_includes @out.string, "Security Error"
    assert_equal before, grant_state
  end

  # Issue #806 review: the command-allowlist surface is as sensitive as the
  # path grants — an agent must never admit (or retract) its own executable
  # prefixes, and unlike path grants there is no request door for it.
  def test_agent_caller_allow_cmd_add_makes_no_mutation
    before = grant_state

    as_agent { @shell.execute_input(%(!allow-cmd add "evil-binary --flag")) }

    assert_includes @out.string, "Security Error"
    assert_includes @out.string, "command allowlist changes are operator-only"
    assert_equal before, grant_state, "agent_caller must not widen the command allowlist"
    assert @shell.pending_path_requests.empty?, "the allowlist veto must not file a path request either"
  end

  def test_agent_caller_allow_cmd_remove_makes_no_mutation
    @shell.execute_input(%(!allow-cmd add "operator-owned-tool" --project))
    before = grant_state
    @out.reopen

    as_agent { @shell.execute_input(%(!allow-cmd remove "operator-owned-tool")) }

    assert_includes @out.string, "Security Error"
    assert_equal before, grant_state, "agent_caller must not retract an operator allowlist entry"
    assert_includes @cfg.fetch("security.command_allowlist"), "operator-owned-tool"
  end

  def test_human_allow_cmd_still_works
    @shell.execute_input(%(!allow-cmd add "human-tool --status" --project))

    assert_includes @cfg.fetch("security.command_allowlist"), "human-tool --status"
  end

  def test_human_allow_dir_grant_still_works
    @shell.execute_input("!allow-dir #{@tmp}/human-granted --ro")
    assert_includes @out.string, "[Rubik::Allow] Added allowed external directory"
    assert_includes @shell.buffer_manager.allowed_external_dirs, File.expand_path("#{@tmp}/human-granted")
  end
end
