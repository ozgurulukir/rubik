# frozen_string_literal: true

require "rake/testtask"
require "bundler/gem_tasks"
require "rbconfig"
require_relative "lib/rubik"

require_relative "dev/slow_unit_files"

Rake::TestTask.new(:test) do |t|
  t.libs << "lib"
  t.libs << "test"
  t.test_files = FileList["test/unit/**/test_*.rb", "test/integration/**/test_*.rb"]
  t.warning = false
end

namespace :test do
  Rake::TestTask.new(:unit) do |t|
    t.libs << "lib"
    t.libs << "test"
    t.test_files = FileList["test/unit/**/test_*.rb"]
    # Ruby warning gate (issue #1009 finding 6): at least one task must run
    # with -w so deprecations/frozen-string mistakes surface in CI.
    t.warning = true
  end

  Rake::TestTask.new(:integration) do |t|
    t.libs << "lib"
    t.libs << "test"
    t.test_files = FileList["test/integration/**/test_*.rb"]
    t.warning = false
  end

  Rake::TestTask.new(:fast) do |t|
    t.libs << "lib"
    t.libs << "test"
    t.test_files = FileList["test/unit/**/test_*.rb"].exclude(SLOW_UNIT_FILES)
    t.warning = false
  end

  desc "Run the full suite and regenerate the README test badge from real numbers"
  task :badge do
    sh RbConfig.ruby, "dev/update_test_badge.rb"
  end

  desc "Run only the slow unit files (measured via rake test:profile)"
  Rake::TestTask.new(:slow) do |t|
    t.libs << "lib"
    t.libs << "test"
    t.test_files = FileList[SLOW_UNIT_FILES]
    # CI runs test:slow on main pushes: warnings enabled here make the
    # issue #1009 gate effective in the default workflow.
    t.warning = true
  end

  desc "Profile per-file unit test wall time (resumable; CSV in _report/)"
  task :profile do
    sh RbConfig.ruby, "-Ilib", "-Itest", "dev/profile_unit_tests.rb"
  end

  desc "Run all unit tests in one process (boot cost paid once; fast feedback)"
  task :unit_once do
    sh RbConfig.ruby, "-Ilib", "-Itest", "dev/run_unit_once.rb"
  end

  desc "Run unit tests in one process minus slow + timing-sensitive files (stable selection; issue #384)"
  task :stable do
    ENV["RUBIK_TEST_SUITE"] = "stable"
    sh RbConfig.ruby, "-Ilib", "-Itest", "dev/run_unit_once.rb"
  end

  desc "Run unit tests in N parallel worker processes (opt-in; see _plan/varsayilan-test-taski-ve-paralel-strateji-2026-09-14.md)"
  task :parallel, [:workers] do |_task, args|
    # Default 4: the only measured 0-failure configuration on this machine
    # (N=6/8 win wall time but trip timing-fragile tests under load).
    # Issue #384: for a load-resistant gate use test:parallel:stable, which
    # additionally drops TIMING_SENSITIVE_FILES and relaxes perf budgets.
    n = (args[:workers] || 4).to_i
    abort "test:parallel requires N >= 1 (got #{args[:workers].inspect})" if n < 1
    sh RbConfig.ruby, "-Ilib", "-Itest", "dev/run_unit_parallel.rb", n.to_s
  end

  desc "Run fast unit tests in N parallel worker processes"
  task "parallel:fast", [:workers] do |_task, args|
    n = (args[:workers] || 4).to_i
    abort "test:parallel:fast requires N >= 1 (got #{args[:workers].inspect})" if n < 1
    ENV["RUBIK_TEST_SUITE"] = "fast"
    sh RbConfig.ruby, "-Ilib", "-Itest", "dev/run_unit_parallel.rb", n.to_s
  end

  desc "Run the parallel-stable gate in N worker processes (no slow/timing-sensitive files; issue #384)"
  task "parallel:stable", [:workers] do |_task, args|
    n = (args[:workers] || 4).to_i
    abort "test:parallel:stable requires N >= 1 (got #{args[:workers].inspect})" if n < 1
    ENV["RUBIK_TEST_SUITE"] = "stable"
    sh RbConfig.ruby, "-Ilib", "-Itest", "dev/run_unit_parallel.rb", n.to_s
  end
end

desc "Regenerate the TOOLS.md summary table cells from tool declarations"
task "tools:doc" do
  sh RbConfig.ruby, "dev/generate_tools_doc.rb"
end

desc "Run benchmark suite"
task :bench do
  results = Rubik::Benchmark::Runner.run_all
  report = Rubik::Benchmark::Runner.new.generate_markdown_report(results)
  puts "\n=== Rubik Benchmark Report ==="
  puts report
  puts "===============================\n"
end

namespace :bench do
  desc "Run runtime validation soak, lifecycle, scheduler, and cache benchmarks"
  task :validation, [:epochs] do |_task, args|
    epochs = args[:epochs] || "1000"
    sh RbConfig.ruby, "dev/validate_runtime_capacity.rb", epochs.to_s
  end

  # issue #338: canlı modeller maliyetli olduğundan açık istek ister;
  # MODELS="provider/model,provider/model" (yoksa deterministik replay).
  desc "Vakanüvis tool-adoption baseline (issue #338); live models via MODELS=provider/name,..."
  task :vakanuvis_adoption do
    models_env = ENV.fetch("MODELS", nil)
    drivers = if models_env.to_s.strip.empty?
                Rubik::Benchmark::VakanuvisAdoption::REPLAY_PROFILES.map do |p|
                  Rubik::Benchmark::VakanuvisAdoption::ReplayDriver.new(p)
                end
              else
                require "rubik/config"
                config = Rubik::Config.new
                registry = Rubik::LLM::Registry.new(config)
                registry.load_from_config(config)
                models = models_env.split(",").map(&:strip).reject(&:empty?)
                # MODELS="," gibi boş-token girdisi başlıksız tablo + exit 0
                # ile "başarılı boş koşu" yalanı üretirdi — sınırda fail-fast.
                abort "MODELS=#{models_env.inspect} parsed to zero provider/model tokens" if models.empty?

                models.map do |token|
                  provider_name, model_name = token.split("/", 2)
                  provider = registry.get_for("provider" => provider_name, "name" => model_name)
                  raise "Unknown provider '#{provider_name}' — check llm.providers in config" unless provider

                  Rubik::Benchmark::VakanuvisAdoption::LiveDriver.new(provider)
                end
              end
    rows = Rubik::Benchmark::VakanuvisAdoption.run(drivers)
    results = Rubik::Benchmark::VakanuvisAdoption.metric_results(rows)
    # Tüm modeller skipped/error ise tablo eksiksiz GÖRÜNÜR ve görev
    # exit 0 ile "başarılı" dönerdi — ölçüm hiç yapılmamışken. Makine
    # tarafından okunabilir sinyal: 0 ölçüm = görev başarısız.
    measured = results.count(&:passed)
    raise "vakanuvis adoption: 0/#{results.size} models measured — every driver failed" if measured.zero?

    skipped = results.size - measured
    warn "vakanuvis adoption: warning, #{skipped}/#{results.size} model(s) skipped or errored" if skipped.positive?
  end
end

# Default runs the full suite via single-process loaders: test:unit_once
# (unit) + test:integration. `rake test` (serial loader) is unchanged as the
# full-coverage reference run. See _plan/varsayilan-test-taski-ve-paralel-strateji-2026-09-14.md.
task default: ["test:unit_once", "test:integration"]
