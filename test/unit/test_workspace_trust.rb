# frozen_string_literal: true

require_relative "../test_helper"
require "minitest/mock"
require "open3"
require "rbconfig"
require "rubik/cli/workspace_trust"

class TestWorkspaceTrust < Minitest::Test
  class PromptDouble
    def initialize(choice)
      @choice = choice
    end

    def select(_question, choices, default:, **)
      expected_choices = [Rubik::CLI::WorkspaceTrust::TRUST_OPTION, Rubik::CLI::WorkspaceTrust::EXIT_OPTION]
      raise "unexpected trust prompt choices" unless choices == expected_choices
      raise "trust prompt must default to Exit" unless default == Rubik::CLI::WorkspaceTrust::EXIT_OPTION
      raise "unexpected prompt" if @choice == :unexpected

      @choice
    end
  end

  def setup
    @workspace = Dir.mktmpdir("rubik_trust_workspace")
    @home = Dir.mktmpdir("rubik_trust_home")
    @store_path = File.join(@home, "trusted_workspaces.yml")
    @output = StringIO.new
  end

  def teardown
    remove_temp_dir(@workspace)
    remove_temp_dir(@home)
  end

  def test_noninteractive_launch_skips_prompt_and_persistence
    assert_equal true, authorize(interactive: false, choice: :unexpected)
    assert_empty @output.string
    refute File.exist?(@store_path)
  end

  def test_exit_does_not_trust_workspace
    assert_equal false, authorize(choice: Rubik::CLI::WorkspaceTrust::EXIT_OPTION)
    refute Rubik::CLI::WorkspaceTrust.trusted?(@workspace, store_path: @store_path)
  end

  def test_trust_choice_persists_workspace_and_explains_command_authority
    assert_equal true, authorize(choice: Rubik::CLI::WorkspaceTrust::TRUST_OPTION)

    assert Rubik::CLI::WorkspaceTrust.trusted?(@workspace, store_path: @store_path)
    assert_includes @output.string, @workspace
    assert_includes @output.string, "foreground and background commands"
    assert_includes @output.string, "buffer.model_can_apply: false"
    assert_equal 0o600, File.stat(@store_path).mode & 0o777 unless Rubik::Platform.windows?
  end

  def test_existing_trust_skips_prompt
    Rubik::CLI::WorkspaceTrust.trust!(@workspace, store_path: @store_path)

    assert_equal true, authorize(choice: :unexpected)
    assert_empty @output.string
  end

  def test_declining_workspace_trust_exits_nonzero_for_scripted_callers
    root = File.expand_path("../..", __dir__)

    Dir.mktmpdir("rubik_trust_exit") do |dir|
      preload = File.join(dir, "deny_trust.rb")
      File.write(preload, <<~RUBY)
        require "rubik/cli/workspace_trust"
        class Rubik::CLI::WorkspaceTrust
          def self.authorize!(**) = false
        end
      RUBY
      _out, _err, status = Open3.capture3(
        RbConfig.ruby, "-I#{File.join(root, 'lib')}", "-r#{preload}", "bin/rubik", chdir: root
      )

      assert_equal 1, status.exitstatus, "declined trust must differ from a completed run"
    end
  end

  def test_script_mode_requires_workspace_trust
    root = File.expand_path("../..", __dir__)

    Dir.mktmpdir("rubik_trust_script") do |dir|
      script = File.join(dir, "script.txt")
      File.write(script, "!quit\n")
      preload = File.join(dir, "deny_trust.rb")
      File.write(preload, <<~RUBY)
        require "rubik/cli/workspace_trust"
        class Rubik::CLI::WorkspaceTrust
          def self.authorize!(**) = false
        end
      RUBY
      _out, _err, status = Open3.capture3(
        RbConfig.ruby, "-I#{File.join(root, 'lib')}", "-r#{preload}", "bin/rubik", "--script", script, chdir: root
      )

      assert_equal 1, status.exitstatus, "--script must not bypass workspace trust"
    end
  end

  def test_missing_script_exits_before_shell_boot
    root = File.expand_path("../..", __dir__)

    Dir.mktmpdir("rubik_missing_script") do |dir|
      missing = File.join(dir, "does_not_exist.txt")
      preload = File.join(dir, "guard_shell.rb")
      File.write(preload, <<~RUBY)
        require "rubik/cli/workspace_trust"
        require "rubik/repl/shell"
        class Rubik::CLI::WorkspaceTrust
          def self.authorize!(**) = true
        end
        class Rubik::REPL::Shell
          def initialize(*)
            raise "Shell.new must not run for a missing script"
          end
        end
      RUBY
      _out, err, status = Open3.capture3(
        RbConfig.ruby, "-I#{File.join(root, 'lib')}", "-r#{preload}", "bin/rubik", "--script", missing, chdir: root
      )

      assert_equal 1, status.exitstatus
      assert_includes err, "Script file not found"
    end
  end

  private

  def authorize(choice:, interactive: true)
    prompt = PromptDouble.new(choice)
    Rubik::UI::Capability.stub(:interactive?, interactive) do
      TTY::Prompt.stub(:new, prompt) do
        Rubik::CLI::WorkspaceTrust.authorize!(
          workspace: @workspace,
          input: StringIO.new,
          output: @output,
          store_path: @store_path
        )
      end
    end
  end
end
