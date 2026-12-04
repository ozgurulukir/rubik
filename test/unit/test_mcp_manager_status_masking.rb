# frozen_string_literal: true

require_relative "../test_helper"

# Issue #676: !mcp status must not echo credential-shaped arguments passed to
# an MCP server (they land in the transcript as well as the terminal).
# Issue #747: the same holds for credentials passed as `Key: value` headers or
# inline JSON arguments, and credential flags match by exact name only.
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

  def test_status_masks_additional_credential_flags_and_short_flags
    args = ["-y", "@some/mcp", "--client-secret", "DUMMY-CLIENT-SECRET",
            "--auth-token", "DUMMY-AUTH-TOKEN", "-k", "DUMMY-SHORT-KEY"]
    manager = manager_with(args)

    command = manager.server_status("srv")[:command]

    ["DUMMY-CLIENT-SECRET", "DUMMY-AUTH-TOKEN", "DUMMY-SHORT-KEY"].each do |secret|
      refute_includes command, secret
    end
    assert_includes command, "@some/mcp"
  end

  def test_status_masks_consecutive_credential_flags
    manager = manager_with(["--token", "--secret", "DUMMY-SECOND-VALUE"])

    refute_includes manager.server_status("srv")[:command], "DUMMY-SECOND-VALUE"
  end

  def test_status_keeps_non_credential_arguments
    manager = manager_with(["--log-level", "debug", "serve"])

    assert_equal "npx --log-level debug serve", manager.server_status("srv")[:command]
  end

  def test_status_masks_bearer_token_header_argument
    manager = manager_with(["--header", "Authorization: Bearer ghp_#{'a' * 36}"])

    command = manager.server_status("srv")[:command]

    refute_includes command, "ghp_#{'a' * 36}"
    assert_includes command, Rubik::Security::Redactor::MASK_STRING
    assert_includes command, "--header"
  end

  def test_status_masks_bearer_token_header_and_keeps_trailing_argument
    manager = manager_with(["--header", "Authorization: Bearer ghp_#{'a' * 36}", "--verbose"])

    command = manager.server_status("srv")[:command]

    refute_includes command, "ghp_#{'a' * 36}"
    assert_includes command, Rubik::Security::Redactor::MASK_STRING
    assert_includes command, "--verbose", "an unrelated trailing argument must stay visible"
  end

  def test_status_masks_inline_json_credential_argument
    manager = manager_with(["--config", '{"api_key":"sk-abcdefghijklmnopqrstuvwx"}'])

    command = manager.server_status("srv")[:command]

    refute_includes command, "sk-abcdefghijklmnopqrstuvwx"
    assert_includes command, "{\"api_key\":\"#{Rubik::Security::Redactor::MASK_STRING}\"}"
  end

  def test_status_masks_inline_json_credential_and_keeps_trailing_argument
    manager = manager_with(["--config", '{"api_key":"sk-abcdefghijklmnopqrstuvwx"}', "--verbose"])

    command = manager.server_status("srv")[:command]

    refute_includes command, "sk-abcdefghijklmnopqrstuvwx"
    assert_includes command, "--verbose", "an unrelated trailing argument must stay visible"
  end

  def test_status_masks_colon_separated_password_argument
    manager = manager_with(["--password:FAKE-SECRET"])

    command = manager.server_status("srv")[:command]

    refute_includes command, "FAKE-SECRET"
    assert_includes command, "--password:#{Rubik::Security::Redactor::MASK_STRING}"
  end

  def test_status_masks_colon_separated_password_and_keeps_trailing_argument
    manager = manager_with(["--password:FAKE-SECRET", "--verbose"])

    command = manager.server_status("srv")[:command]

    refute_includes command, "FAKE-SECRET"
    assert_includes command, "--verbose", "an unrelated trailing argument must stay visible"
  end

  def test_status_matches_credential_flags_by_exact_name_only
    manager = manager_with(["--secret-file", "/x", "--password", "FAKE-SECOND"])

    command = manager.server_status("srv")[:command]

    assert_includes command, "--secret-file /x", "a flag whose name merely contains a vocabulary word is not a credential flag"
    refute_includes command, "FAKE-SECOND"
  end
end
