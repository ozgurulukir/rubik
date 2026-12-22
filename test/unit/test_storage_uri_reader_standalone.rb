# frozen_string_literal: true

require_relative "../test_helper"
require "open3"

# Issue #1090: the storage read plane must be loadable on its own. UriReader
# returns ToolOutput for every failure path, so it owns that dependency —
# a caller's tools barrel is not guaranteed to be loaded first. Run the
# scenario in a fresh process to make sure no earlier `require` in the test
# suite can accidentally satisfy the missing constant.
class TestStorageUriReaderStandalone < Minitest::Test
  ROOT = File.expand_path("../..", __dir__)

  def test_missing_store_returns_tool_output_with_only_rubik_storage_required
    script = <<~RUBY
      require "rubik/storage"
      result = Rubik::Storage::UriReader.read("rubik://storage/index")
      abort "expected Rubik::Tools::ToolOutput, got \#{result.class}" unless result.is_a?(Rubik::Tools::ToolOutput)
      abort "expected an error result" unless result.error?
      abort "expected the unavailable-store explanation, got: \#{result}" unless result.include?("not available")
      puts result.class.name
    RUBY

    stdout, stderr, status = Open3.capture3(
      { "RUBIK_TEST" => "1" }, "bundle", "exec", "ruby", "-Ilib", "-e", script, chdir: ROOT
    )

    assert status.success?, "standalone rubik/storage require failed: #{stderr}"
    assert_equal "Rubik::Tools::ToolOutput", stdout.strip
  end
end
