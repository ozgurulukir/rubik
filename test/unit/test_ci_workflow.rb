# frozen_string_literal: true

require_relative "../test_helper"
require "open3"
require "yaml"

# CI configuration is executable infrastructure: the hard budget gate is only
# real if a red suite propagates its exit status through `tee`.
class TestCiWorkflow < Minitest::Test
  ROOT = File.expand_path("../..", __dir__)
  CI = File.join(ROOT, ".github/workflows/ci.yml")
  RELEASE = File.join(ROOT, ".github/workflows/release.yml")

  def test_performance_job_uses_pipefail_shell
    shell = YAML.load_file(CI).dig("jobs", "performance", "defaults", "run", "shell")

    assert_equal "bash", shell, "GitHub expands bash to `bash --noprofile --norc -eo pipefail`"
  end

  def test_budget_gate_fails_when_the_suite_is_red
    skip "bash unavailable" unless system("bash", "-c", "true", out: File::NULL, err: File::NULL)

    steps = YAML.load_file(CI).dig("jobs", "performance", "steps")
    step = steps.find { |candidate| candidate["name"]&.include?("hard perf budgets") }
    refute_nil step, "the hard-budget step must exist"
    script = step.fetch("run").sub("bundle exec rake test:unit_once", "ruby -e 'exit 1'")
    refute_equal step.fetch("run"), script, "the gate must still invoke the unit suite"

    Dir.mktmpdir do |dir|
      _out, err, status = Open3.capture3("bash", "--noprofile", "--norc", "-eo", "pipefail", "-c", script, chdir: dir)
      refute status.success?, "a red suite must fail the gate despite `tee`: #{err}"
    end
  end

  def test_workflow_actions_are_pinned_to_commit_shas
    [CI, RELEASE].each do |path|
      YAML.load_file(path).fetch("jobs").each_value do |job|
        (job["steps"] || []).each do |step|
          uses = step["uses"]
          next unless uses

          assert_match(%r{\A[\w.-]+/[\w.-]+@[0-9a-f]{40}(?: # \S+)?\z}, uses,
                       "#{path}: #{uses} must be SHA-pinned")
        end
      end
    end
  end

  def test_ci_cancels_superseded_runs_but_release_does_not
    ci = YAML.load_file(CI).fetch("concurrency")
    assert_equal true, ci["cancel-in-progress"]
    assert_includes ci.fetch("group"), "github.ref"

    release = YAML.load_file(RELEASE).fetch("concurrency")
    assert_equal false, release["cancel-in-progress"]
  end

  def test_lint_job_has_a_bounded_timeout
    lint = YAML.load_file(CI).dig("jobs", "lint")

    assert lint["timeout-minutes"], "a hung rubocop build must not burn the 6-hour default"
  end

  def test_plan_job_emits_gate_and_full_matrices
    plan = YAML.load_file(CI).dig("jobs", "plan")
    script = plan.fetch("steps").first.fetch("run")

    assert_includes script, '"tier":"gate"'
    assert_includes script, '"tier":"full"'
    # A bare JSON array silently expands to zero jobs; the plan must emit
    # the {"include": [...]} object form.
    assert_includes script, '"include":['
    assert_equal ["docs_only", "matrix"], plan.fetch("outputs").keys.sort
  end

  def test_test_job_consumes_the_plan_matrix
    test = YAML.load_file(CI).dig("jobs", "test")

    assert_includes Array(test.fetch("needs")), "plan"
    assert_includes test.dig("strategy", "matrix"), "fromJSON(needs.plan.outputs.matrix)"
    assert_includes test.fetch("if"), "draft"
    assert_includes test.fetch("if"), "docs_only"
  end

  def test_slow_suite_and_package_smoke_are_tier_gated
    steps = YAML.load_file(CI).dig("jobs", "test", "steps")
    slow = steps.find { |candidate| candidate["name"]&.include?("Slow unit suite") }
    package = steps.find { |candidate| candidate["name"]&.include?("Build and install package") }

    assert_includes slow.fetch("if"), "matrix.tier == 'full'"
    assert_includes package.fetch("if"), "Windows"
  end

  def test_heavy_jobs_run_on_main_pushes_only
    ["performance", "runtime-validation"].each do |job_name|
      job = YAML.load_file(CI).dig("jobs", job_name)

      assert_includes job.fetch("if"), "github.event_name == 'push'", "#{job_name} must be push-only"
      assert_includes Array(job.fetch("needs")), "plan"
    end
  end

  def test_gate_aggregates_heavy_jobs_and_allows_expected_skips
    gate = YAML.load_file(CI).dig("jobs", "gate")
    needs = Array(gate.fetch("needs"))

    ["plan", "lint", "test", "performance", "runtime-validation"].each do |job_name|
      assert_includes needs, job_name, "CI gate must aggregate #{job_name}"
    end

    script = gate.fetch("steps").first.fetch("run")
    assert_includes script, "test|performance|runtime-validation"
  end
end
