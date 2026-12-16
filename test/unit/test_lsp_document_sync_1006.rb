# frozen_string_literal: true

require_relative "../test_helper"
require "stringio"
require "minitest/mock"

# Issue #1006 findings 3 and 4: a didChange for a never-opened document must
# not stage an edit that a failed write rolls back into oblivion, and a pull
# started by a previous client incarnation must not install diagnostics after
# stop/start even when the restarted document has the same path and version.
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
    assert_equal "puts :fresh", store.content_for(path)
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
    old_generation = @client.instance_variable_get(:@pull_generation)

    # Simulate stop/start invalidation: same document, same version, new epoch.
    @client.instance_variable_get(:@pull_mutex).synchronize do
      @client.instance_variable_set(:@pull_generation, old_generation + 1)
    end

    item = { "range" => { "start" => { "line" => 0, "character" => 0 }, "end" => { "line" => 0, "character" => 1 } },
             "message" => "stale pull from old client" }
    @client.send(:apply_pull_diagnostics_result, abs, version, { "kind" => "full", "items" => [item] }, generation: old_generation)

    snapshot = @client.diagnostics_snapshot_for(path)
    assert_equal :pending, snapshot[:state], "a stale incarnation must not resolve the restarted document"
    assert_empty snapshot[:diagnostics]

    # A pull from the current generation is still accepted.
    @client.send(:apply_pull_diagnostics_result, abs, version, { "kind" => "full", "items" => [item] }, generation: old_generation + 1)
    assert_equal 1, @client.diagnostics_snapshot_for(path)[:diagnostics].size
  end

  def test_stop_bumps_pull_generation_and_clears_in_flight
    abs = @client.send(:normalized_document_path, "epoch.rb")
    @client.instance_variable_get(:@pull_mutex).synchronize do
      @client.instance_variable_get(:@pull_in_flight)[abs] = 99
    end
    before = @client.instance_variable_get(:@pull_generation)
    # A dead waiter double matches the sibling error-path suite: stop() must
    # not reach kill_tree's pid lookup on a plain Thread double.
    dead_waiter = Object.new
    dead_waiter.define_singleton_method(:alive?) { false }
    dead_waiter.define_singleton_method(:join) { |*_| nil }
    dead_waiter.define_singleton_method(:kill) { nil }
    @client.transport.instance_variable_set(:@wait_thr, dead_waiter)

    @client.stop

    assert_operator @client.instance_variable_get(:@pull_generation), :>, before
    assert_empty @client.instance_variable_get(:@pull_in_flight)
  end

  private

  # Re-arm the transport after a simulated write failure (see the shared
  # test_helper#rearm_fake_transport! contract): running/reader flags and a
  # fresh writable stdin. The poke is unavoidable — no public seam injects IO.
  def rearm_fake_transport!
    @client.transport.mark_running
    @client.transport.instance_variable_set(:@reader_alive, true)
    @client.transport.instance_variable_set(:@stdin, StringIO.new)
  end
end
