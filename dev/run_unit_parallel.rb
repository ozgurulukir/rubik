# frozen_string_literal: true

# Opt-in process-parallel runner for unit tests.
#
# Spawns N ruby workers via Process.spawn; each runs Minitest over a
# deterministic round-robin slice of the sorted unit file list. Worker output
# is streamed live (out/err to $stdout) so failures stay visible.
#
# Suite selection: respects `RUBIK_TEST_SUITE=fast`, `slow`, or `stable`.
# Coverage: if `RUBIK_COVERAGE=1`, partitions `RUBIK_COVERAGE_SUITE` per worker
# so SimpleCov results merge cleanly without overwriting.
#
# Any parallel run exports RUBIK_TEST_PERF_RELAX=1 to its workers (issue #384):
# under multi-process load the perf-budget assertions degrade to report-only
# warns; the full serial suite keeps the hard budgets.
#
# Usage: bundle exec rake test:parallel            # 4 workers (all unit files)
#        bundle exec rake test:parallel:fast       # 4 workers (fast unit files)
#        bundle exec rake test:parallel:fast[2]    # 2 workers (CI or low-core)
#        bundle exec rake test:parallel:stable[4]  # 4 workers (stable gate, #384)

require "rbconfig"
require_relative "../lib/rubik"
require_relative "slow_unit_files"
require_relative "timing_sensitive_files"

# Issue #384: exported before any worker spawns so every child inherits it via
# Process.spawn's inherited environment.
ENV["RUBIK_TEST_PERF_RELAX"] = "1"

def spawn_worker(worker_count, worker_index)
  suite = ENV.fetch("RUBIK_TEST_SUITE", nil)
  env = {
    "RUBIK_TEST_SLICE" => "#{worker_index}/#{worker_count}",
    "RUBIK_TEST_PERF_RELAX" => ENV.fetch("RUBIK_TEST_PERF_RELAX", nil),
    "RUBYOPT" => "-rbundler/setup #{ENV.fetch('RUBYOPT', nil)}".strip
  }
  env["RUBIK_TEST_SUITE"] = suite if suite
  if ENV["RUBIK_COVERAGE"] == "1"
    base_suite = ENV.fetch("RUBIK_COVERAGE_SUITE", suite || "unit")
    env["RUBIK_COVERAGE_SUITE"] = "#{base_suite}-worker-#{worker_index}"
  end

  Process.spawn(
    env,
    RbConfig.ruby, "-Ilib", "-Itest",
    File.expand_path("run_unit_once.rb", __dir__),
    [:out, :err] => $stdout
  )
end

n = (ARGV[0] || 4).to_i
abort "worker count must be greater or equal 1 (got #{ARGV[0].inspect})" unless n >= 1

files = Dir["test/unit/**/test_*.rb"]
suite = ENV.fetch("RUBIK_TEST_SUITE", nil)
case suite
when "fast"
  files -= SLOW_UNIT_FILES
when "slow"
  files &= SLOW_UNIT_FILES
when "stable"
  files -= SLOW_UNIT_FILES
  files -= TIMING_SENSITIVE_FILES
end

t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
pids = (1..n).map { |i| spawn_worker(n, i) }
puts "test:parallel: #{n} workers over #{files.size} files (#{suite || 'all'})"
$stdout.flush

# LIFO-ordered reversion: every spawned process gets exactly one registered
# inverse, keyed by pid so a reaped worker's inverse is removed before at_exit
# could signal a recycled pid. The inverses run from an at_exit hook so an
# Interrupt or SIGTERM (neither is a StandardError, so `rescue` cannot reach
# them) still tears the workers down instead of leaving them running.
inverses = pids.to_h { |pid| [pid, -> { Rubik::Platform.kill_tree(pid) }] }

at_exit do
  next if inverses.empty?

  puts "test:parallel: unwinding #{inverses.size} worker(s)"
  inverses.values.reverse_each do |kill|
    kill.call
  rescue StandardError => e
    warn "test:parallel: worker cleanup failed: #{e.class}: #{e.message}"
  end
end

# Trap handlers only forward TERM to the direct workers: kill_tree's helper
# processes and grace-period sleeps are unsafe inside a signal trap, so the
# actual tree kill/escalation belongs to the at_exit hook above. exit raises
# SystemExit, which unwinds through at_exit and reaps each worker's tree.
shutdown = lambda do |signal|
  # Only live workers: a reaped pid may already belong to an unrelated
  # process, and its inverse was removed when wait2 returned.
  inverses.each_key do |pid|
    Process.kill("TERM", pid)
  rescue StandardError
    # The worker may have exited between the signal and this call.
    nil
  end
  warn "test:parallel: received #{signal}, terminating workers"
  exit(128 + Signal.list.fetch(signal))
end

["INT", "TERM"].each do |signal|
  Signal.trap(signal) { shutdown.call(signal) }
rescue ArgumentError
  # Some Windows builds do not expose every POSIX signal name.
  nil
end

exit_codes = pids.map do |pid|
  _pid2, status = Process.wait2(pid)
  inverses.delete(pid)
  # A worker killed by a signal has no exitstatus (nil on every platform).
  # Report the conventional 128+signal code instead of handing nil to the
  # zero? check below, which would abort the runner with a NoMethodError and
  # hide the real failing worker.
  status.exitstatus || (status.signaled? ? 128 + status.termsig : -1)
rescue StandardError
  inverses.delete(pid)&.call
  -1
end
wall = Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0

puts format("test:parallel wall: %<wall>.1fs (exit codes: %<codes>s)", wall: wall, codes: exit_codes.inspect)
$stdout.flush
failed = exit_codes.any? { |c| !c.zero? }
exit(failed ? 1 : 0)
