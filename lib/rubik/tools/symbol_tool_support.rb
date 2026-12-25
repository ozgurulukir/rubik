# frozen_string_literal: true

require_relative "output"
require_relative "diagnostic_reporter"
require_relative "../text/fuzzy_matcher"
require_relative "../text/truncator"

module Rubik
  module Tools
    module SymbolToolSupport
      def self.string_argument(args, primary, aliases: [], label: primary)
        return [nil, ToolOutput.error("Tool arguments must be an object.")] unless args.is_a?(Hash)

        values = [primary, *aliases].flat_map do |key|
          [key.to_s, key.to_sym].uniq.filter_map { |actual| args[actual] if args.key?(actual) }
        end
        values.compact!
        return [nil, nil] if values.empty?
        return [nil, ToolOutput.error("#{label} must be a string.")] unless values.all?(String)

        [values.first, nil]
      end

      def self.boolean_argument(args, key, label: key)
        return [nil, ToolOutput.error("Tool arguments must be an object.")] unless args.is_a?(Hash)

        values = [key.to_s, key.to_sym].uniq.filter_map { |actual| args[actual] if args.key?(actual) }
        values.compact!
        return [false, nil] if values.empty?
        return [nil, ToolOutput.error("#{label} must be a boolean.")] unless values.all? { |value| [true, false].include?(value) }

        [values.first, nil]
      end

      # Reads graph.warmup_status once so blocking output and trailing notice
      # cannot observe inconsistent states (issue #1108).
      def self.warmup_snapshot(graph)
        return { state: nil, blocking_output: nil, notice: "" } unless graph.respond_to?(:warmup_status)

        status = graph.warmup_status
        return { state: nil, blocking_output: nil, notice: "" } unless status

        state = status_value(status, :state)
        case state
        when :ready, "ready", nil
          { state: state, blocking_output: nil, notice: "" }
        when :warming, "warming"
          indexed = status_value(status, :indexed)
          total = status_value(status, :total)
          has_progress = indexed.is_a?(Numeric) && total.is_a?(Numeric)
          notice = if has_progress
                     "\n[Warming: #{indexed}/#{total} pending files indexed; results may be incomplete.]"
                   else
                     "\n[Warming: results may be incomplete.]"
                   end
          blocking = if graph_has_symbols?(graph)
                       nil
                     else
                       progress = has_progress ? " (#{indexed}/#{total} pending files indexed)" : ""
                       ToolOutput.error("AST index warming; retry this request shortly#{progress}.")
                     end
          { state: :warming, blocking_output: blocking, notice: notice }
        when :failed, "failed"
          {
            state: :failed,
            blocking_output: ToolOutput.error("AST index warmup failed; retry after running '!context scan'."),
            notice: "\n[Warming failed: results may be incomplete or stale.]"
          }
        else
          Rubik::Log.warn(:ast, "unknown AST warmup state: #{state.inspect}") if defined?(Rubik::Log)
          {
            state: state,
            blocking_output: nil,
            notice: "\n[Warming status unknown (#{state}); results may be incomplete.]"
          }
        end
      rescue StandardError => e
        Rubik::Log.warn(:ast, "warmup_snapshot failed: #{e.class}: #{e.message}") if defined?(Rubik::Log)
        { state: :error, blocking_output: nil, notice: "\n[Warming status unavailable; results may be incomplete.]" }
      end

      def self.warmup_output(graph)
        warmup_snapshot(graph)[:blocking_output]
      end

      def self.graph_has_symbols?(graph)
        return !graph.symbols_empty? if graph.respond_to?(:symbols_empty?)
        return false unless graph.respond_to?(:symbols)

        symbols = graph.symbols
        return false if symbols.nil?
        return false unless symbols.respond_to?(:empty?)

        !symbols.empty?
      rescue StandardError => e
        Rubik::Log.warn(:ast, "graph_has_symbols? failed: #{e.class}: #{e.message}") if defined?(Rubik::Log)
        false
      end

      def self.warmup_notice(graph)
        warmup_snapshot(graph)[:notice]
      end

      def self.apply_warmup_notice(output, notice)
        return output if notice.nil? || notice.empty?

        text = "#{output}#{notice}"
        if output.respond_to?(:error?) && output.error?
          ToolOutput.error(text)
        elsif output.respond_to?(:user_display?) && output.user_display?
          ToolOutput.display(text, stub: output.display_stub)
        elsif output.is_a?(ToolOutput)
          ToolOutput.ok(text)
        else
          text
        end
      end

      def self.with_warmup_notice(output, graph)
        apply_warmup_notice(output, warmup_notice(graph))
      end

      def self.status_value(status, key)
        return nil unless status.respond_to?(:key?)
        return status[key] if status.key?(key) && !status[key].nil?
        return status[key.to_s] if status.key?(key.to_s) && !status[key.to_s].nil?

        nil
      rescue StandardError => e
        Rubik::Log.warn(:ast, "status_value failed for #{key}: #{e.class}: #{e.message}") if defined?(Rubik::Log)
        nil
      end

      def self.rank_matches(matches, query, graph)
        symbol_map = graph.respond_to?(:symbols) ? graph.symbols : nil
        qualified = symbol_map.respond_to?(:qualified_symbols) ? symbol_map.qualified_symbols : {}
        keys_by_id = {}.compare_by_identity
        qualified.sort_by { |key, _symbol| key }.each do |(key, symbol)|
          keys_by_id[symbol] ||= key
        end

        matches.each_with_index.sort_by do |symbol, index|
          name = symbol.name.to_s.downcase
          lowered_query = query.downcase
          rank = if name == lowered_query
                   0
                 elsif name.start_with?(lowered_query)
                   1
                 else
                   2
                 end
          key = keys_by_id[symbol] || "#{symbol.file}##{symbol.name}"
          [rank, key, index]
        end.map(&:first)
      end

      def self.render_search(query, matches)
        shown_count = [matches.length, 50].min
        loop do
          omitted = matches.length - shown_count
          lines = ["Found #{matches.length} matching symbol(s) for '#{query}':"]
          matches.first(shown_count).each do |sym|
            lines << "• #{sym.kind.to_s.upcase} #{sym.name} (#{sym.file}:#{sym.line_start}-#{sym.line_end})"
            lines << "  Signature: #{sym.signature}"
            lines << "  Calls: #{sym.calls.join(', ')}"
          end
          lines << "... #{omitted} additional matches omitted." if omitted.positive?

          truncated = Rubik::Text::Truncator.truncate(lines.join("\n"))
          return truncated[:text] if !truncated[:truncated] || shown_count <= 1

          shown_count -= 1
        end
      end

      def self.fuzzy_candidate_names(graph)
        symbols = graph.respond_to?(:symbols) ? graph.symbols : nil
        return [] unless symbols

        names = if symbols.respond_to?(:values)
                  symbols.values.filter_map { |sym| sym.name if sym.respond_to?(:name) }.uniq
                else
                  []
                end
        return names unless names.empty?

        symbols.respond_to?(:keys) ? symbols.keys : []
      end
    end
  end
end
