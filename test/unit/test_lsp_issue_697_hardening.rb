# frozen_string_literal: true

require_relative "../test_helper"
require "stringio"

# Regressions for the LSP/prompt hardening in issue #697: a stalled header,
# stale diagnostics, unencoded URIs, credential leaks, npm-specifier probing,
# malformed command configs, pull/push merging and malformed payloads.
class TestLSPIssue697Hardening < Minitest::Test
  def setup
    @dir = Dir.mktmpdir("rubik_lsp_697")
  end

  def teardown
    remove_temp_dir(@dir)
  end

  def config_with(overrides = {})
    cfg = { "lsp.enabled" => true }.merge(overrides)
    def cfg.fetch(key, default = nil)
      self[key] || default
    end
    cfg
  end

  def publish(client, _path, uri, diagnostics, version = nil)
    params = { "uri" => uri, "diagnostics" => diagnostics }
    params["version"] = version unless version.nil?
    client.send(:handle_incoming_message, {
                  "jsonrpc" => "2.0", "method" => "textDocument/publishDiagnostics", "params" => params
                })
  end

  # --- 1. header deadline --------------------------------------------------

  def test_partial_header_line_stall_fails_reader_and_marks_crashed
    to_server_r, to_server_w = IO.pipe
    from_server_r, from_server_w = IO.pipe
    [to_server_r, to_server_w, from_server_r, from_server_w].each(&:binmode)
    transport = Rubik::LSP::Transport.new(root_dir: @dir, on_message: ->(_msg) {})
    transport.instance_variable_set(:@stdin, to_server_w)
    transport.instance_variable_set(:@stdout, from_server_r)
    transport.instance_variable_set(:@running, true)

    begin
      transport.stub(:header_read_timeout, 0.05) do
        transport.start_reader_thread
        from_server_w.write("Content-Length: 40\r\nContent-Ty")
        from_server_w.flush
        assert wait_until(2) { !transport.instance_variable_get(:@reader_alive) },
               "a partial header must not park the reader forever"
      end

      assert_match(/header read timed out/, transport.instance_variable_get(:@reader_failure))
      assert transport.crashed?
      refute transport.alive?
    ensure
      transport.shutdown
      [to_server_r, to_server_w, from_server_r, from_server_w].each do |io|
        io.close unless io.closed?
      rescue IOError
        nil
      end
    end
  end

  # --- 2. closed-document diagnostics --------------------------------------

  def test_publish_after_did_close_does_not_recreate_diagnostics
    client = Rubik::LSP::Client.new("ruby", root_dir: @dir, server_cmd: "typeprof")
    @client = client
    fake_running_client!
    path = File.join(@dir, "closed.rb")
    uri = Rubik::Platform.to_file_uri(path)
    File.write(path, "x = 1\n")

    assert client.did_open(path, "x = 1\n")
    publish(client, path, uri, [{ "severity" => 1, "message" => "real error" }], 1)
    assert_equal 1, client.diagnostics_for(path).size

    assert client.did_close(path)
    publish(client, path, uri, [{ "severity" => 1, "message" => "late error" }], 2)

    assert_empty client.diagnostics_for(path)
    assert_empty client.all_diagnostics
    refute_includes client.all_diagnostic_snapshots.keys, client.send(:normalized_document_path, path)
  end

  # --- 3. URI encoding -----------------------------------------------------

  def test_file_uri_percent_encodes_and_round_trips
    path = File.join(@dir, "My Project", "100% #plus+.rb")
    Dir.mkdir(File.dirname(path))
    File.write(path, "")

    uri = Rubik::Platform.to_file_uri(path)

    assert_includes uri, "My%20Project"
    assert_includes uri, "100%25"
    assert_includes uri, "%23plus%2B"
    assert_equal path, Rubik::Platform.from_file_uri(uri)
    assert URI.parse(uri).is_a?(URI::File)
  end

  # --- 4. spawn environment ------------------------------------------------

  def test_lsp_spawn_environment_drops_host_credentials
    transport = Rubik::LSP::Transport.new(root_dir: @dir, on_message: ->(_msg) {})
    previous = ENV.fetch("OPENAI_API_KEY", nil)
    ENV["OPENAI_API_KEY"] = "sk-secret"
    begin
      env = transport.sanitized_spawn_env
      assert_equal true, env.key?("OPENAI_API_KEY")
      assert_nil env["OPENAI_API_KEY"]
    ensure
      previous.nil? ? ENV.delete("OPENAI_API_KEY") : ENV["OPENAI_API_KEY"] = previous
    end
  end

  # --- 5. npm specifier probing --------------------------------------------

  def test_vue_probe_never_auto_spawns_repo_relative_npm_specifier
    refute_includes Rubik::Runtime::Discovery.lsp_candidates("vue"), "@vue/language-server --stdio"
    assert(Rubik::Runtime::Discovery.lsp_candidates("vue").none? { |c| c.include?("/") })

    stub_path = File.join(@dir, "@vue")
    FileUtils.mkdir_p(stub_path)
    stub = File.join(stub_path, "language-server")
    File.write(stub, "#!/bin/sh\nexit 0\n")
    File.chmod(0o755, stub)

    Rubik::Platform.stub(:which, nil) do
      assert_nil Rubik::Runtime::Discovery.probe_lsp("vue", root_dir: @dir)
    end
  end

  # --- 6. malformed command config -----------------------------------------

  def test_malformed_command_config_returns_diagnosis_instead_of_raising
    client = Rubik::LSP::Client.new("ruby", root_dir: @dir, server_cmd: '"unclosed')
    assert_equal '"unclosed', client.server_cmd
    refute_nil client.command_error
    refute client.available?

    bad_config = config_with("lsp.servers.ruby" => '"unclosed')
    provisioner = Rubik::LSP::ClientProvisioner.new(config: bad_config, root_dir: @dir)
    outcome = provisioner.provision("ruby")
    assert_instance_of Rubik::Runtime::ExecutionFailure, outcome[:diagnosis]
    assert_includes outcome[:diagnosis].stderr, "Invalid LSP server command"

    manager = Rubik::LSP::Manager.new(config: bad_config, root_dir: @dir)
    status = manager.status_summary[:servers]["ruby"]
    refute status[:available]
    assert_match(/unmatched|quote|Invalid/, status[:config_error].to_s)
  end

  def test_empty_string_command_argument_has_accurate_error_message
    error = assert_raises(ArgumentError) { Rubik::Runtime::ServerCommand.argv(["ruby", ""]) }
    assert_match(/empty strings/, error.message)
    refute_match(/cannot be nil/, error.message)
  end

  # --- 7. pull/push merge ---------------------------------------------------

  def test_empty_pull_does_not_erase_richer_push_for_same_version
    client = Rubik::LSP::Client.new("ruby", root_dir: @dir, server_cmd: "typeprof")
    @client = client
    fake_running_client!
    path = File.join(@dir, "doc.rb")
    File.write(path, "x = 1\n")
    uri = Rubik::Platform.to_file_uri(path)

    assert client.did_open(path, "x = 1\n")
    publish(client, path, uri, [{ "severity" => 1, "message" => "pushed error" }], 1)
    assert_equal "pushed error", client.diagnostics_for(path).first["message"]

    client.send(:apply_pull_diagnostics_result,
                client.send(:normalized_document_path, path), 1, { "items" => [] })

    assert_equal "pushed error", client.diagnostics_for(path).first["message"]
  end

  def test_related_document_report_uses_its_own_version
    client = Rubik::LSP::Client.new("ruby", root_dir: @dir, server_cmd: "typeprof")
    @client = client
    fake_running_client!
    path = File.join(@dir, "related.rb")
    File.write(path, "y = 2\n")
    assert client.did_open(path, "y = 2\n")
    version = client.instance_variable_get(:@document_store).version_for(client.send(:normalized_document_path, path))
    client.send(:normalized_document_path, path)

    stale = { Rubik::Platform.to_file_uri(path) => { "version" => version - 1, "items" => [{ "message" => "stale" }] } }
    client.send(:record_related_documents, stale)
    assert_empty client.diagnostics_for(path)

    fresh = { Rubik::Platform.to_file_uri(path) => { "version" => version, "items" => [{ "message" => "fresh" }] } }
    client.send(:record_related_documents, fresh)
    assert_equal "fresh", client.diagnostics_for(path).first["message"]
  end

  # --- 8. malformed prompt diagnostics -------------------------------------

  def test_build_lsp_xml_survives_malformed_entries_and_truncates_messages
    fake = Object.new
    def fake.enabled? = true
    def fake.status_summary = { servers: { "ruby" => { running: true } } }

    def fake.all_diagnostics
      { "a.rb" => ["junk", { "message" => "x" * 5000 }, { "severity" => 1, "message" => "ok" }] }
    end

    xml = Rubik::Prompt::ContextBuilder.build_lsp_xml(fake)

    assert_includes xml, "<lsp_diagnostics"
    assert_includes xml, 'severity="error">ok</diagnostic>'
    assert_operator xml.length, :<, 6000, "unbounded messages must be truncated"
  end

  # --- 9. UTF-16 character offsets -----------------------------------------

  def test_position_request_converts_character_column_to_utf16_units
    client = Rubik::LSP::Client.new("ruby", root_dir: @dir, server_cmd: "typeprof")
    @client = client
    fake_running_client!
    path = File.join(@dir, "emoji.rb")
    content = "😀abc\n"
    File.write(path, content)
    assert client.did_open(path, content)

    captured = []
    client.stub(:send_request, lambda { |_method, params, **_kwargs|
      captured << params
      nil
    }) do
      client.hover(path, 0, 2)
    end

    assert_equal 3, captured.first[:position][:character], "astral emoji (2 units) plus one BMP char"
    client.stub(:send_request, lambda { |_method, params, **_kwargs|
      captured << params
      nil
    }) do
      client.hover(path, 0, 1)
    end
    assert_equal 2, captured.last[:position][:character], "the astral emoji occupies 2 UTF-16 units"
  end
end
