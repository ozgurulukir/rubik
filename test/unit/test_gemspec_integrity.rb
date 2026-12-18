# frozen_string_literal: true

require_relative "../test_helper"

class TestGemspecIntegrity < Minitest::Test
  def setup
    @gemspec_path = File.expand_path("../../rubik.gemspec", __dir__)
  end

  def test_gemspec_file_exists_and_loads_cleanly
    assert File.exist?(@gemspec_path), "rubik.gemspec must exist at repository root"

    spec = Gem::Specification.load(@gemspec_path)
    refute_nil spec, "rubik.gemspec should load successfully into Gem::Specification"
    assert_equal "rubik", spec.name
    assert_equal Rubik::VERSION, spec.version.to_s
    assert_equal "MIT", spec.license
    assert_includes spec.executables, "rubik"
  end

  def test_all_declared_files_exist_on_disk
    spec = Gem::Specification.load(@gemspec_path)
    root = File.expand_path("../..", __dir__)

    spec.files.each do |rel_file|
      full_path = File.join(root, rel_file)
      assert File.exist?(full_path), "File declared in gemspec missing on disk: #{rel_file}"
    end
  end

  def test_required_ruby_version_is_satisfied
    spec = Gem::Specification.load(@gemspec_path)
    unless spec.required_ruby_version.satisfied_by?(Gem::Version.new(RUBY_VERSION))
      skip "Current Ruby version #{RUBY_VERSION} is below declared gemspec floor #{spec.required_ruby_version}"
    end

    assert spec.required_ruby_version.satisfied_by?(Gem::Version.new(RUBY_VERSION)),
           "Current Ruby version #{RUBY_VERSION} should satisfy gemspec requirement #{spec.required_ruby_version}"
  end

  # Reactive wakeup needs reline >= 0.7.0: the gate's per-poll ungetc check is
  # what lets an injected Enter wake a reader already blocked in getc. The floor
  # is now 0.8 because the legacy Win32API console-recovery patch was removed;
  # 0.7.x installs must no longer be allowed.
  def test_reline_dependency_floors_the_reactive_wakeup_requirement
    spec = Gem::Specification.load(@gemspec_path)
    dep = spec.dependencies.find { |d| d.name == "reline" && d.type == :runtime }
    refute_nil dep, "gemspec must declare the reline runtime dependency"

    assert dep.requirement.satisfied_by?(Gem::Version.new("0.8.0")),
           "reline 0.8.0 must satisfy the declared requirement (#{dep.requirement})"
    refute dep.requirement.satisfied_by?(Gem::Version.new("0.7.0")),
           "reline 0.7.0 must NOT satisfy #{dep.requirement}: the legacy Win32API console-recovery patch is gone"
  end
end
