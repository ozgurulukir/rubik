# frozen_string_literal: true

require_relative "../test_helper"
require "json"
require "open3"
require "rbconfig"

class TestLightweightEntrypoints < Minitest::Test
  LIB_DIR = File.expand_path("../../lib", __dir__)

  AST_ALLOWED_COMPONENTS = ["ast", "platform", "core"].freeze
  AST_FORBIDDEN_COMPONENTS = [
    "security", "tools", "repl", "orchestrator", "runtime",
    "lsp", "plugin", "buffer", "llm", "prompt"
  ].freeze
  AST_MAX_FILES = 45

  SECURITY_ALLOWED_COMPONENTS = ["security", "ast", "platform", "core"].freeze
  SECURITY_FORBIDDEN_COMPONENTS = [
    "storage", "buffer", "tools", "repl", "orchestrator",
    "llm", "prompt", "runtime", "lsp", "plugin", "ui"
  ].freeze
  SECURITY_MAX_FILES = 55

  def test_ast_entrypoint_load_footprint
    loaded = loaded_rubik_files("rubik/ast")
    components = loaded.map { |path| component_for(path) }.uniq

    unexpected = components - AST_ALLOWED_COMPONENTS
    assert_empty unexpected,
                 "rubik/ast loaded unexpected components: #{unexpected.inspect} (files: #{loaded.inspect})"

    AST_FORBIDDEN_COMPONENTS.each do |forbidden|
      leaked = loaded.select { |path| component_for(path) == forbidden }
      assert_empty leaked, "rubik/ast must not load forbidden component #{forbidden}: #{leaked.inspect}"
    end

    assert_operator loaded.size, :<=, AST_MAX_FILES,
                    "rubik/ast loaded #{loaded.size} files (ceiling: #{AST_MAX_FILES})"
  end

  def test_security_entrypoint_load_footprint
    loaded = loaded_rubik_files("rubik/security")
    components = loaded.map { |path| component_for(path) }.uniq

    unexpected = components - SECURITY_ALLOWED_COMPONENTS
    assert_empty unexpected,
                 "rubik/security loaded unexpected components: #{unexpected.inspect} (files: #{loaded.inspect})"

    SECURITY_FORBIDDEN_COMPONENTS.each do |forbidden|
      leaked = loaded.select { |path| component_for(path) == forbidden }
      assert_empty leaked, "rubik/security must not load forbidden component #{forbidden}: #{leaked.inspect}"
    end

    assert_operator loaded.size, :<=, SECURITY_MAX_FILES,
                    "rubik/security loaded #{loaded.size} files (ceiling: #{SECURITY_MAX_FILES})"
  end

  def test_storage_entrypoint_loads_no_tools_files
    loaded = loaded_rubik_files("rubik/storage")
    tools_files = loaded.select { |path| component_for(path) == "tools" }

    assert_empty tools_files,
                 "rubik/storage must not load any lib/rubik/tools/* files: #{tools_files.inspect}"
  end

  def test_storage_entrypoint_loads_no_llm_files
    loaded = loaded_rubik_files("rubik/storage")
    llm_files = loaded.select { |path| component_for(path) == "llm" }

    assert_empty llm_files,
                 "rubik/storage must not load any lib/rubik/llm/* files: #{llm_files.inspect}"
  end

  private

  def loaded_rubik_files(entrypoint)
    script = <<~RUBY
      require "json"
      require #{entrypoint.inspect}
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

    assert status.success?, "subprocess failed for #{entrypoint}: #{stderr}"
    JSON.parse(stdout)
  end

  def component_for(relative_path)
    return relative_path.split("/", 2).first if relative_path.include?("/")

    "core"
  end
end
