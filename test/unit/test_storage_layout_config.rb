# frozen_string_literal: true

require_relative "../test_helper"
require_relative "../../lib/rubik/storage/layout"
require_relative "../../lib/rubik/orchestrator/subagent/journal"
require_relative "../../lib/rubik/orchestrator/subagent/result_archive"
require_relative "../../lib/rubik/subagent_contract/goal_ledger/ledger"
require_relative "../../lib/rubik/subagent_contract/goal_ledger/observation_projection"
require_relative "../../lib/rubik/repl/pruner/service"

class TestStorageLayoutConfig < Minitest::Test
  Layout = Rubik::Storage::Layout

  def test_config_get_with_nil_config_returns_default
    assert_equal "default", Layout.config_get(nil, "some.key", "default")
    assert_nil Layout.config_get(nil, "some.key")
  end

  def test_config_get_with_flat_hash_key
    cfg = { "subagents.result_archive.page_chars" => 2000 }
    assert_equal 2000, Layout.config_get(cfg, "subagents.result_archive.page_chars", 4000)
  end

  def test_config_get_with_nested_hash_key
    cfg = { "subagents" => { "result_archive" => { "page_chars" => 3500 } } }
    assert_equal 3500, Layout.config_get(cfg, "subagents.result_archive.page_chars", 4000)
  end

  def test_config_get_preserves_boolean_false
    cfg_flat = { "feature.enabled" => false }
    assert_equal false, Layout.config_get(cfg_flat, "feature.enabled", true)

    cfg_nested = { "feature" => { "enabled" => false } }
    assert_equal false, Layout.config_get(cfg_nested, "feature.enabled", true)
  end

  def test_config_get_handles_non_hash_in_nested_path
    cfg = { "feature" => false }
    assert_equal "fallback", Layout.config_get(cfg, "feature.nested.setting", "fallback")
  end

  def test_config_get_with_duck_typed_fetch_object
    fetcher = Object.new
    def fetcher.fetch(key, default)
      key == "custom.key" ? "found_it" : default
    end

    assert_equal "found_it", Layout.config_get(fetcher, "custom.key", "miss")
    assert_equal "miss", Layout.config_get(fetcher, "other.key", "miss")
  end

  def test_converged_callers_read_through_config_get
    cfg = { "foo.bar" => 42, "nested" => { "baz" => 99 } }

    assert_equal 42, Rubik::Config.get(cfg, "foo.bar", 0)
    assert_equal 99, Rubik::Config.get(cfg, "nested.baz", 0)

    # The read seam has one home on Config: no caller may regrow a private
    # config_get shim that just re-delegates to Layout.config_get.
    [Rubik::Orchestrator::Subagent::Journal,
     Rubik::Orchestrator::Subagent::ResultArchive,
     Rubik::Orchestrator::GoalLedger::Ledger,
     Rubik::Orchestrator::GoalLedger::ObservationProjection,
     Rubik::REPL::Pruner::Service].each do |klass|
      refute klass.respond_to?(:config_get), "#{klass} must not re-grow a class-level config_get shim"
      refute klass.method_defined?(:config_get), "#{klass} must not re-grow a config_get shim"
      refute klass.private_method_defined?(:config_get), "#{klass} must not re-grow a private config_get shim"
    end
  end
end
