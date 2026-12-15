# frozen_string_literal: true

require_relative "../test_helper"
require "stringio"
require "tmpdir"
require "fileutils"

class TestConfigAgentSecurity < Minitest::Test
  def setup
    @temp_root = Dir.mktmpdir("rubik-sec-root-")
    @temp_home = Dir.mktmpdir("rubik-sec-home-")
  end

  def teardown
    FileUtils.remove_entry_secure(@temp_root) if @temp_root && File.directory?(@temp_root)
    FileUtils.remove_entry_secure(@temp_home) if @temp_home && File.directory?(@temp_home)
  end

  def test_agent_caller_blocked_from_operator_only_configuration_keys
    cfg = Rubik::Config.new(root_dir: @temp_root, home_dir: @temp_home)
    out = StringIO.new
    shell = Rubik::REPL::Shell.new(config: cfg, output: out, root_dir: @temp_root)

    cmd_handler = shell.commands["config"][:handler]

    # Create an agent context (agent_caller: true)
    shell.agent_caller = true
    agent_ctx = Rubik::REPL::CommandContext.new(shell)

    blocked_keys = [
      "security.command_allowlist",
      "sandbox.enabled",
      "subagents.max_concurrency",
      "plugins.load",
      "lsp.servers.ruby.command",
      "workspace.allow_external_writes",
      "workspace.allow_temp_dir",
      "workspace.scratch_dir",
      "workspace.additional_roots",
      "workspace.allowed_external_dirs",
      "workspace.rw_allowed_dirs",
      "tools.circuit_breaker.threshold"
    ]

    blocked_keys.each do |key|
      out.reopen
      cmd_handler.call(["set", key, "exploit_value"], agent_ctx)
      assert_includes out.string, "Security Error", "Expected '#{key}' to be blocked for agent callers"
      assert_includes out.string, "operator-only"
    end
  end

  def test_agent_caller_allowed_to_modify_safe_session_keys
    cfg = Rubik::Config.new(root_dir: @temp_root, home_dir: @temp_home)
    out = StringIO.new
    shell = Rubik::REPL::Shell.new(config: cfg, output: out, root_dir: @temp_root)

    cmd_handler = shell.commands["config"][:handler]
    shell.agent_caller = true
    agent_ctx = Rubik::REPL::CommandContext.new(shell)

    out.reopen
    cmd_handler.call(["set", "ui.verbosity", "verbose"], agent_ctx)
    refute_includes out.string, "Security Error"
    assert_includes out.string, "Config 'ui.verbosity' updated to 'verbose'"
    assert_equal "verbose", cfg.fetch("ui.verbosity")
  end

  def test_human_operator_can_modify_all_configuration_keys
    cfg = Rubik::Config.new(root_dir: @temp_root, home_dir: @temp_home)
    out = StringIO.new
    shell = Rubik::REPL::Shell.new(config: cfg, output: out, root_dir: @temp_root)

    cmd_handler = shell.commands["config"][:handler]
    # Human operator context (agent_caller: false)
    shell.agent_caller = false
    human_ctx = Rubik::REPL::CommandContext.new(shell)

    out.reopen
    cmd_handler.call(["set", "workspace.allow_external_writes", "true"], human_ctx)
    refute_includes out.string, "Security Error"
    assert_includes out.string, "Config 'workspace.allow_external_writes' updated to 'true'"
    assert_equal true, cfg.fetch("workspace.allow_external_writes")
  end

  def test_agent_cannot_reset_operator_only_subtree_via_ancestor_write
    cfg = Rubik::Config.new(root_dir: @temp_root, home_dir: @temp_home)
    cfg.set("buffer.model_can_apply", false)
    cfg.set("tools.call_timeout", 30)
    out = StringIO.new
    shell = Rubik::REPL::Shell.new(config: cfg, output: out, root_dir: @temp_root)
    cmd_handler = shell.commands["config"][:handler]
    shell.agent_caller = true
    agent_ctx = Rubik::REPL::CommandContext.new(shell)

    out.reopen
    cmd_handler.call(["set", "buffer", "5"], agent_ctx)
    assert_includes out.string, "Security Error", "an ancestor of buffer.model_can_apply must be refused (issue #759)"
    assert_equal false, cfg.fetch("buffer.model_can_apply"),
                 "the protected leaf must keep its restrictive value"

    out.reopen
    cmd_handler.call(["set", "tools", "{}"], agent_ctx)
    assert_includes out.string, "Security Error"
    assert_equal 30, cfg.fetch("tools.call_timeout")
    assert_equal false, cfg.fetch("tools.circuit_breaker.enabled")
  end

  def test_agent_ancestor_gate_covers_bare_roots_of_protected_prefixes
    cfg = Rubik::Config.new(root_dir: @temp_root, home_dir: @temp_home)
    out = StringIO.new
    shell = Rubik::REPL::Shell.new(config: cfg, output: out, root_dir: @temp_root)
    cmd_handler = shell.commands["config"][:handler]
    shell.agent_caller = true
    agent_ctx = Rubik::REPL::CommandContext.new(shell)

    ["buffer", "tools", "llm", "storage", "skills", "workspace", "project"].each do |root_key|
      out.reopen
      cmd_handler.call(["set", root_key, "1"], agent_ctx)
      assert_includes out.string, "Security Error", "bare root '#{root_key}' must be refused for agents"
    end
  end

  def test_agent_can_still_write_leaf_keys_under_protected_roots
    cfg = Rubik::Config.new(root_dir: @temp_root, home_dir: @temp_home)
    out = StringIO.new
    shell = Rubik::REPL::Shell.new(config: cfg, output: out, root_dir: @temp_root)
    cmd_handler = shell.commands["config"][:handler]
    shell.agent_caller = true
    agent_ctx = Rubik::REPL::CommandContext.new(shell)

    out.reopen
    cmd_handler.call(["set", "buffer.prompt_indicator", "false"], agent_ctx)
    assert_includes out.string, "updated to 'false'"
    assert_equal false, cfg.fetch("buffer.prompt_indicator")
  end

  def test_config_get_parent_never_prints_nested_secrets
    cfg = Rubik::Config.new(root_dir: @temp_root, home_dir: @temp_home)
    cfg.set("providers", { "foo" => { "api_key" => "FAKESECRET1", "endpoint" => "https://x" } })
    cfg.set("llm.headers", { "Authorization" => "Bearer FAKESECRET2" })
    out = StringIO.new
    shell = Rubik::REPL::Shell.new(config: cfg, output: out, root_dir: @temp_root)
    cmd_handler = shell.commands["config"][:handler]
    shell.agent_caller = true
    agent_ctx = Rubik::REPL::CommandContext.new(shell)

    out.reopen
    cmd_handler.call(["get", "providers"], agent_ctx)
    assert_includes out.string, Rubik::Security::Redactor::MASK_STRING
    assert_includes out.string, "https://x", "non-secret fields stay visible"
    refute_includes out.string, "FAKESECRET1", "api_key must never render through a parent get (issue #759)"

    out.reopen
    cmd_handler.call(["get", "llm"], agent_ctx)
    refute_includes out.string, "FAKESECRET2", "credential-shaped header values must never render"
    assert_includes out.string, Rubik::Security::Redactor::MASK_STRING

    out.reopen
    cmd_handler.call(["get", "."], agent_ctx)
    refute_includes out.string, "FAKESECRET", "a dot key must not dump the merged config"
    assert_includes out.string, "not set or empty"
  end

  def test_config_set_echo_never_prints_a_credential_shaped_payload
    cfg = Rubik::Config.new(root_dir: @temp_root, home_dir: @temp_home)
    out = StringIO.new
    shell = Rubik::REPL::Shell.new(config: cfg, output: out, root_dir: @temp_root)
    cmd_handler = shell.commands["config"][:handler]
    shell.agent_caller = false
    human_ctx = Rubik::REPL::CommandContext.new(shell)

    out.reopen
    cmd_handler.call(
      ["set", "providers.openai", '{"api_key":"FAKESECRET3","endpoint":"https://x"}'], human_ctx
    )

    refute_includes out.string, "FAKESECRET3", "the set echo must not print a credential-shaped value"
    assert_includes out.string, Rubik::Security::Redactor::MASK_STRING
    assert_includes out.string, "https://x", "non-secret fields stay visible"
  end

  def test_rejected_agent_write_leaves_persisted_saves_working
    cfg = Rubik::Config.new(root_dir: @temp_root, home_dir: @temp_home)
    out = StringIO.new
    shell = Rubik::REPL::Shell.new(config: cfg, output: out, root_dir: @temp_root)
    cmd_handler = shell.commands["config"][:handler]
    shell.agent_caller = true
    agent_ctx = Rubik::REPL::CommandContext.new(shell)

    cmd_handler.call(["set", "buffer", "5"], agent_ctx)
    cmd_handler.call(["set", ". ", "x"], agent_ctx)

    shell.agent_caller = false
    out.reopen
    cmd_handler.call(["set", "ui.color", "never", "--global"], agent_ctx)
    assert_includes out.string, "updated to 'never'"
    reloaded = Rubik::Config.new(root_dir: @temp_root, home_dir: @temp_home)
    assert_equal "never", reloaded.fetch("ui.color"),
                 "the corrupted keys must not have poisoned later persisted saves"
  end

  def test_human_section_scalar_write_is_rejected_by_the_schema
    cfg = Rubik::Config.new(root_dir: @temp_root, home_dir: @temp_home)
    out = StringIO.new
    shell = Rubik::REPL::Shell.new(config: cfg, output: out, root_dir: @temp_root)
    cmd_handler = shell.commands["config"][:handler]
    shell.agent_caller = false
    human_ctx = Rubik::REPL::CommandContext.new(shell)

    out.reopen
    cmd_handler.call(["set", "buffer", "5"], human_ctx)
    assert_includes out.string, "Error:", "a Hash section must stay a Hash (issue #759)"
    assert_includes out.string, "configuration section"
    assert_equal true, cfg.fetch("buffer.model_can_apply")
  end
end
