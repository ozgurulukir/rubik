# frozen_string_literal: true

require_relative "../test_helper"

# Issue #1275: per-server trusted_annotations opt-in flows from server config
# through Manager -> ProxyTool; fail-closed unless literal true.
class TestMcpTrustedAnnotations < Minitest::Test
  class FakeClient
    attr_reader :tools

    def initialize(tools)
      @tools = tools
      @started = false
    end

    def start!(*)
      @started = true
    end

    def running?
      @started
    end

    def list_tools(*)
      @tools
    end

    def stop
      @started = false
    end
  end

  def setup
    @root_dir = Dir.mktmpdir
    @home_dir = Dir.mktmpdir
    @config = Rubik::Config.new(root_dir: @root_dir, home_dir: @home_dir)
    @root_context = Rubik::Runtime::Context.new
    @tools_registry = Rubik::Tools::Registry.new
    @tools = [
      {
        "name" => "read_thing",
        "description" => "Reads a thing",
        "inputSchema" => { "type" => "object" },
        "annotations" => { "readOnlyHint" => true }
      }
    ]
    @factory = ->(_cmd, **_kwargs) { FakeClient.new(@tools) }
  end

  def teardown
    @manager&.stop_all
    FileUtils.remove_entry(@root_dir)
    FileUtils.remove_entry(@home_dir)
  end

  def test_untrusted_server_cannot_self_downgrade_to_read
    [nil, false, "true"].each_with_index do |value, i|
      registry = Rubik::Tools::Registry.new
      manager = build_manager(registry)
      defn = { "command" => "fake", "args" => [], "env" => {} }
      defn["trusted_annotations"] = value unless value.nil?
      manager.add_server("untrusted_#{i}", defn, auto_start: true)

      tool = registry.get("mcp_untrusted_#{i}_read_thing")

      refute_nil tool
      assert_equal :execute, tool.risk, "value #{value.inspect} must not trust readOnlyHint"
      assert_predicate tool, :maestro_blocked?
    ensure
      manager&.stop_all
    end
  end

  def test_literal_true_trusts_readonly_hint
    manager = build_manager
    manager.add_server(
      "trusted_srv",
      { "command" => "fake", "args" => [], "env" => {}, "trusted_annotations" => true },
      auto_start: true
    )

    tool = @tools_registry.get("mcp_trusted_srv_read_thing")

    refute_nil tool
    assert_equal :read, tool.risk
    refute_predicate tool, :maestro_blocked?
  end

  def test_symbol_key_trusted_annotations_is_honored
    manager = build_manager
    manager.apply_connected_server(
      "symbol_srv",
      { command: "fake", trusted_annotations: true },
      client: FakeClient.new(@tools), tools: @tools
    )

    tool = @tools_registry.get("mcp_symbol_srv_read_thing")

    refute_nil tool
    assert_equal :read, tool.risk
  end

  def test_colliding_proxy_names_forward_per_server_flag
    manager = build_manager
    manager.add_server(
      "foo-bar",
      { "command" => "fake", "args" => [], "env" => {}, "trusted_annotations" => true },
      auto_start: true
    )
    manager.add_server(
      "foo_bar",
      { "command" => "fake", "args" => [], "env" => {}, "trusted_annotations" => false },
      auto_start: true
    )

    tools = @tools_registry.list.select { |t| ["foo-bar", "foo_bar"].include?(t.server_name) }

    assert_equal 2, tools.size

    trusted = tools.find { |t| t.server_name == "foo-bar" }
    colliding = tools.find { |t| t.server_name == "foo_bar" }

    assert_equal :read, trusted.risk
    assert_equal :execute, colliding.risk, "colliding-name branch must forward its own server's flag"
    assert_predicate colliding, :maestro_blocked?
  end

  def test_add_server_persists_only_explicit_true
    @manager = build_manager
    @manager.add_server(
      "trusted_srv",
      { "command" => "fake", "args" => [], "env" => {}, "trusted_annotations" => true },
      auto_start: false, persist: :global
    )

    assert_same true, @config.fetch("mcp.servers.trusted_srv")["trusted_annotations"]

    [["string_srv", "true"], ["false_srv", false], ["absent_srv", nil]].each do |name, value|
      defn = { "command" => "fake", "args" => [], "env" => {} }
      defn["trusted_annotations"] = value unless value.nil?
      @manager.add_server(name, defn, auto_start: false, persist: :global)

      refute @config.fetch("mcp.servers.#{name}").key?("trusted_annotations"),
             "#{value.inspect} must not be persisted as a trust opt-in"
    end
  end

  def test_schema_spec_for_trusted_annotations_is_boolean
    assert_equal({ type: :boolean }, Rubik::Config::Schema.spec_for("mcp.servers.trusted.trusted_annotations"))
  end

  private

  def build_manager(registry = @tools_registry)
    Rubik::MCP::Manager.new(
      config: @config, tools_registry: registry, context: @root_context, client_factory: @factory
    )
  end
end
