# frozen_string_literal: true

require_relative "../test_helper"

# Issue #714: Store#put preserves fields omitted on update-by-id; replace:true
# restores the old full-replace contract. The storage tool must forward only
# supplied fields so its own defaults cannot wipe existing values.
class TestStorageStorePartialUpdate < Minitest::Test
  def setup
    @root = Dir.mktmpdir("rubik_storage_partial")
    @store = Rubik::Storage::Store.new(root: @root, project: "partial")
  end

  def teardown
    remove_temp_dir(@root)
  end

  def tool
    Rubik::Tools::StorageTool.new(@store, root_dir: @root)
  end

  def seed
    @store.put(type: "plan", title: "Original", body: "body v1", tags: ["a", "b"],
               links: { "goal" => "goal.1.abcdef0123456789" }, status: "draft", ref: "current")
  end

  def test_partial_update_by_id_preserves_omitted_fields_and_bumps_version
    created = seed
    updated = @store.put(type: "plan", id: created["id"], body: "body v2")

    assert_equal created["id"], updated["id"]
    assert_equal "Original", updated["title"]
    assert_equal "body v2", updated["body"]
    assert_equal ["a", "b"], updated["tags"]
    assert_equal({ "goal" => "goal.1.abcdef0123456789" }, updated["links"])
    assert_equal "draft", updated["status"]
    assert_equal 2, updated["version"]
    assert_equal created["id"], @store.refs["current"], "refs survive a partial update"
    refute_equal created["hash"], updated["hash"]
  end

  def test_title_only_update_keeps_every_other_field
    created = seed
    updated = @store.put(type: "plan", id: created["id"], title: "Renamed")

    assert_equal "Renamed", updated["title"]
    assert_equal "body v1", updated["body"]
    assert_equal ["a", "b"], updated["tags"]
    assert_equal({ "goal" => "goal.1.abcdef0123456789" }, updated["links"])
    assert_equal "draft", updated["status"]
    assert_equal 2, updated["version"]
  end

  def test_replace_true_resets_omitted_fields_to_defaults
    created = seed
    updated = @store.put(type: "plan", id: created["id"], title: "Replaced", replace: true)

    assert_equal "Replaced", updated["title"]
    assert_equal "", updated["body"]
    assert_equal [], updated["tags"]
    assert_equal({}, updated["links"])
    assert_equal "active", updated["status"]
    assert_equal 2, updated["version"]
  end

  def test_create_with_omitted_optionals_still_uses_defaults
    record = @store.put(type: "note", title: "fresh")

    assert_equal "", record["body"]
    assert_equal [], record["tags"]
    assert_equal({}, record["links"])
    assert_equal "active", record["status"]
    assert_equal 1, record["version"]
  end

  def test_replace_true_on_create_uses_defaults
    record = @store.put(type: "note", title: "fresh", body: "content", replace: true)

    assert_equal "content", record["body"]
    assert_equal [], record["tags"]
    assert_equal "active", record["status"]
  end

  def test_title_is_required_to_create_and_to_replace
    assert_raises(ArgumentError) { @store.put(type: "note") }
    assert_raises(ArgumentError) { @store.put(type: "note", title: "  ") }
    created = seed
    assert_raises(ArgumentError) { @store.put(type: "plan", id: created["id"], replace: true) }
    assert_raises(ArgumentError) { @store.put(type: "plan", id: created["id"], title: " ") }
  end

  def test_full_field_put_keeps_the_historical_full_replace_contract
    created = seed
    updated = @store.put(
      type: "plan", id: created["id"], title: "Full", body: "all fields",
      tags: ["z"], links: { "note" => "note.2.0123456789abcdef" }, status: "done"
    )

    assert_equal "Full", updated["title"]
    assert_equal "all fields", updated["body"]
    assert_equal ["z"], updated["tags"]
    assert_equal({ "note" => "note.2.0123456789abcdef" }, updated["links"])
    assert_equal "done", updated["status"]
  end

  def test_storage_tool_put_without_optional_args_preserves_existing_fields
    created = seed
    tool.execute({ "action" => "put", "type" => "plan", "id" => created["id"], "body" => "tool body" })

    record = @store.get(type: "plan", id: created["id"])
    assert_equal "Original", record["title"]
    assert_equal "tool body", record["body"]
    assert_equal ["a", "b"], record["tags"]
    assert_equal({ "goal" => "goal.1.abcdef0123456789" }, record["links"])
    assert_equal "draft", record["status"]
    assert_equal 2, record["version"]
  end

  def test_storage_tool_put_with_replace_true_resets_omitted_fields
    created = seed
    tool.execute({ "action" => "put", "type" => "plan", "id" => created["id"],
                   "title" => "Tool replaced", "replace" => true })

    record = @store.get(type: "plan", id: created["id"])
    assert_equal "Tool replaced", record["title"]
    assert_equal "", record["body"]
    assert_equal [], record["tags"]
    assert_equal({}, record["links"])
    assert_equal "active", record["status"]
  end

  def test_storage_tool_treats_string_true_as_replace
    created = seed
    tool.execute({ "action" => "put", "type" => "plan", "id" => created["id"],
                   "title" => "String replaced", "replace" => "true" })

    record = @store.get(type: "plan", id: created["id"])
    assert_equal "String replaced", record["title"]
    assert_equal "", record["body"]
    assert_equal [], record["tags"]
    assert_equal({}, record["links"])
    assert_equal "active", record["status"]
  end

  def test_storage_tool_rejects_an_unusable_replace_value
    created = seed
    out = tool.execute({ "action" => "put", "type" => "plan", "id" => created["id"],
                         "replace" => "yes" })

    assert out.error?, "an unusable replace value must be reported, not silently ignored"
    assert_includes out, "replace must be true or false"
    assert_equal "Original", @store.get(type: "plan", id: created["id"])["title"]
  end

  def test_storage_tool_does_not_treat_string_false_as_replace
    created = seed
    tool.execute({ "action" => "put", "type" => "plan", "id" => created["id"],
                   "body" => "kept", "replace" => "false" })

    record = @store.get(type: "plan", id: created["id"])
    assert_equal "kept", record["body"]
    assert_equal ["a", "b"], record["tags"], "the string 'false' must not trigger a reset"
    assert_equal "Original", record["title"]
  end
end
