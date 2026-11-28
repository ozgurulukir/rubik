# frozen_string_literal: true

require "minitest/autorun"
require "shellwords"
require "tmpdir"
require "fileutils"
require "rubik/adapter/node"

class TestNodeAdapterCheckSyntax < Minitest::Test
  def setup
    @adapter = Rubik::Adapter::NodeAdapter.new
    @root = Dir.mktmpdir("rubik_node_syntax")
    @bin_dir = File.join(@root, "node_modules", ".bin")
    FileUtils.mkdir_p(@bin_dir)
  end

  def teardown
    FileUtils.rm_rf(@root)
  end

  def install_local_binary(name)
    path = File.join(@bin_dir, name)
    File.write(path, "#!/bin/sh\nexit 0\n")
    File.chmod(0o755, path)
    path
  end

  def source_path(name)
    File.join(@root, "src", name)
  end

  def test_check_syntax_when_unavailable
    process_called = false
    mock_run = lambda do |_cmd|
      process_called = true
      { ok: true }
    end

    Rubik::Adapter::ProcessRunner.stub(:run, mock_run) do
      @adapter.stub(:available?, false) do
        res = @adapter.check_syntax("src/index.js")
        refute process_called
        refute res[:ok]
        assert_equal 127, res[:exit_code]
        assert_includes res[:output], "node is unavailable on system"
      end
    end
  end

  def test_check_syntax_js_default
    captured_cmd = nil
    mock_run = lambda do |cmd|
      captured_cmd = cmd
      { ok: true, output: "Syntax OK", exit_code: 0, duration: 0.01 }
    end

    Rubik::Adapter::ProcessRunner.stub(:run, mock_run) do
      @adapter.stub(:available?, true) do
        res = @adapter.check_syntax("src/index.js")
        assert res[:ok]
        assert_equal "node --check src/index.js", captured_cmd
        assert_equal "Syntax OK", res[:output]
      end
    end
  end

  def test_check_syntax_escapes_file_path_with_spaces_and_special_chars
    captured_cmd = nil
    mock_run = lambda do |cmd|
      captured_cmd = cmd
      { ok: true, output: "", exit_code: 0, duration: 0.01 }
    end

    file_path = "src/my file with spaces & $symbols.js"
    expected_escaped = Shellwords.escape(file_path)

    Rubik::Adapter::ProcessRunner.stub(:run, mock_run) do
      @adapter.stub(:available?, true) do
        @adapter.check_syntax(file_path)
        assert_equal "node --check #{expected_escaped}", captured_cmd
      end
    end
  end

  def test_check_syntax_typescript_uses_local_project_tsc
    tsc = install_local_binary("tsc")
    captured_cmd = nil
    mock_run = lambda do |cmd|
      captured_cmd = cmd
      { ok: true, output: "", exit_code: 0, duration: 0.01 }
    end

    Rubik::Adapter::ProcessRunner.stub(:run, mock_run) do
      @adapter.stub(:available?, true) do
        res = @adapter.check_syntax(source_path("app.ts"))
        assert res[:ok]
        assert_equal "#{Shellwords.escape(tsc)} --noEmit #{Shellwords.escape(source_path('app.ts'))}", captured_cmd
      end
    end
  end

  def test_check_syntax_tsx_uses_local_project_tsc
    tsc = install_local_binary("tsc")
    captured_cmd = nil
    mock_run = lambda do |cmd|
      captured_cmd = cmd
      { ok: true, output: "", exit_code: 0, duration: 0.01 }
    end

    Rubik::Adapter::ProcessRunner.stub(:run, mock_run) do
      @adapter.stub(:available?, true) do
        res = @adapter.check_syntax(source_path("Component.tsx"))
        assert res[:ok]
        assert_equal "#{Shellwords.escape(tsc)} --noEmit #{Shellwords.escape(source_path('Component.tsx'))}", captured_cmd
      end
    end
  end

  # Issue #675: `npx tsc` installs the unrelated npm package named "tsc".
  def test_check_syntax_typescript_never_falls_back_to_npx
    process_called = false
    mock_run = lambda do |_cmd|
      process_called = true
      { ok: true, output: "", exit_code: 0, duration: 0.01 }
    end

    Rubik::Adapter::ProcessRunner.stub(:run, mock_run) do
      @adapter.stub(:available?, true) do
        Rubik::Runtime::Discovery.stub(:binary_available?, ->(bin) { bin == "npx" }) do
          res = @adapter.check_syntax(source_path("app.ts"))
          refute process_called, "npx must never install an unrelated tsc package"
          refute res[:ok]
          assert_includes res[:output], "local"
        end
      end
    end
  end

  def test_check_syntax_vue_uses_local_project_vue_tsc
    vue_tsc = install_local_binary("vue-tsc")
    captured_cmd = nil
    mock_run = lambda do |cmd|
      captured_cmd = cmd
      { ok: true, output: "", exit_code: 0, duration: 0.01 }
    end

    Rubik::Adapter::ProcessRunner.stub(:run, mock_run) do
      @adapter.stub(:available?, true) do
        res = @adapter.check_syntax(source_path("App.vue"))
        assert res[:ok]
        assert_equal "#{Shellwords.escape(vue_tsc)} --noEmit", captured_cmd
      end
    end
  end

  # Issue #675: same hazard for `npx vue-tsc`.
  def test_check_syntax_vue_never_falls_back_to_npx
    process_called = false
    mock_run = lambda do |_cmd|
      process_called = true
      { ok: true, output: "", exit_code: 0, duration: 0.01 }
    end

    Rubik::Adapter::ProcessRunner.stub(:run, mock_run) do
      @adapter.stub(:available?, true) do
        Rubik::Runtime::Discovery.stub(:binary_available?, ->(bin) { bin == "npx" }) do
          res = @adapter.check_syntax(source_path("App.vue"))
          refute process_called
          refute res[:ok]
          assert_includes res[:output], "local"
        end
      end
    end
  end

  # Issue #588: `node --check` cannot parse TypeScript — without a local
  # project compiler the adapter must report unavailability, not a false error.
  def test_check_syntax_typescript_unavailable_without_local_tsc
    process_called = false
    mock_run = lambda do |_cmd|
      process_called = true
      { ok: true, output: "", exit_code: 0, duration: 0.01 }
    end

    Rubik::Adapter::ProcessRunner.stub(:run, mock_run) do
      @adapter.stub(:available?, true) do
        Rubik::Runtime::Discovery.stub(:binary_available?, false) do
          res = @adapter.check_syntax(source_path("app.ts"))
          refute process_called, "must not run node --check on a TypeScript file"
          refute res[:ok]
          assert_equal 127, res[:exit_code]
          assert_includes res[:output], "local"
        end
      end
    end
  end

  def test_check_syntax_vue_no_checker_available
    process_called = false
    mock_run = lambda do |_cmd|
      process_called = true
      { ok: true }
    end

    Rubik::Adapter::ProcessRunner.stub(:run, mock_run) do
      @adapter.stub(:available?, true) do
        Rubik::Runtime::Discovery.stub(:binary_available?, false) do
          res = @adapter.check_syntax(source_path("App.vue"))
          refute process_called
          refute res[:ok]
          assert_equal 127, res[:exit_code]
          assert_includes res[:output], "local"
        end
      end
    end
  end

  def test_check_syntax_returns_syntax_error_output_on_failure
    captured_cmd = nil
    mock_run = lambda do |cmd|
      captured_cmd = cmd
      { ok: false, output: "SyntaxError: Unexpected token", exit_code: 1, duration: 0.01 }
    end

    Rubik::Adapter::ProcessRunner.stub(:run, mock_run) do
      @adapter.stub(:available?, true) do
        res = @adapter.check_syntax("src/bad.js")
        refute res[:ok]
        assert_equal 1, res[:exit_code]
        assert_equal "SyntaxError: Unexpected token", res[:output]
        assert_equal "node --check src/bad.js", captured_cmd
      end
    end
  end
end
