# frozen_string_literal: true

require "monitor"
require_relative "log"
require_relative "config/coercion"
require_relative "config/defaults"
require_relative "config/deep_ops"
require_relative "config/store"
require_relative "config/yaml_scalar"
require_relative "config/model_catalog"
require_relative "config/pruner"
require_relative "config/schema"
require_relative "config/env_loader"
require_relative "config/secret_policy"
require_relative "config/scoped"

module Rubik
  class Config
    include Defaults
    include Coercion
    include DeepOps
    include Store
    include ModelCatalog
    include SecretPolicy

    DEFAULT_CONFIG = Defaults::DEFAULT_CONFIG
    SENSITIVE_PROJECT_CONFIG_KEYS = DeepOps::SENSITIVE_PROJECT_CONFIG_KEYS
    OPERATOR_ONLY_CONFIG_PREFIXES = DeepOps::OPERATOR_ONLY_CONFIG_PREFIXES

    def self.operator_only_config_key?(key) = DeepOps.operator_only_config_key?(key)

    attr_reader :data, :warnings, :root_dir, :home_dir,
                :defaults_layer, :global_layer, :project_layer, :env_layer, :session_layer
    attr_accessor :event_bus

    def initialize(root_dir: Dir.pwd, home_dir: nil)
      @monitor = Monitor.new
      @root_dir = File.expand_path(root_dir)
      effective_home = home_dir || (Rubik.const_defined?(:Platform) ? Rubik::Platform.home_dir : (ENV["USERPROFILE"] || ENV["HOME"] || "."))
      @home_dir = File.expand_path(effective_home)
      @warnings = []
      @stores = {}
      @listeners = []
      @event_bus = nil
      @session_layer = {}
      @defaults_layer = deep_dup(DEFAULT_CONFIG)
      @global_layer = @project_layer = @env_layer = {}
      ensure_rubik_directories
      @data = load_merged_config
    end

    def on_change(prefix = nil, &block)
      return proc {} unless block_given?

      @monitor.synchronize do
        norm_prefix = prefix&.to_s&.sub(/\.\z/, "")
        entry = { prefix: norm_prefix, callback: block }
        @listeners << entry
        proc do
          @monitor.synchronize { @listeners.delete(entry) }
        end
      end
    end

    # Retrieves a configuration value by dot-separated key path.
    def fetch(key, default = nil)
      @monitor.synchronize do
        keys = key.to_s.split(".")
        value = keys.reduce(@data) do |acc, k|
          return default unless acc.is_a?(Hash) && acc.key?(k)

          acc[k]
        end
        deep_dup(value)
      end
    end

    def [](key)
      fetch(key)
    end

    # Sets a configuration value at a dot-separated key path, optionally
    # persisting to disk. Returns the persist outcome — {ok: true, path:,
    # scope:} after a disk write, {ok: true} for session-only changes,
    # {ok: false, error:, reason: :persist_failed} when the write failed —
    # so callers report honestly instead of assuming success.
    def set(key, value, persist: nil)
      res, old_val, new_val = @monitor.synchronize do
        old_val = fetch(key)
        typed_val = normalize_value(key, value)

        policy = guard_secret_write(key, typed_val, persist)
        return { ok: false, error: policy[:block], reason: :policy_blocked } if policy&.key?(:block)

        typed_val = policy[:typed_val] if policy&.key?(:typed_val)

        deep_set_key(@data, key, typed_val)

        if persisting?(persist)
          scope_sym = persist.to_s.downcase.to_sym == :project ? :project : :global
          layer = scope_sym == :project ? (@project_layer ||= {}) : (@global_layer ||= {})
          deep_set_key(layer, key, typed_val)
        else
          @session_layer ||= {}
          deep_set_key(@session_layer, key, typed_val)
        end

        res = persisting?(persist) ? persist_result(save!(persist)) : { ok: true }
        res[:reason] = :persist_failed unless res[:ok]
        res[:secret] = policy[:info] if policy&.key?(:info)
        [res, old_val, typed_val]
      end
      # Outside @monitor (#623); concurrent notifications may reorder — serializing them would reintroduce the deadlock.
      notify_change(key, new_val, old_val) if old_val != new_val
      res
    end

    # Sets a temporary configuration change within a Context lifecycle (AGENTS.md Ω).
    # When ctx is disposed, the inverse restores the prior configuration value.
    def set_revertible(ctx, key, new_val)
      old_val = @monitor.synchronize { fetch(key) }
      set(key, new_val, persist: nil)
      return unless ctx.respond_to?(:on_dispose)

      ctx.on_dispose { old_val.nil? ? delete(key, persist: nil) : set(key, old_val, persist: nil) }
    end

    # Creates an isolated, scoped child configuration (AGENTS.md Unified Context).
    # Reads fall back to parent; writes modify only the child; persistence is fail-closed.
    def extend(overrides = {})
      Scoped.new(self, overrides)
    end

    # Removes the dot-path key from configuration, persisting like set.
    # Deleting an absent key is a successful no-op. Returns the persist
    # outcome (see set); notifies listeners on change.
    def delete(key, persist: nil)
      res, old_val, new_val = @monitor.synchronize do
        old_val = fetch(key)
        blocked = deep_delete(@data, key) == :blocked
        return { ok: false, error: "cannot delete '#{key}': path traverses a non-hash value" } if blocked

        if persisting?(persist)
          scope_sym = persist.to_s.downcase.to_sym == :project ? :project : :global
          layer = scope_sym == :project ? @project_layer : @global_layer
          deep_delete(layer, key) if layer.is_a?(Hash)
        elsif @session_layer.is_a?(Hash)
          deep_delete(@session_layer, key)
        end

        recompute_data!

        res = persisting?(persist) ? persist_result(save!(persist, deletions: [key])) : { ok: true }
        res[:reason] = :persist_failed unless res[:ok]

        new_val = fetch(key)
        cleanup_stored_secret(key, res, persist, old_val: old_val)
        [res, old_val, new_val]
      end
      if old_val != new_val
        notify_change(key, new_val, old_val)
        @event_bus&.emit(:config_deleted, key: key.to_s, old_val: redact_secret_value(key, old_val))
      end
      res
    end

    # True only for scopes save! writes to disk; nil/false/:session/"session"/
    # "none" (downcased — save! itself is case-sensitive, this is not) never
    # touch disk. Public so consumers wiring persist guards agree with Config.
    def persisting?(scope)
      return false if scope.nil? || scope == false

      !["session", "none"].include?(scope.to_s.downcase)
    end

    def parse_scalar_value(val)
      return val unless val.is_a?(String)

      trimmed = val.strip
      case trimmed.downcase
      when "true" then true
      when "false" then false
      when "nil", "null" then nil
      else
        if (trimmed.start_with?("[") && trimmed.end_with?("]")) || (trimmed.start_with?("{") && trimmed.end_with?("}"))
          parsed = YamlScalar.parse_collection(trimmed)
          return parsed if parsed
        end

        if trimmed =~ /^-?\d+$/
          trimmed.to_i
        elsif trimmed =~ /^-?\d+\.\d+$/
          trimmed.to_f
        else
          val
        end
      end
    end

    def model_spec(role = :default)
      role_str = role.to_s.downcase
      spec = fetch("models.#{role_str}")
      return spec if spec.is_a?(Hash) && spec["provider"] && spec["name"]

      {
        "provider" => fetch("model.provider", "ollama"),
        "name" => fetch("model.name", "qwen2.5-coder:7b"),
        "endpoint" => fetch("model.endpoint") || fetch("model.host", "http://localhost:11434")
      }
    end

    def verbosity
      fetch("ui.verbosity") || fetch("agent.verbosity", "normal")
    end

    def verbosity_level
      case verbosity.to_s.downcase.strip
      when "quiet", "0" then 0
      when "verbose", "2" then 2
      when "debug", "trace", "3" then 3
      else 1
      end
    end

    private

    # Sets several dotted keys in one monitor hold and one disk save. Used
    # when two storage shapes must agree on disk (a default model spec and
    # its legacy "model" alias). All keys are validated before any mutation,
    # so a blocked/failed later key cannot leave a partial in-memory update.
    def set_many(pairs, persist: nil)
      changes = []
      res = @monitor.synchronize do
        entries = pairs.map do |key, value|
          typed_val = normalize_value(key, value)
          policy = guard_secret_write(key, typed_val, persist)
          return { ok: false, error: policy[:block], reason: :policy_blocked } if policy&.key?(:block)

          typed_val = policy[:typed_val] if policy&.key?(:typed_val)
          [key, typed_val]
        end

        layer = if persisting?(persist)
                  persist.to_s.downcase.to_sym == :project ? (@project_layer ||= {}) : (@global_layer ||= {})
                else
                  @session_layer ||= {}
                end

        entries.each do |key, typed_val|
          old_val = fetch(key)
          deep_set_key(@data, key, typed_val)
          deep_set_key(layer, key, typed_val)
          changes << [key, typed_val, old_val]
        end

        result = persisting?(persist) ? persist_result(save!(persist)) : { ok: true }
        result[:reason] = :persist_failed unless result[:ok]
        result
      end
      changes.each { |key, new_val, old_val| notify_change(key, new_val, old_val) if old_val != new_val }
      res
    end

    # save! returns itself for no-write scopes; persist outcomes are hashes.
    def persist_result(res)
      res.is_a?(Hash) ? res : { ok: true }
    end

    def notify_change(key, new_val, old_val)
      key_str = key.to_s
      listeners = @monitor.synchronize { @listeners.dup }
      listeners.each do |entry|
        prefix = entry[:prefix]
        matches = prefix.nil? || prefix.empty? || key_str == prefix || key_str.start_with?("#{prefix}.")
        next unless matches

        begin
          entry[:callback].call(key_str, new_val, old_val)
        rescue StandardError => e
          # A listener error may quote a nested secret even on a non-secret key (#622).
          error_text = secret_key?(key_str) ? SecretPolicy::REDACTED_VALUE : Rubik::Security::Redactor.redact(e.message.to_s)
          Rubik::Log.warn(:config, "Config listener failed for '#{key_str}': #{error_text}")
          @event_bus&.emit(:config_listener_error, key: key_str, error: error_text)
        end
      end
      safe_new = redact_secret_value(key_str, new_val)
      safe_old = redact_secret_value(key_str, old_val)
      @event_bus&.emit(:config_changed, key: key_str, value: safe_new, old_val: safe_old)
    end

    def recompute_data!
      merged = deep_dup(@defaults_layer || DEFAULT_CONFIG)
      [@global_layer, @project_layer, @env_layer, @session_layer].each do |layer|
        next unless layer.is_a?(Hash)

        merged = deep_merge(merged, layer)
        # Replace complete specs after each layer so higher-precedence layers
        # (env/session) still win, while a stale endpoint from a lower layer
        # is not inherited.
        replace_complete_model_specs!(merged, layer)
      end

      @data = merged
    end

    def load_merged_config
      @defaults_layer = deep_dup(DEFAULT_CONFIG)
      @global_layer = load_yaml(global_config_path)
      @global_layer = {} unless @global_layer.is_a?(Hash)
      sanitize_file_layer!(@global_layer, @warnings)
      @project_layer = load_yaml(project_config_path)
      @project_layer = {} unless @project_layer.is_a?(Hash)
      sanitize_file_layer!(@project_layer, @warnings)

      if @project_layer.any? && defined?(Rubik::CLI::WorkspaceTrust) && !Rubik::CLI::WorkspaceTrust.trusted?(@root_dir)
        @project_layer = filter_untrusted_project_config(@project_layer)
      end

      @env_layer = validate_env_layer!(EnvLoader.load_env(ENV, DEFAULT_CONFIG, @warnings), @warnings)
      @session_layer = {}

      warn_plaintext_project_secrets

      recompute_data!
      validate_schema(@data)
      @data
    end
  end
end
