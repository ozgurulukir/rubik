# frozen_string_literal: true

require_relative "../test_helper"
require "stringio"

# Input boundaries for the self-evolution tools (issue #683): a handler that
# raises a bare Exception must not spoof a pre-flight pass, and names/flags
# that diverge between the live registry and the persisted file must be
# refused before any eval or write.
class TestSynthesisInputHardening < Minitest::Test
  def setup
    @temp_dir = Dir.mktmpdir("rubik_synthesis_hardening")
    @home_dir = Dir.mktmpdir("rubik_synthesis_hardening_home")
    @overlay = Rubik::Runtime::OverlayStorage.new(root_dir: @temp_dir, home_dir: @home_dir)
    @guard = Rubik::Security::Guard.new
    @shell = Rubik::REPL::Shell.new(buffer_manager: Rubik::Buffer::Manager.new(root_dir: @temp_dir), output: StringIO.new)
  end

  def teardown
    remove_temp_dir(@temp_dir)
    remove_temp_dir(@home_dir)
  end

  def test_preflight_reports_uncaught_exception_as_failure
    code = '->(args) { puts %q({"ok":true}); raise Exception, "b" }'

    result = Rubik::Tools::PreflightRunner.run(code, {}, mode: :tool, guard: @guard)

    assert_kind_of String, result
    assert_includes result, "Exception: b"
  end

  def test_synthesize_command_refuses_name_that_would_diverge_on_disk
    tool = Rubik::Tools::SynthesizeCommandTool.new(@shell, @overlay, @guard)

    result = tool.execute("name" => "foo-bar", "code" => "->(args) { 1 }", "scope" => "project")

    assert_predicate result, :error?
    assert_includes result, "Invalid command name"
    refute @shell.commands.key?("foo-bar")
    refute File.exist?(File.join(@overlay.project_commands_dir, "foo_bar.rb"))
  end

  def test_synthesize_command_accepts_colon_names_used_by_storage
    tool = Rubik::Tools::SynthesizeCommandTool.new(@shell, @overlay, @guard)

    result = tool.execute("name" => "ns:action", "code" => "->(args) { 1 }", "scope" => "project")

    refute_includes result.to_s, "Invalid"
    assert @shell.commands.key?("ns:action")
  end

  def test_synthesize_command_refuses_unknown_scope
    tool = Rubik::Tools::SynthesizeCommandTool.new(@shell, @overlay, @guard)

    result = tool.execute("name" => "projekt", "code" => "->(args) { 1 }", "scope" => "projekt")

    assert_predicate result, :error?
    assert_includes result, "Invalid scope"
    refute @shell.commands.key?("projekt")
  end

  def test_repair_runtime_service_rejects_dotted_language_before_persistence
    tool = Rubik::Tools::RepairRuntimeTool.new

    result = tool.execute("target" => "test_runner", "language_or_type" => "a.b", "proposed_command" => "true")

    assert_predicate result, :error?
    assert_includes result, "Invalid language_or_type"
  end

  def test_repair_runtime_service_accepts_a_versioned_command_name
    tool = Rubik::Tools::RepairRuntimeTool.new

    result = tool.execute("target" => "command", "language_or_type" => "python3.12",
                          "proposed_command" => "true", "auto_probe" => false)

    refute_includes result, "Invalid language_or_type",
                    "a command target names a binary; a version dot must be accepted"
  end

  def test_ask_question_rejects_string_multi_select_flag
    tool = Rubik::Tools::AskQuestionTool.new

    result = tool.send(:validate_question, {
                         "question" => "Pick one", "options" => ["a", "b"], "is_multi_select" => "false"
                       }, index: 1)

    assert_predicate result, :error?
    assert_includes result, "is_multi_select must be true or false"
  end

  def test_ask_question_accepts_boolean_multi_select_flag
    tool = Rubik::Tools::AskQuestionTool.new

    result = tool.send(:validate_question, {
                         "question" => "Pick one", "options" => ["a", "b"], "is_multi_select" => true
                       }, index: 1)

    assert_equal true, result[:is_multi]
  end

  def test_synthesize_tool_rejects_non_object_params_schema
    tool = Rubik::Tools::SynthesizeToolTool.new(nil, @overlay, @guard)

    hash_res = tool.execute("name" => "bad_type", "description" => "d", "code" => "->(a) { 1 }",
                            "params_schema" => { "type" => "array", "items" => { "type" => "string" } })
    assert_predicate hash_res, :error?
    assert_includes hash_res, "must be 'object'"

    json_res = tool.execute("name" => "bad_type_json", "description" => "d", "code" => "->(a) { 1 }",
                            "params_schema" => '{"type":"string"}')
    assert_predicate json_res, :error?
    assert_includes json_res, "must be 'object'"
  end

  def test_synthesize_tool_rejects_ref_in_params_schema
    tool = Rubik::Tools::SynthesizeToolTool.new(nil, @overlay, @guard)

    res = tool.execute("name" => "ref_tool", "description" => "d", "code" => "->(a) { 1 }",
                       "params_schema" => { "type" => "object", "properties" => { "x" => { "$ref" => "#/defs/x" } } })
    assert_predicate res, :error?
    assert_includes res, "$ref"
  end

  def test_synthesize_tool_rejects_deeply_nested_params_schema
    tool = Rubik::Tools::SynthesizeToolTool.new(nil, @overlay, @guard)
    deep = { "type" => "string" }
    15.times { deep = { "type" => "object", "properties" => { "a" => deep } } }

    res = tool.execute("name" => "deep_tool", "description" => "d", "code" => "->(a) { 1 }",
                       "params_schema" => deep)
    assert_predicate res, :error?
    assert_includes res, "nesting depth"
  end

  def test_synthesize_tool_rejects_oversized_params_schema
    tool = Rubik::Tools::SynthesizeToolTool.new(nil, @overlay, @guard)
    props = (1..3000).to_h { |i| ["field_#{i}", { "type" => "string", "description" => "val #{i}" }] }

    res = tool.execute("name" => "huge_tool", "description" => "d", "code" => "->(a) { 1 }",
                       "params_schema" => { "type" => "object", "properties" => props })
    assert_predicate res, :error?
    assert_includes res, "maximum size"
  end

  def test_synthesize_tool_accepts_valid_object_params_schema
    tool = Rubik::Tools::SynthesizeToolTool.new(nil, @overlay, @guard)

    res = tool.execute("name" => "ok_schema", "description" => "d", "code" => "->(a) { a }",
                       "params_schema" => { type: "object", properties: { q: { type: "string" } } })
    refute_includes res.to_s, "params_schema"
  end
end
