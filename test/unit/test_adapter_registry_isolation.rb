# frozen_string_literal: true

require_relative "../test_helper"

# Issue #675: the four JavaScript-family keys used to resolve to ONE mutable
# NodeAdapter, so configuring "typescript" silently reconfigured "node".
class TestAdapterRegistryIsolation < Minitest::Test
  def setup
    @registry = Rubik::Adapter::Registry.new
  end

  def test_javascript_family_keys_resolve_to_distinct_adapter_instances
    instances = ["node", "javascript", "typescript", "vue"].map { |key| @registry.get(key) }

    assert_equal 4, instances.map(&:object_id).uniq.size
    instances.each { |adapter| assert_kind_of Rubik::Adapter::NodeAdapter, adapter }
  end

  def test_configuring_typescript_does_not_change_node
    ts = @registry.get("typescript")
    node = @registry.get("node")

    ts.custom_test_cmd = "DUMMY-TS-TEST"
    ts.config = { "typescript" => true }

    assert_nil node.custom_test_cmd
    assert_nil node.config
  end

  def test_configuring_node_does_not_change_vue
    node = @registry.get("node")
    vue = @registry.get("vue")

    node.custom_format_cmd = "DUMMY-NODE-FMT"

    assert_nil vue.custom_format_cmd
  end
end
