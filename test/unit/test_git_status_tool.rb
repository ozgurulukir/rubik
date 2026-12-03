# frozen_string_literal: true

require_relative "../test_helper"
require_relative "../../lib/rubik/tools/builtins/git"

# Issue #724: git_status is the one-call merge-readiness surface. This pins
# argument forwarding and the honest non-repo degradation; the GitInfo
# behavior itself is covered in test_git_info.rb.
class TestGitStatusTool < Minitest::Test
  class FakeGit
    attr_reader :calls

    def initialize(data)
      @data = data
      @calls = []
    end

    def merge_readiness(**kwargs)
      @calls << kwargs
      @data
    end
  end

  def test_declaration_is_a_read_surface_for_research_and_coder
    decl = Rubik::Tools::GitStatusTool::DECLARATION
    assert_equal "git_status", decl.name
    assert_equal :read, decl.risk
    assert_includes decl.archetypes, :research
    assert_includes decl.archetypes, :coder
  end

  def test_renders_json_and_defaults_to_remote_with_four_retries
    fake = FakeGit.new({ git: true, branch: "feature", dirty: false, ahead: 1, behind: 0 })
    out = JSON.parse(Rubik::Tools::GitStatusTool.new(git_info: fake).execute({}))

    assert_equal "feature", out["branch"]
    call = fake.calls.first
    assert call[:include_remote]
    assert_equal 4, call[:remote_retries]
    assert_nil call[:base_ref]
  end

  def test_forwards_base_remote_false_and_retry_budget
    fake = FakeGit.new({ git: true })
    Rubik::Tools::GitStatusTool.new(git_info: fake).execute("base" => "origin/main", "remote" => false, "retries" => 1)

    call = fake.calls.first
    assert_equal "origin/main", call[:base_ref]
    refute call[:include_remote]
    assert_equal 1, call[:remote_retries]
  end

  def test_non_git_directory_degrades_honestly
    fake = FakeGit.new({ git: false })
    out = JSON.parse(Rubik::Tools::GitStatusTool.new(git_info: fake).execute({}))
    assert_equal false, out["git"]
  end
end
