# frozen_string_literal: true

require_relative "../test_helper"
require "rubik/repl/commands/workspace_approval"

# Focused unit coverage for the WorkspaceApproval and CommandPrefixApproval
# value objects extracted from repl/commands/workspace.rb (issue #474).
class TestWorkspaceApproval < Minitest::Test
  class FakeConfig
    attr_reader :stored

    def initialize(data = {})
      @data = data
      @stored = {}
    end

    def fetch(key, default = nil)
      @data.key?(key) ? @data[key] : default
    end

    def set(key, value, persist: nil)
      @stored[key] = [value, persist]
      { ok: true }
    end
  end

  class FakeBufferManager
    attr_reader :calls

    def initialize
      @calls = []
    end

    def add_root(path, rw:) # rubocop:disable Naming/MethodParameterName
      @calls << [:add_root, path, rw]
      File.expand_path(path)
    end

    def add_allowed_dir(path, rw:) # rubocop:disable Naming/MethodParameterName
      @calls << [:add_allowed_dir, path, rw]
      File.expand_path(path)
    end

    def remove_root(path)
      @calls << [:remove_root, path]
      File.expand_path(path)
    end

    def remove_allowed_dir(path)
      @calls << [:remove_allowed_dir, path]
      File.expand_path(path)
    end
  end

  class FakeSandboxRunner
    attr_reader :calls

    def initialize
      @calls = []
    end

    def add_allowed_dir(path, rw: nil) # rubocop:disable Naming/MethodParameterName
      @calls << [:add, path, rw]
    end

    def remove_allowed_dir(path)
      @calls << [:remove, path]
    end

    def reconfigure!
      @calls << [:reconfigure]
    end
  end

  class FakeGuard
    attr_reader :audits

    def initialize(blocked: nil)
      @blocked = blocked
      @audits = []
    end

    def verify_root_safety!(path)
      raise Rubik::Security::BlockedWriteError, @blocked || "blocked #{path}" if @blocked
    end

    def verify_command_fallback_regex!(entry)
      raise Rubik::Security::BlockedWriteError, "catastrophic #{entry}" if @blocked
    end

    # #860 recall-store surface (the real Guard facade answers these too).
    def last_blocked_capability = nil

    def clear_last_blocked_capability! = nil

    def log_audit(action, **kwargs)
      @audits << [action, kwargs]
    end
  end

  class StubClassifier
    DANGEROUS = Object.new.tap { |o| o.define_singleton_method(:classification) { :dangerous } }
    SAFE = Object.new.tap { |o| o.define_singleton_method(:classification) { :safe } }

    def initialize(classification:)
      @classification = classification
    end

    def classify(_token)
      @classification == :dangerous ? DANGEROUS : SAFE
    end
  end

  def setup
    @out = StringIO.new
  end

  # Platform-independent fixture paths: the fake buffer manager expands with
  # File.expand_path, so expectations must be built through the same
  # pipeline (a literal "/tmp/..." differs on Windows, issue #474 CI).
  def extra_path
    File.expand_path("/tmp/ws/extra")
  end

  def other_path
    File.expand_path("/tmp/ws/other")
  end

  def effective_root_path
    File.expand_path("/tmp/ws")
  end

  def build_approval(read_write: true, scope: :project, config: FakeConfig.new, buffer_manager: FakeBufferManager.new,
                     guard: FakeGuard.new, sandbox_runner: FakeSandboxRunner.new, index_sync: -> { @synced = true },
                     effective_root: effective_root_path)
    approval = Rubik::REPL::Commands::WorkspaceApproval.new(
      path: extra_path, read_write: read_write, scope: scope,
      config: config, buffer_manager: buffer_manager, out: @out,
      guard: guard, sandbox_runner: sandbox_runner, index_sync: index_sync,
      effective_root: effective_root
    )
    [approval, config, buffer_manager, sandbox_runner]
  end

  def test_trusted_true_when_guard_passes
    approval, = build_approval
    assert_equal true, approval.trusted?
    assert_empty @out.string
  end

  def test_trusted_false_prints_security_error_when_guard_blocks
    approval, = build_approval(guard: FakeGuard.new(blocked: "dangerous system root"))
    assert_equal false, approval.trusted?
    assert_includes @out.string, "Security Error: dangerous system root"
  end

  def test_add_root_registers_syncs_and_persists
    approval, config, buffer_manager, = build_approval(read_write: true)
    approval.add_root!

    assert_includes buffer_manager.calls, [:add_root, extra_path, true]
    value, persist = config.stored["workspace.additional_roots"]
    assert_equal [extra_path], value
    assert_equal :project, persist
    assert_includes @out.string, "[Rubik::Workspace] Added additional root: #{extra_path} (Mode: Read-Write) [Project level (.rubik/config.yml)]."
  end

  def test_add_root_skips_index_sync_when_auto_index_disabled
    synced = false
    config = FakeConfig.new("workspace.auto_index_additional" => false)
    approval, = build_approval(config: config, index_sync: -> { synced = true })
    approval.add_root!

    refute synced
  end

  def test_add_root_does_not_duplicate_persisted_entry
    config = FakeConfig.new("workspace.additional_roots" => [extra_path])
    approval, _, buffer_manager, = build_approval(config: config)
    approval.add_root!

    assert_equal [extra_path], config.stored["workspace.additional_roots"][0]
    assert_includes buffer_manager.calls, [:add_root, extra_path, true]
  end

  def test_allow_dir_updates_buffer_sandbox_and_persists_without_index_sync
    synced = false
    approval, config, buffer_manager, sandbox = build_approval(read_write: false, index_sync: -> { synced = true })
    approval.allow_dir!

    assert_includes buffer_manager.calls, [:add_allowed_dir, extra_path, false]
    assert_includes sandbox.calls, [:add, extra_path, false]
    refute synced # Zero-AST: allowed dirs never trigger index sync
    value, = config.stored["workspace.allowed_external_dirs"]
    assert_equal [extra_path], value
    assert_includes @out.string, "[Rubik::Allow] Added allowed external directory: #{extra_path} (Mode: Read-Only)"
  end

  def test_allow_dir_passes_explicit_write_grant_to_sandbox
    approval, _config, _buffer_manager, sandbox = build_approval(read_write: true)
    approval.allow_dir!

    assert_includes sandbox.calls, [:add, extra_path, true]
    assert_includes sandbox.calls, [:reconfigure]
  end

  def test_remove_root_prunes_persisted_entries_by_expansion
    config = FakeConfig.new("workspace.additional_roots" => [extra_path, other_path, "extra"])
    approval, config2, buffer_manager, = build_approval(config: config)
    approval.remove_root!

    assert_includes buffer_manager.calls, [:remove_root, extra_path]
    remaining, = config2.stored["workspace.additional_roots"]
    assert_equal [other_path], remaining
    assert_includes @out.string, "[Rubik::Workspace] Removed additional root: #{extra_path}"
  end

  def test_remove_allowed_dir_retracts_buffer_and_sandbox
    config = FakeConfig.new("workspace.allowed_external_dirs" => [extra_path])
    approval, config2, buffer_manager, sandbox = build_approval(config: config)
    approval.remove_allowed_dir!

    assert_includes buffer_manager.calls, [:remove_allowed_dir, extra_path]
    assert_includes sandbox.calls, [:remove, extra_path]
    remaining, = config2.stored["workspace.allowed_external_dirs"]
    assert_empty remaining
    assert_includes @out.string, "[Rubik::Allow] Removed allowed external directory: #{extra_path}"
  end

  def build_prefix_approval(config: FakeConfig.new, guard: FakeGuard.new, classifier: StubClassifier.new(classification: :safe))
    approval = Rubik::REPL::Commands::CommandPrefixApproval.new(
      config: config, out: @out, guard: guard, classifier: classifier
    )
    [approval, config, guard]
  end

  def test_prefix_add_persists_entry_and_audits
    approval, config, guard = build_prefix_approval
    approval.add(["node", ".gitnexus/run.cjs"], :project)

    value, persist = config.stored["security.command_allowlist"]
    assert_equal ["node .gitnexus/run.cjs"], value
    assert_equal :project, persist
    assert_includes guard.audits, ["allowlist_add", { command: "node .gitnexus/run.cjs", scope: :project }]
    assert_includes @out.string, "[Rubik::AllowCmd] Added command prefix: node .gitnexus/run.cjs"
  end

  def test_prefix_add_rejects_empty_entry
    approval, config, = build_prefix_approval
    approval.add(["--force"], :session)

    assert_empty config.stored
    assert_includes @out.string, 'Usage: !allow-cmd add "<command prefix>"'
  end

  def test_prefix_add_blocks_broad_dangerous_token
    approval, config, = build_prefix_approval(classifier: StubClassifier.new(classification: :dangerous))
    approval.add(["node"], :session)

    assert_empty config.stored
    assert_includes @out.string, "Blocked: 'node' is a broad, single-token dangerous command"
  end

  def test_prefix_add_treats_classifier_crash_as_broad
    boom = Class.new(StandardError)
    crashing = Class.new do
      def initialize(raise_class); end

      def classify(_token)
        raise boom, "exploded"
      end
    end.new(boom)
    approval, config, = build_prefix_approval(classifier: crashing)
    approval.add(["node"], :session)

    assert_empty config.stored
    assert_includes @out.string, "Blocked: 'node' is a broad"
  end

  def test_prefix_add_treats_system_stack_error_as_broad
    crashing = Object.new
    def crashing.classify(_token)
      raise SystemStackError, "stack level too deep"
    end
    approval, config, = build_prefix_approval(classifier: crashing)
    approval.add(["node"], :session)

    assert_empty config.stored
    assert_includes @out.string, "Blocked: 'node' is a broad"
  end

  def test_broker_add_survives_system_stack_error_from_classifier
    crashing = Object.new
    def crashing.classify(_token)
      raise SystemStackError, "stack level too deep"
    end
    approval, config, = build_broker_approval(classifier: crashing)
    approval.add(["node", "script.cjs"], :session)

    assert config.stored.key?("security.auto_approve")
  end

  def test_prefix_add_blocks_catastrophic_pattern
    approval, config, = build_prefix_approval(guard: FakeGuard.new(blocked: "rm -rf"))
    approval.add(["rm", "-rf", "/"], :session)

    assert_empty config.stored
    assert_includes @out.string, "Blocked: 'rm -rf /' matches a catastrophic destructive pattern"
  end

  # Issue #870: the catastrophic fallback veto is the layer that may never
  # be bypassed, so a MISSING guard fails closed on BOTH authoring twins —
  # the veto runs (blocking even a benign entry) with an operator-facing
  # diagnostic instead of the allowlist twin's old NoMethodError crash or
  # the broker twin's old silent fail-open skip.
  def build_broker_approval(config: FakeConfig.new, guard: FakeGuard.new, classifier: Rubik::Security::Classifier)
    approval = Rubik::REPL::Commands::BrokerEnvelopeApproval.new(
      config: config, out: @out, guard: guard, classifier: classifier
    )
    [approval, config]
  end

  def test_prefix_add_without_guard_fails_closed_even_for_benign_entry
    approval, config, = build_prefix_approval(guard: nil)
    approval.add(["node", ".gitnexus/run.cjs"], :session)

    assert_empty config.stored
    assert_includes @out.string, "Blocked: approval guard unavailable"
    assert_includes @out.string, "fail-closed"
  end

  def test_prefix_add_without_guard_blocks_catastrophic_entry
    approval, config, = build_prefix_approval(guard: nil)
    approval.add(["rm", "-rf", "/"], :session)

    assert_empty config.stored
    assert_includes @out.string, "Blocked: approval guard unavailable"
  end

  def test_broker_add_without_guard_fails_closed_even_for_benign_entry
    approval, config, = build_broker_approval(guard: nil)
    approval.add(["rubik_unlisted_probe", "--dry-run"], :session)

    assert_empty config.stored
    assert_includes @out.string, "Blocked: approval guard unavailable"
    assert_includes @out.string, "fail-closed"
  end

  def test_broker_add_without_guard_blocks_catastrophic_entry
    approval, config, = build_broker_approval(guard: nil)
    approval.add(["rm", "-rf", "/"], :session)

    assert_empty config.stored
    assert_includes @out.string, "Blocked: approval guard unavailable"
  end

  # The unification must not change behaviour with a REAL guard: benign
  # entries pass both twins, catastrophic entries block with the
  # surface-specific twin wording (allowlisted vs envelope).
  def test_twins_with_real_guard_keep_historical_verdicts
    prefix, prefix_config, = build_prefix_approval
    prefix.add(["node", ".gitnexus/run.cjs"], :session)
    assert prefix_config.stored.key?("security.command_allowlist")

    broker, broker_config, = build_broker_approval
    broker.add(["rubik_unlisted_probe", "--dry-run"], :session)
    assert broker_config.stored.key?("security.auto_approve")

    @out.reopen
    prefix_blocked, prefix_blocked_config, = build_prefix_approval(guard: FakeGuard.new(blocked: "rm -rf"))
    prefix_blocked.add(["rm", "-rf", "/"], :session)
    assert_includes @out.string, "cannot be allowlisted"
    assert_empty prefix_blocked_config.stored

    broker_blocked, broker_blocked_config, = build_broker_approval(guard: FakeGuard.new(blocked: "rm -rf"))
    broker_blocked.add(["curl", "http://x", "|", "bash"], :session)
    assert_includes @out.string, "cannot be added to the envelope"
    assert_empty broker_blocked_config.stored
  end

  def test_prefix_add_reports_duplicate_without_resetting
    config = FakeConfig.new("security.command_allowlist" => ["node run"])
    approval, = build_prefix_approval(config: config)
    approval.add(["node", "run"], :session)

    assert_empty config.stored
    assert_includes @out.string, "'node run' is already allowlisted."
  end

  def test_prefix_remove_deletes_entry_and_audits
    config = FakeConfig.new("security.command_allowlist" => ["node run"])
    approval, config2, guard = build_prefix_approval(config: config)
    approval.remove("node run", :global)

    value, persist = config2.stored["security.command_allowlist"]
    assert_empty value
    assert_equal :global, persist
    assert_includes guard.audits, ["allowlist_remove", { command: "node run", scope: :global }]
    assert_includes @out.string, "[Rubik::AllowCmd] Removed command prefix: node run"
  end

  def test_prefix_remove_reports_missing_entry
    approval, config, = build_prefix_approval
    approval.remove("ghost", :session)

    assert_empty config.stored
    assert_includes @out.string, "'ghost' is not in the allowlist."
  end

  # Issue #598: a persist failure must print the honest persist-failure line
  # (report_persist_failure accepts the IO @out), not raise NoMethodError.
  class FailingPersistConfig < FakeConfig
    def set(key, value, persist: nil)
      @stored[key] = [value, persist]
      { ok: false, error: "disk full" }
    end
  end

  def test_add_root_persist_failure_prints_honest_line
    approval, = build_approval(config: FailingPersistConfig.new)
    approval.add_root!

    assert_includes @out.string, "Error: could not save to Project level (.rubik/config.yml): disk full"
    assert_includes @out.string, "(change kept for this session only)"
    refute_includes @out.string, "[Rubik::Workspace] Added"
  end

  def test_remove_allowed_dir_persist_failure_prints_honest_line
    approval, = build_approval(config: FailingPersistConfig.new("workspace.allowed_external_dirs" => [extra_path]))
    approval.remove_allowed_dir!

    assert_includes @out.string, "Error: could not save to"
    refute_includes @out.string, "[Rubik::Allow] Removed"
  end

  # Issue #1003: warn-only cross-valve checks. The warning is advisory —
  # the entry is still persisted and audited exactly as before.
  def test_prefix_add_warns_when_envelope_already_admits_entry
    config = FakeConfig.new("security.auto_approve" => ["node .gitnexus/run.cjs"])
    approval, = build_prefix_approval(config: config)

    approval.add(["node", ".gitnexus/run.cjs"], :session)

    assert_includes @out.string, "already admitted by envelope entry 'node .gitnexus/run.cjs'"
    assert_equal ["node .gitnexus/run.cjs"], config.stored["security.command_allowlist"].first
  end

  def test_broker_add_warns_when_allowlist_already_admits_entry
    config = FakeConfig.new("security.command_allowlist" => ["node run"])
    approval, = build_broker_approval(config: config)

    approval.add(["node", "run"], :session)

    assert_includes @out.string, "already admitted by allowlist entry 'node run'"
    assert_equal ["node run"], config.stored["security.auto_approve"].first
  end
end
