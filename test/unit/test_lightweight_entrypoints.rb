# frozen_string_literal: true

require_relative "../test_helper"
require "json"
require "open3"
require "rbconfig"

class TestLightweightEntrypoints < Minitest::Test
  LIB_DIR = File.expand_path("../../lib", __dir__)

  # Issue #1350: Every lightweight entrypoint pins both `max_files` and
  # `max_bytes` (total source bytes of loaded `lib/rubik/**/*.rb` files, set to
  # ~5% headroom above measured baseline) so single-file bloat cannot bypass
  # the file-count ratchet.
  ENTRYPOINT_FOOTPRINTS = {
    "rubik/ast" => {
      allowed: ["ast", "platform", "core"],
      forbidden: ["security", "tools", "repl", "orchestrator", "runtime", "lsp", "plugin", "buffer", "llm", "prompt"],
      max_files: 45,
      max_bytes: 238_000
    },
    "rubik/security" => {
      allowed: ["security", "ast", "platform", "core"],
      forbidden: ["storage", "buffer", "tools", "repl", "orchestrator", "llm", "prompt", "runtime", "lsp", "plugin", "ui"],
      # 55 -> 56: lib/rubik/platform/spawn.rb (issue #1307) is eagerly required by platform.rb,
      # which rubik/security transitively requires. Flat +1 -- spawn.rb pulls no new files.
      # 56 -> 57: lib/rubik/ast/parser_failure_cache.rb (issue #1330) is extracted from
      # treesitter_extractor.rb (required by security classifiers). Flat +1 -- pulls no new files.
      max_files: 57,
      max_bytes: 430_000
    },
    "rubik/config" => {
      allowed: ["config", "platform", "core"],
      forbidden: ["llm", "repl", "orchestrator", "tools", "prompt", "storage", "runtime", "buffer", "ui"],
      max_files: 40,
      max_bytes: 234_000
    },
    "rubik/buffer" => {
      allowed: ["buffer", "platform", "security", "core"],
      forbidden: ["llm", "repl", "orchestrator", "tools", "prompt", "storage", "runtime", "ui", "lsp", "plugin", "mcp"],
      max_files: 30,
      max_bytes: 180_000
    },
    "rubik/storage" => {
      forbidden: ["config", "llm", "security", "runtime", "tools", "orchestrator", "repl"],
      max_files: 65,
      max_bytes: 405_000
    },
    "rubik/prompt" => {
      allowed: ["prompt", "platform", "text", "core"],
      forbidden: ["llm", "buffer", "context", "sandbox", "orchestrator", "tools", "repl", "ui", "runtime", "storage", "session", "security", "mcp", "cli"],
      max_files: 40,
      max_bytes: 255_000
    },
    "rubik/session" => {
      allowed: ["session", "platform", "text", "core"],
      forbidden: ["llm", "prompt", "buffer", "context", "sandbox", "orchestrator", "tools", "repl", "ui", "runtime", "storage", "security", "mcp", "cli"],
      max_files: 30,
      max_bytes: 154_000
    },
    "rubik/transcript" => {
      allowed: ["transcript", "storage", "text", "platform", "core"],
      forbidden: ["llm", "config", "orchestrator", "tools", "repl", "ui", "prompt", "security", "buffer", "context", "runtime", "lsp", "plugin", "mcp"],
      max_files: 25,
      max_bytes: 145_000
    },
    "rubik/subagent_contract" => {
      allowed: ["subagent_contract", "text", "platform", "core"],
      forbidden: ["llm", "config", "orchestrator", "tools", "repl", "ui", "prompt", "security", "storage", "buffer", "context", "runtime", "lsp", "plugin", "mcp"],
      max_files: 50,
      max_bytes: 256_000
    },
    "rubik/shell_sync" => {
      allowed: ["core", "platform"],
      max_files: 15,
      max_bytes: 61_000
    },
    "rubik/api" => {
      # Issue #1375: versioned command/event contract only — no repl/, ui/,
      # orchestrator, runtime, tools or Reline. HeadlessCore is autoloaded.
      allowed: ["core"],
      forbidden: ["repl", "ui", "orchestrator", "runtime", "tools", "llm", "buffer", "config",
                  "storage", "security", "event_bus", "kernel"],
      max_files: 5,
      max_bytes: 12_000
    }
  }.transform_values { |spec| spec.transform_values(&:freeze).freeze }.freeze

  def test_ast_entrypoint_load_footprint
    assert_entrypoint_footprint("rubik/ast")
  end

  def test_security_entrypoint_load_footprint
    assert_entrypoint_footprint("rubik/security")
  end

  def test_config_entrypoint_load_footprint
    assert_entrypoint_footprint("rubik/config")
  end

  def test_buffer_entrypoint_load_footprint
    assert_entrypoint_footprint("rubik/buffer")
  end

  def test_storage_entrypoint_load_footprint
    assert_entrypoint_footprint("rubik/storage")
  end

  def test_prompt_entrypoint_load_footprint
    assert_entrypoint_footprint("rubik/prompt")
  end

  def test_session_entrypoint_load_footprint
    assert_entrypoint_footprint("rubik/session")
  end

  def test_transcript_entrypoint_load_footprint
    assert_entrypoint_footprint("rubik/transcript")
  end

  def test_subagent_contract_entrypoint_load_footprint
    assert_entrypoint_footprint("rubik/subagent_contract")
  end

  def test_shell_sync_entrypoint_load_footprint
    assert_entrypoint_footprint("rubik/shell_sync")
  end

  def test_api_entrypoint_load_footprint
    assert_entrypoint_footprint("rubik/api")
  end

  def test_entrypoint_footprint_fails_when_max_bytes_exceeded
    tight_spec = ENTRYPOINT_FOOTPRINTS.fetch("rubik/shell_sync").merge(max_bytes: 1)
    err = assert_raises(Minitest::Assertion) do
      assert_entrypoint_footprint("rubik/shell_sync", spec: tight_spec)
    end
    assert_match(%r{rubik/shell_sync loaded \d+ bytes \(ceiling: 1\)}, err.message)
  end

  private

  def assert_entrypoint_footprint(entrypoint, spec: ENTRYPOINT_FOOTPRINTS.fetch(entrypoint))
    loaded = loaded_rubik_files(entrypoint)
    components = loaded.map { |path| component_for(path) }.uniq

    if spec[:allowed]
      unexpected = components - spec[:allowed]

      assert_empty unexpected,
                   "#{entrypoint} loaded unexpected components: #{unexpected.inspect} (files: #{loaded.inspect})"
    end

    spec.fetch(:forbidden, []).each do |forbidden|
      leaked = loaded.select { |path| component_for(path) == forbidden }

      assert_empty leaked, "#{entrypoint} must not load forbidden component #{forbidden}: #{leaked.inspect}"
    end

    assert_operator loaded.size, :<=, spec.fetch(:max_files),
                    "#{entrypoint} loaded #{loaded.size} files (ceiling: #{spec[:max_files]})"

    total_bytes = loaded.sum { |path| File.size(File.join(LIB_DIR, "rubik", path)) }
    assert_operator total_bytes, :<=, spec.fetch(:max_bytes),
                    "#{entrypoint} loaded #{total_bytes} bytes (ceiling: #{spec[:max_bytes]})"
  end

  def loaded_rubik_files(entrypoint)
    script = <<~RUBY
      require "json"
      before = $LOADED_FEATURES.map { |path| File.expand_path(path) }
      require #{entrypoint.inspect}
      lib_prefix = File.expand_path("rubik", #{LIB_DIR.inspect}) + "/"
      loaded = ($LOADED_FEATURES.map { |path| File.expand_path(path) } - before)
        .select { |path| path.start_with?(lib_prefix) }
        .map { |path| path.delete_prefix(lib_prefix) }
      puts JSON.generate(loaded)
    RUBY

    stdout, stderr, status = Open3.capture3(RbConfig.ruby, "-I#{LIB_DIR}", "-e", script)

    assert_predicate status, :success?, "subprocess failed for #{entrypoint}: #{stderr}"
    JSON.parse(stdout)
  end

  def component_for(relative_path)
    return relative_path.split("/", 2).first if relative_path.include?("/")

    "core"
  end
end
