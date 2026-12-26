# frozen_string_literal: true

require_relative "../test_helper"
require "stringio"
require "minitest/mock"

# Document lifecycle and pull-incarnation guards for issue #1006: failed
# writes must not stage phantom state, and stale pulls must not land after restart.
class TestLspDocumentSync1006 < Minitest::Test
  class WriteBoomStdin
    def closed? = false

    def write(*) = raise(IOError, "simulated write failure")

    def write_nonblock(*) = raise(IOError, "simulated write failure")

    def flush; end
  end

  def setup
    @tmp = Dir.mktmpdir("rubik_lsp_sync_1006")
    @client = Rubik::LSP::Client.new("ruby", root_dir: @tmp, server_cmd: "ruby --version")
    @fake_waiter = fake_running_client!
  end

  def teardown
    @fake_waiter&.kill
    @fake_waiter&.join(0.1)
    remove_temp_dir(@tmp) if File.directory?(@tmp)
  end

  def test_did_change_on_unopened_document_opens_it_with_full_content
    path = File.join(@tmp, "never_opened.rb")
    sent = []
    @client.define_singleton_method(:send_notification) do |method, params|
      sent << [method, params]
      true
    end

    assert @client.did_change(path, "puts :fresh")
    assert_equal "textDocument/didOpen", sent.first.first, "an unknown document must be opened, not patched"
    assert_equal "puts :fresh", sent.first.last.dig(:textDocument, :text)
    assert @client.document_open?(path)
    store = @client.instance_variable_get(:@document_store)
    normalized = @client.send(:normalized_document_path, path)
    assert_equal "puts :fresh", store.content_for(normalized)
  end

  def test_did_change_on_unopened_document_fails_without_staging_or_deleting_content
    path = File.join(@tmp, "write_failure.rb")
    @client.transport.instance_variable_set(:@stdin, WriteBoomStdin.new)

    refute @client.did_change(path, "puts :edited")
    refute @client.document_open?(path), "a failed open must not leave phantom document state"

    # Re-arm the transport and retry through did_change: the content is not
    # cached anywhere after the rollback, so the caller can safely resend it.
    rearm_fake_transport!
    sent = []
    @client.define_singleton_method(:send_notification) do |method, _params|
      sent << method
      true
    end
    assert @client.did_change(path, "puts :edited"), "a fresh edit must be retryable after the failed write"
    assert_equal ["textDocument/didOpen"], sent
  end

  def test_pull_from_previous_generation_is_ignored_after_restart
    path = "generation.rb"
    abs = @client.send(:normalized_document_path, path)
    assert @client.did_open(path, "v1")
    version = @client.instance_variable_get(:@document_store).version_for(abs)
    old_generation = @client.diagnostics.instance_variable_get(:@pull_generation)

    # Simulate stop/start invalidation: same document, same version, new epoch.
    @client.diagnostics.instance_variable_get(:@pull_mutex).synchronize do
      @client.diagnostics.instance_variable_set(:@pull_generation, old_generation + 1)
    end

    item = { "range" => { "start" => { "line" => 0, "character" => 0 }, "end" => { "line" => 0, "character" => 1 } },
             "message" => "stale pull from old client" }
    debug_lines = []
    Rubik::Log.stub(:debug, ->(subsystem, message) { debug_lines << [subsystem, message] }) do
      @client.send(:apply_pull_diagnostics_result, abs, version, { "kind" => "full", "items" => [item] }, generation: old_generation)
    end
    assert debug_lines.any? { |subsystem, message| subsystem == :lsp && message.include?("stale") }, "dropping a stale pull must be logged"

    snapshot = @client.diagnostics_snapshot_for(path)
    assert_equal :pending, snapshot[:state], "a stale incarnation must not resolve the restarted document"
    assert_empty snapshot[:diagnostics]

    # A pull from the current generation is still accepted.
    @client.send(:apply_pull_diagnostics_result, abs, version, { "kind" => "full", "items" => [item] }, generation: old_generation + 1)
    assert_equal 1, @client.diagnostics_snapshot_for(path)[:diagnostics].size
  end

  def test_stop_bumps_pull_generation_and_clears_in_flight
    abs = @client.send(:normalized_document_path, "epoch.rb")
    @client.diagnostics.instance_variable_get(:@pull_mutex).synchronize do
      @client.diagnostics.instance_variable_get(:@pull_in_flight)[abs] = 99
    end
    before = @client.diagnostics.instance_variable_get(:@pull_generation)
    # A dead waiter double keeps stop() off kill_tree's pid lookup.
    dead_waiter = Object.new
    dead_waiter.define_singleton_method(:alive?) { false }
    dead_waiter.define_singleton_method(:join) { |*_| nil }
    dead_waiter.define_singleton_method(:kill) { nil }
    @client.transport.instance_variable_set(:@wait_thr, dead_waiter)

    @client.stop

    assert_operator @client.diagnostics.instance_variable_get(:@pull_generation), :>, before
    assert_empty @client.diagnostics.instance_variable_get(:@pull_in_flight)
  end

  def test_generation_is_checked_atomically_with_the_apply
    path = "atomic_generation.rb"
    abs = @client.send(:normalized_document_path, path)
    assert @client.did_open(path, "v1")
    version = @client.instance_variable_get(:@document_store).version_for(abs)
    generation = @client.diagnostics.instance_variable_get(:@pull_generation)

    client = @client
    doc_mutex = client.instance_variable_get(:@document_mutex)
    original_synchronize = doc_mutex.method(:synchronize)
    bumped = false
    doc_mutex.define_singleton_method(:synchronize) do |&blk|
      unless bumped
        bumped = true
        client.diagnostics.instance_variable_get(:@pull_mutex).synchronize do
          client.diagnostics.instance_variable_set(:@pull_generation, generation + 1)
        end
      end
      original_synchronize.call(&blk)
    end

    item = { "message" => "stale result" }
    begin
      client.send(:apply_pull_diagnostics_result, abs, version, { "kind" => "full", "items" => [item] }, generation: generation)
    ensure
      doc_mutex.singleton_class.send(:remove_method, :synchronize)
    end

    snapshot = client.diagnostics_snapshot_for(path)
    assert_equal :pending, snapshot[:state]
    assert_empty snapshot[:diagnostics]
  end

  def test_stale_pull_cleanup_preserves_new_incarnation_marker
    path = "dedupe_marker.rb"
    abs = @client.send(:normalized_document_path, path)
    assert @client.did_open(path, "v1")
    version = @client.instance_variable_get(:@document_store).version_for(abs)

    client = @client
    transport = client.transport
    entered = Queue.new
    proceed = Queue.new
    thread_box = Queue.new
    transport.define_singleton_method(:send_request) do |*_args, **_kwargs|
      thread_box << Thread.current
      entered << :entered
      proceed.pop
      nil
    end

    begin
      client.send(:send_pull_diagnostics_unlocked, abs, version)
      entered.pop
      old_thread = thread_box.pop

      client.diagnostics.instance_variable_get(:@pull_mutex).synchronize do
        pull_generation = client.diagnostics.instance_variable_get(:@pull_generation)
        client.diagnostics.instance_variable_set(:@pull_generation, pull_generation + 1)
        client.diagnostics.instance_variable_get(:@pull_in_flight).clear
        client.diagnostics.instance_variable_get(:@pull_in_flight)[abs] = version
      end

      proceed << :go
      old_thread.join
    ensure
      transport.singleton_class.send(:remove_method, :send_request)
    end

    assert_equal version, client.diagnostics.instance_variable_get(:@pull_in_flight)[abs]
  end

  def test_failed_open_fallback_logs_the_path
    path = File.join(@tmp, "write_failure.rb")
    @client.transport.instance_variable_set(:@stdin, WriteBoomStdin.new)
    normalized = @client.send(:normalized_document_path, path)

    logged = []
    Rubik::Log.stub(:warn, ->(subsystem, message) { logged << [subsystem, message] }) do
      refute @client.did_change(path, "puts :edited")
    end

    assert logged.any? { |subsystem, message| subsystem == :lsp && message.include?(normalized) }, "a failed write must be logged with its path"
  end

  def test_feedback_reports_skipped_diagnostics_when_a_tracking_server_fails_to_sync
    refreshed = refresh_feedback(tracked: true)

    assert_includes refreshed.output, "document sync failed"
  end

  # Files without a server are not LSP documents: no sync, nothing to report.
  def test_feedback_stays_silent_when_no_server_tracks_the_file
    refreshed = refresh_feedback(tracked: false)

    refute_includes refreshed.output, "document sync failed"
    assert_equal "done", refreshed.output
  end

  def test_feedback_respects_the_auto_diagnostics_opt_out
    refreshed = refresh_feedback(tracked: true, auto_diagnostics: false)

    refute_includes refreshed.output, "document sync failed"
    assert_equal "done", refreshed.output
  end

  def test_diagnostics_for_never_opened_document_are_ignored
    path = File.join(@tmp, "never_opened.rb")
    uri = Rubik::Platform.to_file_uri(path)
    msg = {
      "method" => "textDocument/publishDiagnostics",
      "params" => {
        "uri" => uri,
        "diagnostics" => [{ "message" => "phantom error" }]
      }
    }

    @client.send(:handle_incoming_message, msg)
    snapshot = @client.diagnostics_snapshot_for(path)
    assert_empty snapshot[:diagnostics]
  end

  private

  def refresh_feedback(tracked:, auto_diagnostics: true)
    path = File.join(@tmp, "sync_failed.rb")
    writer = Struct.new(:name).new("write_file")
    result = Rubik::Tools::Result.new(tool_name: "write_file", output: "done")
    server = Struct.new(:running).new(true)
    lsp = Object.new
    lsp.define_singleton_method(:enabled?) { true }
    lsp.define_singleton_method(:auto_diagnostics?) { auto_diagnostics }
    lsp.define_singleton_method(:sync_buffer_file) { |*_args| false }
    lsp.define_singleton_method(:client_for) { |*_args| tracked ? server : nil }
    buffers = Object.new
    buffers.define_singleton_method(:read) { |*_args| "puts :x" }
    deps = Struct.new(:lsp_manager, :buffer_manager).new(lsp, buffers)

    Rubik::Orchestrator::LspFeedback.refresh(
      deps: deps, tool_instance: writer, tool_args: { "path" => path }, tool_result: result
    )
  end

  # Re-arm the transport after a simulated write failure with a fresh stdin.
  def rearm_fake_transport!
    @client.transport.mark_running
    @client.transport.instance_variable_set(:@reader_alive, true)
    @client.transport.instance_variable_set(:@stdin, StringIO.new)
  end
end
