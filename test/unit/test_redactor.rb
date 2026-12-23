# frozen_string_literal: true

require_relative "../test_helper"
require "json"
require "timeout"
require_relative "../../lib/rubik/security/redactor"
require_relative "../../lib/rubik/security/guard"
require_relative "../../lib/rubik/ui/diff_viewer"

class TestRedactor < Minitest::Test
  def test_normalize_key_is_linear_on_long_uppercase_runs
    long_key = "A" * 20_000
    result = Timeout.timeout(2) { Rubik::Security::Redactor.normalize_key(long_key) }
    assert_equal long_key.downcase, result, "a long uppercase run has no camelCase boundary to split"
  end

  def test_redact_handles_long_adversarial_assignment_quickly
    payload = "key=#{'A' * 20_000}"
    result = Timeout.timeout(2) { Rubik::Security::Redactor.redact(payload) }
    assert_equal "key=#{Rubik::Security::Redactor::MASK_STRING}", result
  end

  def test_redacts_api_keys
    assert_equal "***MASKED***", Rubik::Security::Redactor.redact("sk-1234567890abcdef1234567890")
    assert_equal "***MASKED***", Rubik::Security::Redactor.redact("sk-ant-1234567890abcdef1234567890")
    assert_equal "***MASKED***", Rubik::Security::Redactor.redact("AKIA1234567890ABCDEF")
    assert_equal "***MASKED***", Rubik::Security::Redactor.redact("ghp_1234567890abcdefghijklmnopqrstuvwxyz")
    assert_equal "***MASKED***", Rubik::Security::Redactor.redact("github_pat_11AAAAAAA00000000000000_1234567890abcdefghijklmnopqrstuvwxyz")
    assert_equal "***MASKED***", Rubik::Security::Redactor.redact("AIzaSy0123456789abcdefghijklmnopqrstuvw")
  end

  def test_redacts_bearer_tokens
    assert_equal "***MASKED***", Rubik::Security::Redactor.redact("Bearer eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9")
    # Short prose is not masked
    assert_equal "the bearer of bad news", Rubik::Security::Redactor.redact("the bearer of bad news")
  end

  def test_redacts_private_keys
    pem = <<~KEY
      -----BEGIN RSA PRIVATE KEY-----
      MIIEowIBAAKCAQEA0Y123456789...
      -----END RSA PRIVATE KEY-----
    KEY
    assert_equal "***MASKED***\n", Rubik::Security::Redactor.redact(pem)
  end

  def test_redacts_bearer_token_exposed_by_preceding_replacement
    input = "ghp_#{'c' * 36}Bearer #{'f' * 30}sk-#{'a' * 25}"

    assert_equal "***MASKED******MASKED******MASKED***", Rubik::Security::Redactor.redact(input)
  end

  def test_redacts_basic_auth_urls
    url = "https://user:mysecretpassword@github.com/repo.git"
    assert_equal "https://user:***MASKED***@github.com/repo.git", Rubik::Security::Redactor.redact(url)
  end

  def test_redacts_assignments
    assert_equal "password=***MASKED***", Rubik::Security::Redactor.redact("password=super_secret")
    assert_equal "passwd: '***MASKED***'", Rubik::Security::Redactor.redact("passwd: 'super_secret'")
    assert_equal "api_key=\"***MASKED***\"", Rubik::Security::Redactor.redact("api_key=\"secret_key\"")
    assert_equal "secret=***MASKED***", Rubik::Security::Redactor.redact("secret=my_secret")
    assert_equal "token=***MASKED***", Rubik::Security::Redactor.redact("token=secret_token_val")
  end

  def test_does_not_mask_token_counts_or_integers
    assert_equal "max_tokens: 100", Rubik::Security::Redactor.redact("max_tokens: 100")
    assert_equal "token_count = 50", Rubik::Security::Redactor.redact("token_count = 50")
    assert_equal "token: 20", Rubik::Security::Redactor.redact("token: 20")
    assert_equal "tokens = 10", Rubik::Security::Redactor.redact("tokens = 10")
  end

  def test_redacts_provider_cli_credential_forms
    secret = "gsk_abc1234567890"
    assert_equal "!provider add p http://x --key=***MASKED***",
                 Rubik::Security::Redactor.redact("!provider add p http://x --key=#{secret}")
    assert_equal "!provider add p http://x --api-key=***MASKED***",
                 Rubik::Security::Redactor.redact("!provider add p http://x --api-key=#{secret}")
    assert_equal "!provider set p key ***MASKED***",
                 Rubik::Security::Redactor.redact("!provider set p key #{secret}")
  end

  def test_redacts_credential_flags_with_space_separated_values
    assert_equal "deploy --password ***MASKED***", Rubik::Security::Redactor.redact("deploy --password hunter2")
    assert_equal "--token ***MASKED***", Rubik::Security::Redactor.redact("--token gsk_abc1234567890")
    assert_equal "--api-key ***MASKED***", Rubik::Security::Redactor.redact("--api-key gsk_abc1234567890")
    assert_equal "--secret ***MASKED***", Rubik::Security::Redactor.redact("--secret hunter2")
  end

  def test_redacts_quoted_credential_flag_values_and_keeps_quotes
    assert_equal "deploy --password \"***MASKED***\"", Rubik::Security::Redactor.redact("deploy --password \"hunter 2\"")
    assert_equal "--secret '***MASKED***'", Rubik::Security::Redactor.redact("--secret 'hunter 2'")
  end

  def test_credential_flag_chain_masks_only_the_value_not_the_next_flag
    assert_equal "run --token --secret ***MASKED***", Rubik::Security::Redactor.redact("run --token --secret abc")
    assert_equal "run --password", Rubik::Security::Redactor.redact("run --password")
    assert_equal "run --passwordish thing", Rubik::Security::Redactor.redact("run --passwordish thing")
  end

  def test_redacts_dashed_token_key_forms
    assert_equal "access-token=***MASKED***", Rubik::Security::Redactor.redact("access-token=abc")
    assert_equal "PRIVATE-TOKEN: ***MASKED***", Rubik::Security::Redactor.redact("PRIVATE-TOKEN: abcdef123456")
    assert_equal "X-Gitlab-Token: ***MASKED***", Rubik::Security::Redactor.redact("X-Gitlab-Token: abcdef123456")
    assert_equal "token-value=***MASKED***", Rubik::Security::Redactor.redact("token-value=abc")
  end

  def test_redacts_authorization_token_apikey_and_oauth_schemes
    assert_equal "***MASKED***", Rubik::Security::Redactor.redact("Authorization: Token abcdef123456")
    assert_equal "***MASKED***", Rubik::Security::Redactor.redact("Authorization: APIKey abcdef123456")
    assert_equal "***MASKED***", Rubik::Security::Redactor.redact("Authorization: OAuth abcdef123456")
    assert_equal "***MASKED***", Rubik::Security::Redactor.redact('Authorization: Digest username="admin", response="deadbeef"')
  end

  def test_redacts_cookie_headers_with_credential_cookie_names
    assert_equal "Cookie: ***MASKED***", Rubik::Security::Redactor.redact("Cookie: access_token=abc; session=xyz")
    assert_equal "Cookie: ***MASKED***", Rubik::Security::Redactor.redact("Cookie: session=eyJhbGciOiJIUzI1NiJ9.sig")
    assert_equal "Cookie: ***MASKED***", Rubik::Security::Redactor.redact("Cookie: auth=abc; theme=dark")
    assert_equal "Cookie: theme=dark; ui=light", Rubik::Security::Redactor.redact("Cookie: theme=dark; ui=light")
  end

  def test_redacts_common_token_shapes
    assert_equal "x=***MASKED***", Rubik::Security::Redactor.redact("x=glpat-abcdefghijklmnopqrst")
    assert_equal "***MASKED***", Rubik::Security::Redactor.redact("hf_abcdefghijklmnopqrstuvwxyz12")
    assert_equal "***MASKED***", Rubik::Security::Redactor.redact("npm_abcdefghijklmnopqrstuvwxyz12")
    assert_equal "***MASKED***", Rubik::Security::Redactor.redact("ya29.abcdefghijklmnopqrst")
    assert_equal "redis://:***MASKED***@host", Rubik::Security::Redactor.redact("redis://:pw@host")
    assert_equal "https://***MASKED***",
                 Rubik::Security::Redactor.redact("https://hooks.slack.com/services/T0000000/B0000000/abcdefghijklmnop")
  end

  def test_redacted_json_line_still_parses
    redacted = Rubik::Security::Redactor.redact('{"apiKey":"abc123","x":1}')

    assert_equal '{"apiKey":"***MASKED***","x":1}', redacted
    parsed = JSON.parse(redacted)
    assert_equal "***MASKED***", parsed["apiKey"]
    assert_equal 1, parsed["x"]
  end

  def test_assignment_replacement_keeps_surrounding_quotes_balanced
    assert_equal "'password=***MASKED***'", Rubik::Security::Redactor.redact("'password=hunter2'")
    assert_equal '"password=***MASKED***"', Rubik::Security::Redactor.redact('"password=hunter2"')
  end

  def test_redacts_env_style_and_camelcase_assignments
    assert_equal "OPENAI_API_KEY=***MASKED*** MY_SECRET=***MASKED***",
                 Rubik::Security::Redactor.redact("OPENAI_API_KEY=sk-abcdefghijklmnopqrstuvwxyz1234 MY_SECRET=hunter2")
    assert_equal "apiKey=***MASKED*** accessToken=***MASKED***",
                 Rubik::Security::Redactor.redact("apiKey=abc123 accessToken=abc123")
  end

  def test_mask_value_normalizes_keys_and_anchors_counter_exclusion
    payload = {
      "apiKey" => "secret-one", "accessToken" => "secret-two",
      "auth_tokens" => "secret-three", "max_tokens" => 100, "tokens" => 10
    }
    masked = Rubik::Security::Redactor.mask_value(payload)
    assert_equal "***MASKED***", masked["apiKey"]
    assert_equal "***MASKED***", masked["accessToken"]
    assert_equal "***MASKED***", masked["auth_tokens"], "auth_tokens is a secret, not a counter"
    assert_equal 100, masked["max_tokens"]
    assert_equal 10, masked["tokens"]
  end

  def test_guard_mask_text_delegates_to_redactor
    guard = Rubik::Security::Guard.new(audit_log_path: nil)
    assert_equal "***MASKED***", guard.mask_text("sk-ant-1234567890abcdef1234567890")
    assert_equal "password=***MASKED***", guard.mask_text("password=foobar")
  end

  def test_diff_viewer_redaction
    mock_shell = Struct.new(:output, :input).new(StringIO.new, StringIO.new)
    theme = Rubik::UI::Theme.new(enabled: false)
    diff = "+password=super_secret_value\n"
    Rubik::UI::DiffViewer.render(mock_shell, theme, diff)
    assert_includes mock_shell.output.string, "+password=***MASKED***"
    refute_includes mock_shell.output.string, "super_secret_value"
  end

  def test_quick_check_regex_covers_all_secret_patterns
    sample_secrets = [
      "sk-1234567890abcdef1234567890",
      "sk-ant-1234567890abcdef1234567890",
      "AKIA1234567890ABCDEF",
      "ghp_1234567890abcdefghijklmnopqrstuvwxyz",
      "github_pat_11AAAAAAA00000000000000_1234567890abcdefghijklmnopqrstuvwxyz",
      "AIzaSy0123456789abcdefghijklmnopqrstuvw",
      "Bearer eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9",
      "-----BEGIN RSA PRIVATE KEY-----\nMIIEowIBAAKCAQEA0Y123456789...\n-----END RSA PRIVATE KEY-----",
      "https://user:mysecretpassword@github.com/repo.git",
      "password=super_secret",
      "passwd: 'super_secret'",
      "api_key=\"secret_key\"",
      "secret=my_secret",
      "token=secret_token_val",
      "--password hunter2",
      "access-token=abc",
      "Authorization: Token abcdef123456",
      "Authorization: Digest username=\"admin\"",
      "Cookie: session=abc123",
      "glpat-abcdefghijklmnopqrst",
      "hf_abcdefghijklmnopqrstuvwxyz12",
      "npm_abcdefghijklmnopqrstuvwxyz12",
      "ya29.abcdefghijklmnopqrst",
      "redis://:pw@host",
      "https://hooks.slack.com/services/T0000000/B0000000/abcdefghijklmnop"
    ]

    sample_secrets.each do |sec|
      assert_match Rubik::Security::Redactor::QUICK_CHECK_REGEX, sec, "QUICK_CHECK_REGEX must match #{sec.inspect}"
    end
  end

  def test_returns_duplicated_string_on_clean_input
    input = "A completely clean string with no secrets"
    result = Rubik::Security::Redactor.redact(input)
    assert_equal input, result
    refute_same input, result, "redact must return a duplicated string to prevent caller mutation bugs"
  end

  def test_redact_is_total_on_invalid_utf8
    input = "password=hunter2 \xFF raw tool output"
    refute_predicate input, :valid_encoding?
    result = Rubik::Security::Redactor.redact(input)
    assert_equal "password=***MASKED*** \uFFFD raw tool output", result
    assert_predicate result, :valid_encoding?
  end

  def test_redact_scrubs_clean_invalid_utf8_without_raising
    result = Rubik::Security::Redactor.redact("plain tool output \xFF tail")
    assert_equal "plain tool output \uFFFD tail", result
  end

  def test_redacts_secret_in_binary_string
    input = "password=hunter2 \xDE\xAD\xBE\xEF".b
    result = Rubik::Security::Redactor.redact(input)
    assert_equal "password=***MASKED*** \xDE\xAD\xBE\xEF".b, result
  end

  def test_redacts_bare_jwts
    jwt = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiIxMjM0NTY3ODkwIiwibmFtZSI6IkFsaWNlIn0.SflKxwRJSMeKKF2QT4fwpMeJf36POk6yJV_adQssw5c"
    assert_equal "***MASKED***", Rubik::Security::Redactor.redact(jwt)
    assert_equal "token=***MASKED***", Rubik::Security::Redactor.redact("token=#{jwt}")
    assert_match Rubik::Security::Redactor::QUICK_CHECK_REGEX, jwt
  end

  def test_redacts_unterminated_private_key_blocks
    truncated = "-----BEGIN OPENSSH PRIVATE KEY-----\nb3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAEbm9uZQ"
    assert_equal "***MASKED***", Rubik::Security::Redactor.redact(truncated)
    assert_equal "prefix\n***MASKED***", Rubik::Security::Redactor.redact("prefix\n#{truncated}")
  end

  def test_redacts_multiword_unquoted_colon_assignments_without_leaking_next_line
    assert_equal "password: ***MASKED***", Rubik::Security::Redactor.redact("password: my secret phrase")
    assert_equal "password: ***MASKED***\nusername: alice",
                 Rubik::Security::Redactor.redact("password: my secret phrase\nusername: alice")
    assert_equal "note: see password: ***MASKED***",
                 Rubik::Security::Redactor.redact("note: see password: my secret phrase")
    assert_equal "password:\nusername: alice",
                 Rubik::Security::Redactor.redact("password:\nusername: alice")
    assert_equal "passphrase: ***MASKED***",
                 Rubik::Security::Redactor.redact("passphrase: correct horse battery staple")
  end

  def test_redacts_url_passwords_containing_at_signs
    url = "postgres://user:p@ssw0rd@db.example.com:5432/app"
    assert_equal "postgres://user:***MASKED***@db.example.com:5432/app",
                 Rubik::Security::Redactor.redact(url)
    redis_url = "redis://:p@ss:1@cache.internal:6379/0"
    assert_equal "redis://:***MASKED***@cache.internal:6379/0",
                 Rubik::Security::Redactor.redact(redis_url)
    # Must not treat @ in URL path as a credential
    assert_equal "https://example.com:8080/users/@alice",
                 Rubik::Security::Redactor.redact("https://example.com:8080/users/@alice")
  end

  def test_redacts_extended_secret_words_without_false_positives
    assert_equal "passphrase: ***MASKED***", Rubik::Security::Redactor.redact("passphrase: hunter2secret")
    assert_equal "pass=***MASKED***", Rubik::Security::Redactor.redact("pass=hunter2")
    assert_equal "db_pass: ***MASKED***", Rubik::Security::Redactor.redact("db_pass: hunter2")
    assert_equal "pwd=***MASKED***", Rubik::Security::Redactor.redact("pwd=hunter2")
    assert_equal "mnemonic: ***MASKED***", Rubik::Security::Redactor.redact("mnemonic: alpha beta gamma")
    assert_equal "seed: ***MASKED***", Rubik::Security::Redactor.redact("seed: word1 word2 word3")

    assert_equal "bypass: true", Rubik::Security::Redactor.redact("bypass: true")
    assert_equal "passed: 12", Rubik::Security::Redactor.redact("passed: 12")
    assert_equal "passport=abc", Rubik::Security::Redactor.redact("passport=abc")
    assert_equal "author: ozgur", Rubik::Security::Redactor.redact("author: ozgur")
  end

  def test_redact_does_not_mutate_caller_binary_string
    input = "plain stdout \xDE\xAD".b
    result = Rubik::Security::Redactor.redact(input)
    assert_equal input, result
    refute_same input, result
  end
end
