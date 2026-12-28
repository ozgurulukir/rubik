# frozen_string_literal: true

require "monitor"
require "yaml"
require_relative "../../log"
require_relative "models"
require_relative "pwsh_rules"

module Rubik
  module Security
    module Classifier
      class CommandDatabase
        include MonitorMixin

        ALIAS_FORBIDDEN_KEYS = [
          "classification", "bare_classification", "risk", "subcommands", "options", "global_options", "subcommand_mode", "delegates_to", "strict"
        ].freeze

        attr_reader :builtin_dir, :user_dir

        def self.default_commands_dir
          File.expand_path("commands", __dir__)
        end

        def self.user_commands_dir
          cfg = ENV["BASH_CLASSIFY_CONFIG_DIR"] || ENV.fetch("RUBIK_COMMAND_CONFIG_DIR", nil)
          return File.join(cfg, "commands") if cfg

          File.join(Dir.home, ".config", "rubik", "commands")
        end

        def initialize(builtin_dir: nil, user_dir: nil)
          super()
          @builtin_dir = builtin_dir || self.class.default_commands_dir
          @user_dir = user_dir || (File.directory?(self.class.user_commands_dir) ? self.class.user_commands_dir : nil)
          @files = {}
          @builtin_files = {}
          @user_files = {}
          @cache = {}

          index_dir(@builtin_dir, target: @builtin_files) if @builtin_dir && File.directory?(@builtin_dir)
          index_dir(@user_dir, target: @user_files) if @user_dir && File.directory?(@user_dir)
        end

        def reload!
          synchronize do
            @files.clear
            @builtin_files.clear
            @user_files.clear
            @cache.clear
            index_dir(@builtin_dir, target: @builtin_files) if @builtin_dir && File.directory?(@builtin_dir)
            index_dir(@user_dir, target: @user_files) if @user_dir && File.directory?(@user_dir)
          end
          self
        end

        def [](key, shell: nil)
          get(key, nil, shell: shell)
        end

        def get(key, default = nil, shell: nil)
          return default if key.nil?

          key_s = self.class.yaml_str(key)

          return PwshRules[key_s] if shell == :powershell && PwshRules.key?(key_s)

          synchronize do
            if @cache.key?(key_s)
              @cache[key_s]
            elsif @files.key?(key_s)
              cmd_def = load_guarded_command_def(key_s)
              @cache[key_s] = cmd_def
              cmd_def
            elsif PwshRules.key?(key_s)
              PwshRules[key_s]
            else
              default
            end
          end
        end

        def key?(key, shell: nil)
          return false if key.nil?

          key_s = self.class.yaml_str(key)
          return true if shell == :powershell && PwshRules.key?(key_s)

          synchronize { @cache.key?(key_s) || @files.key?(key_s) || PwshRules.key?(key_s) }
        end

        def resolve_alias(command_def)
          return command_def if command_def.nil? || command_def.alias_of.nil?

          target_name = command_def.alias_of
          target_def = get(target_name)
          raise ArgumentError, "#{command_def.command} aliases '#{target_name}' which is not in the database" unless target_def

          raise ArgumentError, "alias chain too deep: #{command_def.command} -> #{target_name} -> #{target_def.alias_of}" if target_def.alias_of

          target_def
        end

        def keys
          synchronize { (@files.keys + PwshRules.definitions.keys).uniq }
        end

        def size
          keys.size
        end

        def self.yaml_str(value)
          return "true" if value == true
          return "false" if value == false

          value.to_s
        end

        def self.load_command_file(yaml_file)
          data = YAML.safe_load_file(yaml_file, permitted_classes: [Symbol])
          raise ArgumentError, "Empty YAML file: #{yaml_file}" if data.nil?
          raise ArgumentError, "Expected a YAML mapping in #{yaml_file}" unless data.is_a?(Hash)

          command_name = yaml_str(data["command"] || File.basename(yaml_file, ".yaml"))
          parse_command_def(data, command_name)
        rescue StandardError => e
          raise ArgumentError, "Error loading #{yaml_file}: #{e.message}"
        end

        def self.parse_command_def(data, command_name, is_subcommand: false)
          raise ArgumentError, "command '#{command_name}': 'aliases' is only valid on subcommands; use alias_of" if data.key?("aliases") && !is_subcommand

          if data.key?("alias_of")
            conflicting = ALIAS_FORBIDDEN_KEYS & data.keys
            raise ArgumentError, "alias file for '#{command_name}' combines alias_of with: #{conflicting.join(', ')}" if conflicting.any?

            return CommandDef.new(command: command_name, alias_of: yaml_str(data["alias_of"]))
          end

          CommandDef.new(
            command: command_name,
            description: data["description"],
            aliases: parse_aliases(data["aliases"], command_name),
            classification: Classification.normalize(data["classification"]),
            bare_classification: Classification.normalize(data["bare_classification"]),
            risk: Risk.normalize(data["risk"]),
            global_options: parse_options(data["global_options"]),
            subcommands: parse_subcommands(data["subcommands"]),
            options: parse_options(data["options"]),
            strict: data.fetch("strict", true),
            subcommand_mode: data["subcommand_mode"] == "match_all" ? :match_all : :hierarchical,
            delegates_to: parse_delegation_config(data["delegates_to"])
          )
        end

        def self.parse_options(raw)
          return {} unless raw.is_a?(Hash)

          options = {}
          raw.each do |name, props|
            props = {} unless props.is_a?(Hash)
            aliases = (props["aliases"] || []).map { |a| yaml_str(a) }
            opt_def = OptionDef.new(
              takes_value: props.fetch("takes_value", false),
              aliases: aliases,
              overrides: Classification.normalize(props["overrides"]),
              risk: Risk.normalize(props["risk"]),
              captures_directory: props.fetch("captures_directory", false),
              delegates_to: parse_delegation_config(props["delegates_to"])
            )
            options[name] = opt_def
            aliases.each { |a| options[a] = opt_def }
          end
          options
        end

        def self.parse_aliases(raw, command_name)
          return [] if raw.nil?
          raise ArgumentError, "subcommand '#{command_name}': 'aliases' must be a list" unless raw.is_a?(Array)

          raw.map { |a| yaml_str(a) }
        end

        def self.parse_subcommands(raw)
          return {} unless raw.is_a?(Hash)

          subcommands = {}
          raw.each do |name, props|
            canonical = yaml_str(name)
            subcommands[canonical] = parse_command_def(props || {}, canonical, is_subcommand: true)
          end

          aliased_by = {}
          subcommands.dup.each do |canonical, definition|
            definition.aliases.each do |alias_name|
              raise ArgumentError, "subcommand '#{canonical}' declares alias '#{alias_name}' already a subcommand" if subcommands.key?(alias_name)
              raise ArgumentError, "alias '#{alias_name}' already declared by '#{aliased_by[alias_name]}'" if aliased_by.key?(alias_name)

              aliased_by[alias_name] = canonical
            end
          end

          aliased_by.each { |alias_name, canonical| subcommands[alias_name] = subcommands[canonical] }
          subcommands
        end

        def self.parse_delegation_config(raw)
          return nil unless raw.is_a?(Hash) && raw["mode"]

          DelegationConfig.new(
            mode: raw["mode"].to_sym,
            separator: raw["separator"],
            terminator: raw["terminator"],
            placeholder_terminator: raw["placeholder_terminator"],
            flag: raw["flag"],
            strip_assignments: raw.fetch("strip_assignments", false),
            skip_leading_positionals: raw.fetch("skip_leading_positionals", 0).to_i,
            min_classification: Classification.normalize(raw["min_classification"])
          )
        end

        private

        def index_dir(dir, target: nil)
          Dir.glob(File.join(dir, "*.yaml")).each do |path|
            stem = File.basename(path, ".yaml")
            @files[stem] = path
            target[stem] = path if target
          end
        end

        def load_guarded_command_def(key_s)
          user_path = @user_files[key_s]
          builtin_path = @builtin_files[key_s]
          return self.class.load_command_file(@files[key_s]) unless user_path && builtin_path

          builtin_def = self.class.load_command_file(builtin_path)
          user_def = self.class.load_command_file(user_path)
          if downgrades_builtin?(builtin_def, user_def)
            Rubik::Log.warn(:security, "User command YAML for '#{key_s}' attempts to downgrade builtin severity; keeping builtin definition")
            return builtin_def
          end

          user_def
        end

        # A user YAML may tighten or extend a builtin rule, but never weaken
        # any of its safety invariants (severity, strictness, option overrides,
        # delegation, or subcommand aggregation).
        def downgrades_builtin?(builtin_def, user_def)
          return true if user_def.alias_of && user_def.alias_of != builtin_def.alias_of
          return true if severity_lower?(builtin_def.classification, user_def.classification || Classification::UNKNOWN, Classification)
          return true if severity_lower?(builtin_def.bare_classification,
                                         user_def.bare_classification || user_def.classification || Classification::UNKNOWN,
                                         Classification)
          return true if severity_lower?(builtin_def.risk, user_def.risk || Risk::HIGH, Risk)
          return true if builtin_def.strict && !user_def.strict
          return true if builtin_def.subcommand_mode == SubcommandMode::MATCH_ALL && user_def.subcommand_mode != SubcommandMode::MATCH_ALL
          return true if delegation_weakened?(builtin_def.delegates_to, user_def.delegates_to)

          options_downgraded?(builtin_def, builtin_def.options, user_def.options) ||
            options_downgraded?(builtin_def, builtin_def.global_options, user_def.global_options) ||
            builtin_def.subcommands.any? do |name, b_sub|
              u_sub = user_def.subcommands[name]
              u_sub.nil? || downgrades_builtin?(b_sub, u_sub)
            end
        end

        def severity_lower?(builtin_level, user_level, scale)
          return false if builtin_level.nil?

          scale.severity(user_level) < scale.severity(builtin_level)
        end

        def delegation_weakened?(builtin_del, user_del)
          return false if builtin_del.nil?
          return true if user_del.nil?

          builtin_del.mode != user_del.mode ||
            builtin_del.separator != user_del.separator ||
            builtin_del.terminator != user_del.terminator ||
            builtin_del.placeholder_terminator != user_del.placeholder_terminator ||
            builtin_del.flag != user_del.flag ||
            (builtin_del.strip_assignments && !user_del.strip_assignments) ||
            user_del.skip_leading_positionals > builtin_del.skip_leading_positionals ||
            severity_lower?(builtin_del.min_classification, user_del.min_classification || Classification::READONLY, Classification)
        end

        # Only overrides that maintain or raise the command's base severity
        # (plus explicit risk/delegation/directory guards) are safety-critical:
        # dropping a `--help: READONLY` override on a LOCAL_EFFECTS command
        # tightens it, whereas dropping `-delete: DANGEROUS` on `find` weakens it.
        def options_downgraded?(builtin_def, builtin_options, user_options)
          base_severity = Classification.severity(builtin_def.classification)
          builtin_options.any? do |name, b_opt|
            u_opt = user_options[name]
            override = b_opt.overrides && Classification.severity(b_opt.overrides)
            if u_opt.nil?
              (override && override > base_severity) || b_opt.risk || b_opt.delegates_to || b_opt.captures_directory
            else
              user_override = u_opt.overrides || builtin_def.classification || Classification::UNKNOWN
              (override && override >= base_severity && Classification.severity(user_override) < override) ||
                severity_lower?(b_opt.risk, u_opt.risk || Risk::HIGH, Risk) ||
                (b_opt.captures_directory && !u_opt.captures_directory) ||
                delegation_weakened?(b_opt.delegates_to, u_opt.delegates_to)
            end
          end
        end
      end
    end
  end
end
