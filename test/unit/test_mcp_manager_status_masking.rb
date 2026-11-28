# frozen_string_literal: true

require_relative "../test_helper"

# Issue #676: !mcp status must not echo credential-shaped arguments passed to
# an MCP server (they land in the transcript as well as the terminal).
class TestMcpManagerStatusMasking < Minitest::Test
  def manager_with(args)
    manager = Rubik::MCP::Manager.new
    manager.instance_variable_set(:@servers, { "srv" => { "command" => "npx", "args" => args } })
    manager.instance_variable_set(:@statuses, { "srv" => :active })
    manager
  end

  def test_status_masks_space_separated_token_value
    manager = manager_with(["-y", "@some/mcp", "--token", "DUMMY-SECRET-VALUE"])

    command = manager.server_status("srv")[:command]

    refute_includes command, "DUMMY-SECRET-VALUE"
    assert_includes command, Rubik::Security::Redactor::MASK_STRING
    assert_includes command, "@some/mcp"
  end

  def test_status_masks_equals_form_api_key
    manager = manager_with(["--api-key=DUMMY-KEY-VALUE", "--transport", "stdio"])

    command = manager.server_status("srv")[:command]

    refute_includes command, "DUMMY-KEY-VALUE"
    assert_includes command, Rubik::Security::Redactor::MASK_STRING
    assert_includes command, "--transport stdio"
  end

  def test_status_keeps_non_credential_arguments
    manager = manager_with(["--log-level", "debug", "serve"])

    assert_equal "npx --log-level debug serve", manager.server_status("srv")[:command]
  end
end
