# frozen_string_literal: true

require_relative "../models"

module Rubik
  module Security
    module Classifier
      module Matcher
        module Options
          def self.classify_options(argv, command_def)
            state = {
              known: [], unknown: [], overrides: [], risk_overrides: [],
              directories: [], delegations: [], positional: [], present_flags: [],
              floor_overrides: [], floor_risk_overrides: []
            }
            options = command_def.options
            stop_at_first_pos = stop_at_first_positional?(command_def)

            i = 0
            while i < argv.size
              token = argv[i]
              if token == "--"
                state[:positional].concat(argv[i..])
                break
              end

              unless token.start_with?("-")
                if stop_at_first_pos
                  i += command_def.delegates_to.skip_leading_positionals
                  state[:positional].concat(argv[i..])
                  break
                end
                state[:positional] << token
                i += 1
                next
              end

              i = classify_option_token(token, argv, i, options, state)
            end

            ArgvAnalysis.new(**state)
          end

          def self.stop_at_first_positional?(command_def)
            command_def.delegates_to && [
              DelegationMode::REST_ARE_ARGV,
              DelegationMode::ARGS_ARE_EXPRESSION
            ].include?(command_def.delegates_to.mode)
          end

          def self.classify_option_token(token, argv, idx, options, state)
            return handle_long_equals_option(token, idx, options, state) if token.start_with?("--") && token.include?("=")
            return handle_long_option(token, argv, idx, options, state) if token.start_with?("--")
            return handle_exact_option(token, argv, idx, options[token], state) if options[token]

            if token.length >= 2 && token[0] == "-" && token[1] != "-"
              next_i = handle_short_option(token, argv, idx, options, state)
              return next_i if next_i

              record_unknown_short_cluster(token, options, state)
              return idx + 1
            end

            state[:unknown] << token
            state[:present_flags] << token
            idx + 1
          end

          def self.record_option_hit(state, token, flag_key, opt_def)
            state[:known] << token
            state[:present_flags] << flag_key
            state[:overrides] << [flag_key, opt_def.overrides] if opt_def.overrides
            state[:risk_overrides] << [flag_key, opt_def.risk] if opt_def.risk
          end

          def self.handle_long_equals_option(token, idx, options, state)
            key, value = token.split("=", 2)
            opt_def = options[key]
            if opt_def
              record_option_hit(state, token, key, opt_def)
              state[:directories] << value if opt_def.captures_directory
              if opt_def.delegates_to
                if opt_def.delegates_to.mode == DelegationMode::TERMINATED_ARGV
                  state[:delegations] << [key, opt_def.delegates_to, [value]]
                else
                  record_delegation_floor(key, opt_def.delegates_to, state)
                end
              end
            else
              state[:unknown] << token
              state[:present_flags] << key
            end
            idx + 1
          end

          def self.handle_long_option(token, argv, idx, options, state)
            opt_def = options[token]
            return handle_exact_option(token, argv, idx, opt_def, state) if opt_def

            state[:unknown] << token
            state[:present_flags] << token
            idx + 1
          end

          def self.handle_exact_option(token, argv, idx, opt_def, state, flag_key: token)
            record_option_hit(state, token, flag_key, opt_def)
            if opt_def.delegates_to
              del_tokens = extract_delegation_tokens(argv, idx, opt_def.delegates_to)
              state[:delegations] << [token, opt_def.delegates_to, del_tokens]
              return skip_delegation_tokens(argv, idx, opt_def.delegates_to)
            end
            if opt_def.takes_value && idx + 1 < argv.size
              idx += 1
              value = argv[idx]
              state[:known] << value
              state[:directories] << value if opt_def.captures_directory
            end
            idx + 1
          end

          def self.handle_short_option(token, argv, idx, options, state)
            short_flag = "-#{token[1]}"
            opt_def = options[short_flag]
            return nil unless opt_def

            if opt_def.takes_value && token.length > 2
              record_option_hit(state, token, short_flag, opt_def)
              state[:directories] << token[2..] if opt_def.captures_directory
              return idx + 1
            end

            if !opt_def.takes_value && token.length > 2
              parsed = parse_combined(token, options, argv, idx)
              return nil unless parsed

              p_flags, p_overrides, p_risk_overrides, p_directories, p_delegations, next_i = parsed
              state[:known] << token
              state[:present_flags].concat(p_flags)
              state[:overrides].concat(p_overrides)
              state[:risk_overrides].concat(p_risk_overrides)
              state[:directories].concat(p_directories)
              state[:delegations].concat(p_delegations)
              return next_i
            end

            handle_exact_option(token, argv, idx, opt_def, state, flag_key: short_flag)
          end

          # Unknown short clusters stay whole in `unknown`; known flags inside
          # the cluster may only escalate via floor overrides (never downgrade).
          def self.record_unknown_short_cluster(token, options, state)
            state[:unknown] << token
            state[:present_flags] << token
            collect_floor_overrides(token, options, state)
          end

          def self.record_delegation_floor(flag, delegation, state)
            floor_class = Classification.max_severity(
              Classification::UNKNOWN, delegation.min_classification
            )
            state[:floor_overrides] << [flag, floor_class]
            state[:floor_risk_overrides] << [flag, Risk::HIGH]
          end

          def self.collect_floor_overrides(token, options, state)
            (1...token.length).each do |j|
              char_flag = "-#{token[j]}"
              char_def = options[char_flag]
              next unless char_def

              state[:floor_overrides] << [char_flag, char_def.overrides] if char_def.overrides
              state[:floor_risk_overrides] << [char_flag, char_def.risk] if char_def.risk
              if char_def.delegates_to
                record_delegation_floor(char_flag, char_def.delegates_to, state)
                break
              end
              break if char_def.takes_value
            end
          end

          def self.parse_combined(token, options, argv, idx)
            p_flags = []
            p_overrides = []
            p_risk_overrides = []
            p_directories = []
            p_delegations = []
            curr_idx = idx + 1

            (1...token.length).each do |j|
              char_flag = "-#{token[j]}"
              char_def = options[char_flag]
              return nil unless char_def

              p_flags << char_flag
              p_overrides << [char_flag, char_def.overrides] if char_def.overrides
              p_risk_overrides << [char_flag, char_def.risk] if char_def.risk

              if char_def.delegates_to
                return nil unless char_def.delegates_to.mode == DelegationMode::TERMINATED_ARGV

                rem = token[(j + 1)..]
                if rem && !rem.empty?
                  p_delegations << [char_flag, char_def.delegates_to, [rem]]
                else
                  del_tokens = extract_delegation_tokens(argv, idx, char_def.delegates_to)
                  p_delegations << [char_flag, char_def.delegates_to, del_tokens]
                  curr_idx = skip_delegation_tokens(argv, idx, char_def.delegates_to)
                end
                break
              end

              next unless char_def.takes_value

              rem = token[(j + 1)..]
              if rem && !rem.empty?
                p_directories << rem if char_def.captures_directory
              elsif curr_idx < argv.size
                val = argv[curr_idx]
                curr_idx += 1
                p_directories << val if char_def.captures_directory
              end
              break
            end

            [p_flags, p_overrides, p_risk_overrides, p_directories, p_delegations, curr_idx]
          end

          def self.terminator?(token, terminator)
            return false if terminator.nil?
            return true if token == terminator

            token == "\\#{terminator}"
          end

          # A placeholder_terminator (e.g. find -exec/-execdir's "+") terminates
          # only when it immediately follows a literal "{}" argument.
          def self.terminator_at?(argv, index, option_index, delegation)
            token = argv[index]
            return true if terminator?(token, delegation.terminator)
            return false unless delegation.placeholder_terminator && index > option_index + 1

            argv[index - 1] == "{}" && terminator?(token, delegation.placeholder_terminator)
          end

          def self.delegation_terminator_index(argv, option_index, delegation)
            i = option_index + 1
            while i < argv.size
              return i if terminator_at?(argv, i, option_index, delegation)

              i += 1
            end
            nil
          end

          def self.extract_delegation_tokens(argv, option_index, delegation)
            return [] unless delegation.mode == DelegationMode::TERMINATED_ARGV

            term_idx = delegation_terminator_index(argv, option_index, delegation)
            argv[(option_index + 1)...(term_idx || argv.size)] || []
          end

          def self.skip_delegation_tokens(argv, option_index, delegation)
            return option_index + 1 unless delegation.mode == DelegationMode::TERMINATED_ARGV

            term_idx = delegation_terminator_index(argv, option_index, delegation)
            term_idx ? term_idx + 1 : argv.size
          end

          private_class_method :stop_at_first_positional?, :classify_option_token, :record_option_hit,
                               :handle_long_equals_option, :handle_long_option, :handle_exact_option,
                               :handle_short_option, :record_unknown_short_cluster, :record_delegation_floor,
                               :collect_floor_overrides, :parse_combined, :terminator?,
                               :terminator_at?, :delegation_terminator_index,
                               :extract_delegation_tokens, :skip_delegation_tokens
        end
      end
    end
  end
end
