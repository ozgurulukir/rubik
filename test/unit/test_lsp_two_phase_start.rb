# frozen_string_literal: true

require_relative "../test_helper"
require "minitest/mock"
require "timeout"

# Issue #716: Lsp::Manager must not hold its global state lock across a
# language-server handshake. A hung/slow initialize for language A must not
# block status, diagnostics, prompt building, or another language's start,
# while start/stop stay mutually exclusive per language. Every double here is
# hermetic: no binary discovery, no child process, no network.
class TestLspTwoPhaseStart < Minitest::Test
  # Provisioner double: hands back the per-language client (or the caller's
  # existing instance) so no Runtime::Discovery probe ever runs.
  class FakeProvisioner
    def initialize(clients)
      @clients = clients
    end

    def provision(lang, existing: nil)
      { client: existing || @clients.fetch(lang), diagnosis: nil }
    end
  end

  # A client whose handshake parks until the test releases it.
  class BlockingClient
    attr_reader :language, :server_cmd
    attr_accessor :running

    def initialize(language)
      @language = language
      @server_cmd = "fake-#{language}"
      @running = false
      @entered = Queue.new
      @release = Queue.new
    end

    def available? = true
    def alive? = @running
    def crashed? = false
    def server_pid = nil
    def all_diagnostics = {}
    def all_diagnostic_snapshots = {}

    def start
      @entered << true
      @release.pop
      @running = true
      true
    end

    def await_start_entered(timeout = 5)
      Timeout.timeout(timeout) { @entered.pop }
    end

    def release_start
      @release << true
    end

    def stop
      @running = false
    end
  end

  # A second language that is already running and serving diagnostics.
  class StaticClient
    attr_reader :language, :server_cmd
    attr_accessor :running

    def initialize(language)
      @language = language
      @server_cmd = "fake-#{language}"
      @running = true
      @diagnostics = { "other.rb" => [{ "severity" => 1, "message" => "other error" }] }
      @snapshots = { "other.rb" => { state: :fresh, diagnostics: @diagnostics["other.rb"] } }
    end

    def available? = true
    def alive? = @running
    def crashed? = false
    def server_pid = nil
    def all_diagnostics = @diagnostics
    def all_diagnostic_snapshots = @snapshots

    def stop
      @running = false
    end
  end

  # A language that starts immediately (used to prove cross-language
  # independence while the first handshake is parked).
  class ImmediateClient < StaticClient
    attr_accessor :running

    def initialize(language)
      super
      @running = false
    end

    def start
      @running = true
      true
    end
  end

  # Fails its handshake and records whether Manager's state lock was held when
  # teardown called #stop.
  class LockAssertingClient
    attr_reader :language, :server_cmd, :lock_held_at_stop
    attr_accessor :running

    def initialize(language, manager)
      @language = language
      @server_cmd = "fake-#{language}"
      @manager = manager
      @running = false
      @stopped = false
    end

    def available? = true
    def alive? = @running
    def crashed? = false
    def server_pid = nil
    def all_diagnostics = {}
    def all_diagnostic_snapshots = {}
    def start = false
    def stopped? = @stopped

    def stop
      @stopped = true
      @lock_held_at_stop = @manager.send(:state_lock_held?)
      @running = false
    end
  end

  # Fails the first handshake, succeeds on the retry.
  class FlakyClient
    attr_reader :language, :server_cmd, :start_count
    attr_accessor :running

    def initialize(language)
      @language = language
      @server_cmd = "fake-#{language}"
      @running = false
      @start_count = 0
    end

    def available? = true
    def alive? = @running
    def crashed? = false
    def server_pid = nil
    def all_diagnostics = {}
    def all_diagnostic_snapshots = {}

    def start
      @start_count += 1
      @running = @start_count >= 2
      @running
    end

    def stop
      @running = false
    end
  end

  # A first-handshake client that #stop can unblock (a real Client's stop
  # shuts the transport down and makes the in-flight initialize fail).
  class DisposableClient
    attr_reader :language, :server_cmd, :started_with
    attr_accessor :running

    def initialize(language)
      @language = language
      @server_cmd = "fake-#{language}"
      @running = false
      @stopped = false
      @entered = Queue.new
      @release = Queue.new
    end

    def available? = true
    def alive? = @running
    def crashed? = false
    def server_pid = nil
    def all_diagnostics = {}
    def all_diagnostic_snapshots = {}

    def start(initialize_timeout: nil)
      @started_with = initialize_timeout
      @entered << true
      @release.pop
      @running = !@stopped
    end

    def await_start_entered(timeout = 5)
      Timeout.timeout(timeout) { @entered.pop }
    end

    def stop
      @stopped = true
      @running = false
      @release << true
    end
  end

  # Records the handshake deadline the Manager passes to start.
  class TimeoutRecordingClient < StaticClient
    attr_reader :initialize_timeout

    def initialize(language)
      super
      @running = false
    end

    def start(initialize_timeout: nil)
      @initialize_timeout = initialize_timeout
      @running = true
      true
    end
  end

  def setup
    @tmp = Dir.mktmpdir("rubik_lsp_two_phase")
    @managers = []
  end

  def teardown
    @managers.each do |manager|
      manager.stop_all
    rescue StandardError
      nil
    end
    remove_temp_dir(@tmp) if @tmp && File.directory?(@tmp)
  end

  def test_hung_handshake_does_not_block_status_or_diagnostics_for_another_language
    ruby = BlockingClient.new("ruby")
    go = StaticClient.new("go")
    manager = build_manager({ "ruby" => ruby, "go" => go })
    manager.clients["go"] = go

    start_thread = Thread.new { manager.client_for("ruby") }
    begin
      ruby.await_start_entered
      with_quiet_discovery do
        status, diagnostics, snapshots = read_all_prompt_views(manager)
        assert status[:servers].key?("go")
        assert status[:servers]["go"][:running]
        assert_equal go.all_diagnostics, diagnostics
        assert_equal go.all_diagnostic_snapshots, snapshots
      end
      assert start_thread.alive?, "the handshake should still be parked while the reads complete"
    ensure
      ruby.release_start
      start_thread.join(5) || start_thread.kill
    end

    assert_equal ruby, manager.clients["ruby"]
    assert ruby.running
  end

  def test_stop_waits_for_in_flight_start_then_stops_the_published_client
    ruby = BlockingClient.new("ruby")
    manager = build_manager({ "ruby" => ruby })
    start_thread = Thread.new { manager.client_for("ruby") }
    stop_thread = nil
    begin
      ruby.await_start_entered
      stop_result = Queue.new
      stop_thread = Thread.new { stop_result << manager.stop_client("ruby") }

      refute stop_thread.join(0.5), "stop_client must wait for the in-flight start to release the language lock"

      ruby.release_start
      assert start_thread.join(5), "the start thread must finish after release"
      assert stop_thread.join(5), "the queued stop must finish once the start completes"
      assert stop_result.pop[:ok]
    ensure
      ruby.release_start
      start_thread.join(5) || start_thread.kill if start_thread&.alive?
      stop_thread.kill if stop_thread&.alive?
    end

    refute ruby.running, "the late-published client must be stopped, not left running"
    refute manager.clients.key?("ruby")
  end

  def test_dispose_during_start_stops_the_late_client_and_returns_nil
    ruby = BlockingClient.new("ruby")
    manager = build_manager({ "ruby" => ruby })
    result = Queue.new
    start_thread = Thread.new { result << manager.client_for("ruby") }
    begin
      ruby.await_start_entered
      manager.send(:dispose_client, "ruby")
      ruby.release_start
      assert start_thread.join(5), "the start thread must finish after release"
      assert_nil result.pop, "a disposed in-flight start must not hand its client back"
    ensure
      ruby.release_start
      start_thread.kill if start_thread&.alive?
    end

    refute ruby.running, "the late client must be stopped, not left running"
    refute manager.clients.key?("ruby")
  end

  def test_other_language_start_completes_while_first_handshake_is_parked
    ruby = BlockingClient.new("ruby")
    go = ImmediateClient.new("go")
    manager = build_manager({ "ruby" => ruby, "go" => go })

    start_thread = Thread.new { manager.client_for("ruby") }
    go_thread = nil
    begin
      ruby.await_start_entered
      result = Queue.new
      go_thread = Thread.new { result << manager.start_client("go") }

      assert go_thread.join(2), "language B must start while language A's handshake is blocked"
      assert result.pop[:ok]
      assert_equal go, manager.clients["go"]
      assert go.running
    ensure
      ruby.release_start
      start_thread.join(5) || start_thread.kill if start_thread&.alive?
      go_thread.kill if go_thread&.alive?
    end
  end

  def test_restart_failed_records_one_crash_and_stops_outside_the_state_lock
    manager = build_manager({})
    failing = LockAssertingClient.new("ruby", manager)
    manager.instance_variable_set(:@provisioner, FakeProvisioner.new("ruby" => failing))

    result = manager.start_client("ruby")

    assert_equal false, result[:ok]
    assert_equal 1, manager.crash_stats.dig("ruby", :count)
    assert failing.stopped?, "the failed client must be torn down"
    refute failing.lock_held_at_stop, "client.stop must run outside Manager's state lock"
  end

  def test_failed_start_then_retry_publishes_the_successful_client
    flaky = FlakyClient.new("ruby")
    manager = build_manager({ "ruby" => flaky })

    first = manager.client_for("ruby")
    assert_same flaky, first
    refute first.running, "the first handshake fails"
    assert_equal 1, manager.crash_stats.dig("ruby", :count)

    second = manager.client_for("ruby")
    assert_same flaky, second
    assert second.running, "the retry must publish a running client"
    assert_same flaky, manager.clients["ruby"]
    assert_equal 2, flaky.start_count
  end

  def test_context_dispose_during_first_handshake_leaves_no_live_server
    client = DisposableClient.new("ruby")
    ctx = Rubik::Runtime::Context.new
    manager = build_manager({ "ruby" => client }, context: ctx)
    result = Queue.new
    start_thread = Thread.new do
      result << manager.hover(File.join(@tmp, "a.rb"), 0, 0)
    rescue StandardError => e
      result << e
    end
    begin
      client.await_start_entered
      ctx.dispose

      outcome = Timeout.timeout(5) { result.pop }
      refute_kind_of Exception, outcome, "disposal must not escape as an exception"
      refute outcome[:ok]
      refute client.running
      refute client.alive?, "the disposer must stop the late-published server"
      refute manager.clients.values.any?(&:running)
      assert_equal 0, ctx.disposable_count
    ensure
      client.stop
      start_thread.kill if start_thread.alive?
    end
  end

  def test_configured_initialize_timeout_is_passed_to_client_start
    client = TimeoutRecordingClient.new("ruby")
    manager = build_manager({ "ruby" => client }, config: { "lsp.initialize_timeout" => 7 })

    result = manager.start_client("ruby")

    assert result[:ok]
    assert_equal 7, client.initialize_timeout
  end

  private

  def build_manager(clients, context: nil, config: {})
    manager = Rubik::LSP::Manager.new(
      config: { "lsp.enabled" => true, "lsp.auto_start" => true }.merge(config),
      root_dir: @tmp,
      context: context
    )
    manager.instance_variable_set(:@provisioner, FakeProvisioner.new(clients))
    @managers << manager
    manager
  end

  # Snapshot-style reads (status + diagnostics + snapshots) run on separate
  # threads so a blocked handshake would surface as a timed-out join.
  def read_all_prompt_views(manager)
    results = {}
    readers = {
      status: Thread.new { results[:status] = manager.status_summary },
      diagnostics: Thread.new { results[:diagnostics] = manager.all_diagnostics },
      snapshots: Thread.new { results[:snapshots] = manager.all_diagnostic_snapshots }
    }
    readers.each do |name, thread|
      assert thread.join(2), "#{name} must complete while another language's handshake is blocked"
    end
    [results[:status], results[:diagnostics], results[:snapshots]]
  end

  # Keep status_summary hermetic: no PATH probing, no binary discovery.
  def with_quiet_discovery(&)
    Rubik::Runtime::Discovery.stub(:binary_available?, false) do
      Rubik::Runtime::Discovery.stub(:probe_lsp, nil, &)
    end
  end
end
