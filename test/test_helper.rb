# frozen_string_literal: true

$LOAD_PATH.unshift File.expand_path("../lib", __dir__)

# G17: coverage instrumentation, off by default. CI sets RUBIK_COVERAGE=1;
# the start must precede loading ANY rubik code (docs/development/testing.md recipe). Local
# runs without the env var are byte-for-byte unchanged.
if ENV["RUBIK_COVERAGE"] == "1"
  require "simplecov"
  SimpleCov.start do
    add_filter "/test/"
    add_filter "/vendor/"
    enable_coverage :branch
    # One name per suite (CI sets RUBIK_COVERAGE_SUITE per step): with a
    # shared name each suite's exit OVERWRITES the previous suite's entry
    # in .resultset.json, so the published artifact only ever described
    # the last suite that ran. Distinct names let SimpleCov merge all
    # suites into the final report.
    command_name ENV.fetch("RUBIK_COVERAGE_SUITE", "rubik-suite")
  end
end

require "tmpdir"
require "fileutils"
require "logger"
require "stringio"

real_cache_dir = ENV["XDG_CACHE_HOME"] || File.expand_path("~/.cache")
# Capture absolute paths at setup: at_exit must never re-read HOME/RUBIK_TEST_ROOT,
# which callers may repoint at unrelated directories before the process exits (#632).
test_tmp_prefix = File.join(File.expand_path(Dir.tmpdir), "")
test_home_root = Dir.mktmpdir("rubik_test_home")
ENV["HOME"] = test_home_root
ENV["XDG_CACHE_HOME"] ||= real_cache_dir
ENV["RUBIK_TEST"] = "1"
ENV["RUBIK_TRUST_WORKSPACE"] = "1"
inherited_test_root = ENV.fetch("RUBIK_TEST_ROOT", nil)
test_root = inherited_test_root || Dir.mktmpdir("rubik_test_default_root")
ENV["RUBIK_TEST_ROOT"] = test_root
# An inherited RUBIK_TEST_ROOT belongs to the caller, not to this process.
created_test_root = inherited_test_root ? nil : test_root

require "minitest"

# Fail-closed environment shield: Ruby >= 4.0 ships minitest 6.0 as a default
# gem (minitest/mock removed, API changes). The Gemfile pins "~> 5.20"; running
# the tests without bundler silently loads 6.0 and produces false FAIL/ERROR
# storms. Abort with an actionable message instead of failing misleadingly.
def assert_supported_minitest!(version = Minitest::VERSION)
  return if Gem::Version.new(version) < Gem::Version.new("6")

  abort(<<~MSG)
    [test] minitest #{version} detected, but this project pins minitest "~> 5.20" (Gemfile).
    Minitest 6 (Ruby default gem) removed minitest/mock and changed APIs, which
    produces false FAIL/ERROR results. Run the suite through bundler:

        bundle exec rake test           # full suite (unit + integration)
        bundle exec rake test:fast      # unit without the slow files
        bundle exec rake test:slow      # only the slow unit files
        bundle exec ruby -Ilib -Itest test/unit/test_some_file.rb

    Or install the pinned gems first: bundle install
  MSG
end

assert_supported_minitest!
require "minitest/autorun"
require "rubik"

# Shared integration harnesses (G5): scripted LLM provider + agent-loop factory.
require_relative "support/scripted_agent_harness"
require_relative "support/turn_scenario_harness"

# Ruby ≤ 3.4: Open3.capture3 can leak a reader-thread
# "IOError: stream closed in another thread" (ruby/ruby#8180). It is
# cosmetic, flaky (0–2 occurrences per suite run) and harmless — the
# capture still returns and all assertions stay green. We deliberately
# do NOT silence it at the process level: a stderr filter would hide
# real test failures under a race we do not control, and any pipe-based
# interception reintroduces the same deadlock class we rejected for the
# callersite fix. Upstream fix (Ruby 3.5+ open3 rewrite) will close this
# without touching the codebase.

# Windows: temp-dir removal can transiently hit Errno::EACCES while a file
# handle is still being released (antivirus/indexer sweep). Best-effort
# retry keeps teardown deterministic without masking real assertions.
def remove_temp_dir(path)
  attempts = 0
  begin
    FileUtils.remove_entry(path)
  rescue Errno::ENOENT
    nil
  rescue Errno::EACCES, Errno::ENOTEMPTY
    attempts += 1
    if attempts < 5
      sleep 0.2
      retry
    end
    warn "[test] could not remove temp dir #{path} after #{attempts} attempts"
  end
end

# Bounded predicate polling for asynchronous state transitions.
# Returns the truthy result of the block as soon as satisfied; returns falsy on deadline.
# Supports positional timeout: wait_until(5), keyword: wait_until(timeout: 5, step: 0.01).
def wait_until(pos_timeout = 5.0, pos_step = nil, step: 0.01, timeout: nil)
  step = pos_step if pos_step
  timeout = pos_timeout if timeout.nil?
  timeout = timeout[:timeout] if timeout.is_a?(Hash) && timeout.key?(:timeout)
  timeout = timeout.to_f
  deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
  loop do
    res = yield
    return res if res
    break if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline

    sleep step
  end
  yield
end

# Runs the block with File.rename failing for `target` on its first `failures`
# attempts, or on every attempt when `failures` is nil. Renames for any other
# path reach the real implementation untouched, so a concurrent writer on
# another thread is neither counted nor broken by the stub. Returns the number
# of attempts made for `target`.
def with_failing_rename(target, failures: nil, &)
  attempts = 0
  real_rename = File.method(:rename)
  failing = lambda { |src, dst|
    next real_rename.call(src, dst) unless File.expand_path(dst.to_s) == File.expand_path(target)

    attempts += 1
    raise Errno::EACCES, "stubbed rename failure" if failures.nil? || attempts <= failures

    real_rename.call(src, dst)
  }
  File.stub(:rename, failing, &)
  attempts
end

# Mints a private workspace root for test Supervisor/Instance constructions
# (Plan 110): the transcript storage root is dependency-injected, so
# transcripts land under a per-test temp dir instead of the repo's real
# .rubik — the seam test in test_architectural_boundaries.rb pins the
# requirement. Pair with remove_temp_dir in teardown.
def mint_test_root
  Dir.mktmpdir("rubik_ws_root")
end

# Writes a minimal valid SKILL.md under <skills_root>/<name>/ and returns
# the skill directory. skills_root is a skills directory itself (a
# .rubik/skills root or an extra-path root), NOT a workspace root.
# extra_frontmatter lines (if any) must each end with a newline.
def write_skill_md(skills_root, name, description: "d", body: "\nBody\n", extra_frontmatter: "")
  dir = File.join(skills_root, name)
  FileUtils.mkdir_p(dir)
  File.write(File.join(dir, "SKILL.md"),
             "---\nname: #{name}\ndescription: #{description}\n#{extra_frontmatter}---\n#{body}")
  dir
end

# Creates a symlink, omitting the test on filesystems that forbid it
# (Windows without developer mode, restricted CI runners).
def try_symlink(target, link)
  File.symlink(target, link)
  # SystemCallError subsumes the Errno::* permission failures.
rescue NotImplementedError, SystemCallError
  skip "symlinks unavailable on this filesystem"
end

# Shared fake-transport helper for LSP::Client tests (the helper promised by
# the no-blanket-skips policy above): revives the `@client` instance variable
# (a Rubik::LSP::Client under test) WITHOUT spawning a language server —
# running flag, live wait thread and writable in-memory stdin/stdout so
# alive? and the transport writers work. Documents keep full sync
# capabilities so did_open/did_change/did_close paths are reachable.
# Returns the installed fake waiter thread so a suite's teardown can kill it
# without reading the transport's internals back (issue #476 tranche 2).
def fake_running_client!
  @client.transport.instance_variable_set(:@running, true)
  @client.transport.instance_variable_set(:@reader_alive, true)
  waiter = Thread.new { sleep 30 }
  @client.transport.instance_variable_set(:@wait_thr, waiter)
  @client.transport.instance_variable_set(:@stdin, StringIO.new)
  @client.transport.instance_variable_set(:@stdout, StringIO.new)
  @client.instance_variable_set(:@sync_capabilities, {
    source: :options, open_close: true, change: 1,
    save: false, include_text: false
  }.freeze)
  waiter
end

# Arbitrary-client counterpart of fake_running_client! (issue #450 seam):
# marks any Rubik::LSP::Client as connected WITHOUT spawning a language
# server — running flag and live reader flag — so Manager/tool flows that
# gate on client.running and alive? reach the code under test. Deliberately
# installs NO transport IOs: simulated writes fail fast (write_message's
# nil-stdin rescue), which keeps client#stop and teardown cheap.
# sync: :none (default) keeps the client's natural not-advertised sync
# capabilities, so did_open/did_change no-op exactly like a real client
# whose server never advertised synchronization. Pass sync: :full (and
# stub send_notification) when the test drives the document-lifecycle
# paths.
def fake_connected_lsp_client!(client, sync: :none)
  client.transport.instance_variable_set(:@running, true)
  client.transport.instance_variable_set(:@reader_alive, true)
  if sync == :full
    client.instance_variable_set(:@sync_capabilities, {
      source: :options, open_close: true, change: 1,
      save: false, include_text: false
    }.freeze)
  end
  client
end

# Localhost socket capability probe (issue #148). Returns nil when a loopback
# TCP server can be created, the raised error otherwise. Locked-down
# sandboxes that forbid socket creation must not turn socket-dependent tests
# into failures: those tests skip with this explicit reason, while tests in
# the same file that inject fake transports keep running (no blanket skips —
# a product assertion failure must never hide behind a skip).
def localhost_socket_error
  require "socket"
  server = TCPServer.new("127.0.0.1", 0)
  server.close
  nil
rescue StandardError => e
  e
end

# Snapshot the given environment keys (presence AND value) so a test can
# restore them exactly in teardown — including the unset-vs-empty-string
# distinction. Deleting instead of restoring leaks the inherited environment
# into later tests and makes results order-dependent (issue #148).
def snapshot_env(*keys)
  keys.to_h { |key| [key, ENV.key?(key) ? [true, ENV[key]] : [false, nil]] }
end

def restore_env(snapshot)
  snapshot.each do |key, (present, value)|
    present ? ENV[key] = value : ENV.delete(key)
  end
end

Minitest.after_run do
  [[test_home_root, "rubik_test_home"], [created_test_root, "rubik_test_default_root"]].each do |dir, prefix|
    absolute = dir
    next unless dir && File.directory?(dir)

    absolute = File.expand_path(dir)
    next unless absolute.start_with?(test_tmp_prefix)
    next unless File.basename(absolute).start_with?(prefix)

    remove_temp_dir(absolute)
  rescue StandardError => e
    warn "[test] could not remove temp root #{absolute}: #{e.class}: #{e.message}"
  end
end
