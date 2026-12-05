# frozen_string_literal: true

require_relative "../test_helper"
require "stringio"

# Unsynthesize must never remove a live tool before the disk delete succeeds,
# and model-provided services must not shadow runtime coeffects (issue #683).
class TestUnsynthesizeAndServiceProvision < Minitest::Test
  def setup
    @temp_dir = Dir.mktmpdir("rubik_unsynthesize")
    @home_dir = Dir.mktmpdir("rubik_unsynthesize_home")
    @overlay = Rubik::Runtime::OverlayStorage.new(root_dir: @temp_dir, home_dir: @home_dir)
    @shell = Rubik::REPL::Shell.new(buffer_manager: Rubik::Buffer::Manager.new(root_dir: @temp_dir), output: StringIO.new)
    @registry = Rubik::Tools::Registry.new
    @manager = Rubik::Runtime::Manager.new
    @tool = Rubik::Tools::UnsynthesizeTool.new(@shell, @registry, @overlay, runtime_manager: @manager)
  end

  def teardown
    remove_temp_dir(@temp_dir)
    remove_temp_dir(@home_dir)
  end

  def test_unsynthesize_keeps_live_command_when_disk_delete_fails
    @shell.register_command("bar", description: "custom", custom: true) { "ok" }
    @overlay.save_command("bar", "->(args) { 'ok' }", scope: :project)
    path = File.join(@overlay.project_commands_dir, "bar.rb")
    File.write(File.join(@overlay.project_commands_dir, ".manifest.json"), "CORRUPT{{{")

    result = @tool.execute("name" => "bar", "kind" => "command", "scope" => "project")

    assert_predicate result, :error?
    assert_includes result, "Failed to delete command from disk"
    assert @shell.commands.key?("bar"), "the live registration must survive a failed disk delete"
    assert File.exist?(path), "the file must still be on disk"
  end

  def test_unsynthesize_keeps_live_tool_when_disk_delete_fails
    tool = Rubik::Tools::BaseTool.new(name: "bar", description: "custom")
    @registry.register(tool, origin: :overlay)
    @overlay.save_tool("bar", "->(args) { 'ok' }", scope: :project)
    path = File.join(@overlay.project_tools_dir, "bar.rb")
    File.write(File.join(@overlay.project_tools_dir, ".manifest.json"), "CORRUPT{{{")

    result = @tool.execute("name" => "bar", "kind" => "tool", "scope" => "project")

    assert_predicate result, :error?
    assert_includes result, "Failed to delete tool from disk"
    refute_nil @registry.get("bar"), "the live tool must survive a failed disk delete"
    assert File.exist?(path)
  end

  def test_unsynthesize_reports_nothing_to_delete_for_unknown_tool
    result = @tool.execute("name" => "does_not_exist", "kind" => "tool", "scope" => "project")

    assert_predicate result, :error?
    assert_includes result, "Nothing to delete: tool 'does_not_exist' is not registered"
  end

  def test_unsynthesize_reports_nothing_to_delete_for_unknown_command
    result = @tool.execute("name" => "does_not_exist", "kind" => "command", "scope" => "project")

    assert_predicate result, :error?
    assert_includes result, "Nothing to delete: command '!does_not_exist' is not registered"
  end

  def test_unsynthesize_deletes_an_overlay_only_tool
    @overlay.save_tool("ghost", "->(_args) { 'ok' }", scope: :project)
    path = File.join(@overlay.project_tools_dir, "ghost.rb")
    assert File.file?(path)

    result = @tool.execute("name" => "ghost", "kind" => "tool", "scope" => "project")

    assert_includes result, "Successfully deleted tool 'ghost'"
    refute File.exist?(path), "a disk-only synthesized tool must still be deletable"
  end

  def test_provide_service_refuses_reserved_coeffect_name
    @manager.provide(Rubik::Coeffects::CONTEXT_INDEX, Object.new)
    tool = Rubik::Tools::ProvideServiceTool.new(@manager)

    result = tool.execute("name" => "context_index", "value" => "oops")

    assert_predicate result, :error?
    assert_includes result, "reserved"
    assert_instance_of Object, @manager.context.get(Rubik::Coeffects::CONTEXT_INDEX)
  end

  def test_provide_service_refuses_to_overwrite_an_existing_service
    @manager.provide("custom_probe", "original")
    tool = Rubik::Tools::ProvideServiceTool.new(@manager)

    result = tool.execute("name" => "custom_probe", "value" => "overwritten")

    assert_predicate result, :error?
    assert_equal "original", @manager.context.get("custom_probe")
  end

  def test_provided_service_is_retracted_on_context_dispose
    tool = Rubik::Tools::ProvideServiceTool.new(@manager)

    result = tool.execute("name" => "custom_probe", "value" => "ok")

    assert_includes result, "Service 'custom_probe' provided"
    assert @manager.context.has?("custom_probe")
    @manager.dispose!
    refute @manager.context.has?("custom_probe"), "Context#provide owns the delete-inverse"
  end
end
