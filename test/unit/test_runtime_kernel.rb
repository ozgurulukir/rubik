# frozen_string_literal: true

require_relative "../test_helper"
require "json"
require "open3"
require "rbconfig"

class TestRuntimeKernel < Minitest::Test
  LIB_DIR = File.expand_path("../../lib", __dir__)

  ALLOWED_CORE_FILES = [
    "coeffects.rb",
    "errors.rb",
    "log.rb",
    "platform.rb",
    "uris.rb"
  ].freeze

  KERNEL_FILES = [
    "runtime/kernel.rb",
    "runtime/context.rb",
    "runtime/fiber.rb",
    "runtime/fiber_ordering.rb",
    "runtime/fiber_retry_gate.rb",
    "runtime/manager_disposal.rb",
    "runtime/manager.rb"
  ].freeze

  FORBIDDEN_PREFIXES = [
    "lsp/",
    "plugin/",
    "storage/",
    "security/",
    "tools/",
    "orchestrator/"
  ].freeze

  def test_runtime_kernel_loads_only_core_and_kernel_files
    script = <<~RUBY
      require "json"
      require "rubik/runtime/kernel"
      lib_prefix = File.expand_path("rubik", #{LIB_DIR.inspect}) + "/"
      loaded = $LOADED_FEATURES
        .map { |path| File.expand_path(path) }
        .select { |path| path.start_with?(lib_prefix) }
        .map { |path| path.delete_prefix(lib_prefix) }
      puts JSON.generate(loaded)
    RUBY

    stdout, stderr, status =
      if defined?(Bundler)
        Bundler.with_unbundled_env { Open3.capture3(RbConfig.ruby, "-I#{LIB_DIR}", "-e", script) }
      else
        Open3.capture3(RbConfig.ruby, "-I#{LIB_DIR}", "-e", script)
      end
    assert status.success?, "subprocess failed: #{stderr}"

    loaded = JSON.parse(stdout)
    allowed = ALLOWED_CORE_FILES + KERNEL_FILES

    KERNEL_FILES.each do |file|
      assert_includes loaded, file, "expected kernel file #{file} to be loaded"
    end

    unexpected = loaded - allowed
    assert_empty unexpected, "unexpected files loaded by rubik/runtime/kernel: #{unexpected.inspect}"

    FORBIDDEN_PREFIXES.each do |prefix|
      leaked = loaded.select { |path| path.start_with?(prefix) }
      assert_empty leaked, "forbidden subsystem #{prefix} loaded: #{leaked.inspect}"
    end
  end

  def test_full_runtime_entrypoint_defines_bridge_constants
    script = <<~RUBY
      require "json"
      require "rubik/runtime"
      constants = [
        defined?(Rubik::Runtime::Discovery),
        defined?(Rubik::Runtime::OverlayStorage),
        defined?(Rubik::Runtime::TaskManager),
        defined?(Rubik::Runtime::LoopService)
      ]
      puts JSON.generate(constants.map { |c| !c.nil? })
    RUBY

    stdout, stderr, status = Open3.capture3(RbConfig.ruby, "-I#{LIB_DIR}", "-e", script)
    assert status.success?, "subprocess failed: #{stderr}"

    defined_flags = JSON.parse(stdout)
    assert_equal [true, true, true, true], defined_flags,
                 "expected Rubik::Runtime bridge constants to be defined by require 'rubik/runtime'"
  end
end
