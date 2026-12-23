# frozen_string_literal: true

require_relative "../base"
require_relative "../../coeffects"
require_relative "../symbol_tool_support"
require_relative "../../llm/tool_call_id"

module Rubik
  module Tools
    class SearchSymbolsTool < BaseTool
      # Declared coeffects: hidden from schemas (PENDING) until satisfied (AGENTS.md §2).
      REQUIRES = [Rubik::Coeffects::AST_GRAPH].freeze

      DECLARATION = Declaration.new(
        name: "search_symbols", aliases: ["find_symbols", "symbols"],
        description: "Search function, class, struct definitions and call hierarchies in the AST symbol graph. " \
                     "Prefer this over `grep_search`/`read_file` for symbol and code-structure questions.",
        risk: :read, archetypes: [:research, :coder],
        params_schema: {
          type: "object",
          properties: {
            query: { type: "string", description: "Symbol name or partial name to search; a partial name is ok — " \
                                                  "disambiguate with a qualified key `Class#method` (or a candidate key from ambiguous results)" },
            smart_context: { type: "boolean", description: "Return definition body plus dependency/call context (optional)" }
          },
          required: ["query"]
        }
      )
      def initialize(ast_graph = nil, runtime_context: nil, context: nil)
        super(DECLARATION)
        @ast_graph = ast_graph
        @runtime_context = runtime_context || context
      end

      def ast_graph
        service(:ast_graph, @ast_graph)
      end

      def execute(args = {})
        query, error = SymbolToolSupport.string_argument(args, "query", label: "query")
        return error if error

        query = Rubik::LLM::ToolCallId.trim_unicode_whitespace(query.to_s).to_s
        return ToolOutput.error("Query parameter is required.") if query.empty?

        smart_context, error = SymbolToolSupport.boolean_argument(args, "smart_context", label: "smart_context")
        return error if error

        graph = ast_graph
        return ToolOutput.error("AST graph is not available. Run '!context scan' to build the symbol index.") unless graph

        warming = SymbolToolSupport.warmup_output(graph)
        return warming if warming

        if smart_context
          ctx = graph.smart_context_for(query)
          result = ctx.empty? ? "No smart context found for '#{query}'." : ctx
          return SymbolToolSupport.with_warmup_notice(result, graph)
        end

        matches = if graph.respond_to?(:search_symbols)
                    graph.search_symbols(query)
                  else
                    graph.symbols.values.select { |sym| sym.name.downcase.include?(query.downcase) }
                  end

        result = if matches.empty?
                   all_sym_names = SymbolToolSupport.fuzzy_candidate_names(graph)
                   candidates = FuzzyMatcher.best_matches(query, all_sym_names)
                   ToolOutput.error(DiagnosticReporter.render_symbol_not_found(query, candidate_symbols: candidates))
                 else
                   ranked = SymbolToolSupport.rank_matches(matches, query, graph)
                   SymbolToolSupport.render_search(query, ranked)
                 end
        SymbolToolSupport.with_warmup_notice(result, graph)
      end
    end

    class GetOutlineTool < BaseTool
      # Declared coeffects: hidden from schemas (PENDING) until satisfied (AGENTS.md §2).
      REQUIRES = [Rubik::Coeffects::AST_GRAPH].freeze

      DECLARATION = Declaration.new(
        name: "get_outline", aliases: ["file_outline", "outline"],
        description: "Get high-level semantic outline (classes, methods, functions, and line ranges) " \
                     "of a source file from the AST without reading entire file content. " \
                     "Prefer this over `read_file` when only structure (classes/methods/line ranges) is needed. " \
                     "Accepts 'file_path' (or 'path').",
        risk: :read, archetypes: [:research, :coder],
        params_schema: {
          type: "object",
          properties: {
            file_path: { type: "string", description: "Path to source file to inspect" }
          },
          required: ["file_path"]
        }
      )
      def initialize(ast_graph = nil, runtime_context: nil, context: nil)
        super(DECLARATION)
        @ast_graph = ast_graph
        @runtime_context = runtime_context || context
      end

      def ast_graph
        service(:ast_graph, @ast_graph)
      end

      def execute(args = {})
        path, error = SymbolToolSupport.string_argument(args, "file_path", aliases: ["path"], label: "file_path")
        return error if error

        path = Rubik::LLM::ToolCallId.trim_unicode_whitespace(path.to_s).to_s
        return ToolOutput.error("File path is required.") if path.empty?

        graph = ast_graph
        return ToolOutput.error("AST graph is not available. Run '!context scan' to build the symbol index.") unless graph

        snapshot = SymbolToolSupport.warmup_snapshot(graph)
        return snapshot[:blocking_output] if snapshot[:state] == :failed && snapshot[:blocking_output]

        outline = graph.outline_for(path)
        status = graph.extraction_status(path) if graph.respond_to?(:extraction_status)
        return SymbolToolSupport.apply_warmup_notice(ToolOutput.error("Outline extraction failed for '#{path}'."), snapshot[:notice]) if status == :failed

        return snapshot[:blocking_output] if snapshot[:blocking_output] && !SymbolToolSupport.graph_has_symbols?(graph)

        result = if status == :partial
                   "#{outline}\n[Partial extraction: some symbols may be missing.]"
                 elsif status == :unavailable
                   "#{outline}\n[Unavailable parser: symbols come from best-effort fallback and may be missing.]"
                 else
                   outline
                 end
        SymbolToolSupport.apply_warmup_notice(result, snapshot[:notice])
      end
    end

    class FindReferencesTool < BaseTool
      # Declared coeffects: hidden from schemas (PENDING) until satisfied (AGENTS.md §2).
      REQUIRES = [Rubik::Coeffects::AST_GRAPH].freeze

      DECLARATION = Declaration.new(
        name: "find_references", aliases: ["references", "get_callers"],
        description: "Find all call sites, callers, and references of a symbol/function/class across the workspace for safe refactoring. " \
                     "This is based on the AST symbol graph; for a catch-all text search matching names, use grep_search. " \
                     "Accepts 'symbol_name' (or 'symbol').",
        risk: :read, archetypes: [:research, :coder],
        params_schema: {
          type: "object",
          properties: {
            symbol_name: { type: "string", description: "Symbol name to find callers/references for; " \
                                                        "use a qualified key `Class#method` for ambiguous names (e.g. \"Calculator#total\")" }
          },
          required: ["symbol_name"]
        }
      )
      def initialize(ast_graph = nil, runtime_context: nil, context: nil)
        super(DECLARATION)
        @ast_graph = ast_graph
        @runtime_context = runtime_context || context
      end

      def ast_graph
        service(:ast_graph, @ast_graph)
      end

      def execute(args = {})
        graph = nil
        sym_name, error = SymbolToolSupport.string_argument(args, "symbol_name", aliases: ["symbol"], label: "symbol_name")
        return error if error

        sym_name = Rubik::LLM::ToolCallId.trim_unicode_whitespace(sym_name.to_s).to_s
        return ToolOutput.error("Symbol name is required.") if sym_name.empty?

        graph = ast_graph
        return ToolOutput.error("AST graph is not available. Run '!context scan' to build the symbol index.") unless graph

        warming = SymbolToolSupport.warmup_output(graph)
        return warming if warming

        callers = graph.callers_of(sym_name)
        result = if callers.empty?
                   "No references or callers found for '#{sym_name}' in AST graph."
                 else
                   lines = ["Found #{callers.size} reference(s) for '#{sym_name}':"]
                   callers.each do |c|
                     lines << "  • #{c.name} (#{c.file}:#{c.line_start}-#{c.line_end}) -> #{c.signature}"
                   end
                   lines.join("\n")
                 end
        SymbolToolSupport.with_warmup_notice(result, graph)
      rescue Rubik::AST::Graph::AmbiguousSymbolError => e
        SymbolToolSupport.with_warmup_notice(ToolOutput.error(e.message), graph)
      end
    end

    class GetSymbolTool < BaseTool
      # Declared coeffects: hidden from schemas (PENDING) until satisfied (AGENTS.md §2).
      REQUIRES = [Rubik::Coeffects::AST_GRAPH].freeze

      DECLARATION = Declaration.new(
        name: "get_symbol", aliases: ["get_definition", "symbol_info"],
        description: "Get isolated definition, signature, docstring, and body of a specific class or method from the AST. " \
                     "Prefer this over `grep_search`/`read_file` for a specific definition, signature, or body. " \
                     "Accepts 'symbol_name' (or 'symbol').",
        risk: :read, archetypes: [:research, :coder],
        params_schema: {
          type: "object",
          properties: {
            symbol_name: { type: "string", description: "Symbol name to retrieve definition for; " \
                                                        "use a qualified key `Class#method` for ambiguous names (e.g. \"Calculator#total\")" }
          },
          required: ["symbol_name"]
        }
      )
      def initialize(ast_graph = nil, runtime_context: nil, context: nil)
        super(DECLARATION)
        @ast_graph = ast_graph
        @runtime_context = runtime_context || context
      end

      def ast_graph
        service(:ast_graph, @ast_graph)
      end

      def execute(args = {})
        sym_name, error = SymbolToolSupport.string_argument(args, "symbol_name", aliases: ["symbol"], label: "symbol_name")
        return error if error

        sym_name = Rubik::LLM::ToolCallId.trim_unicode_whitespace(sym_name.to_s).to_s
        return ToolOutput.error("Symbol name is required.") if sym_name.empty?

        graph = ast_graph
        return ToolOutput.error("AST graph is not available. Run '!context scan' to build the symbol index.") unless graph

        warming = SymbolToolSupport.warmup_output(graph)
        return warming if warming

        candidates = graph.symbol_candidates(sym_name) if graph.respond_to?(:symbol_candidates)
        if candidates && candidates.length > 1
          message = "Ambiguous symbol '#{sym_name}'. Use a qualified key. Candidates:\n- #{candidates.join("\n- ")}"
          return SymbolToolSupport.with_warmup_notice(ToolOutput.error(message), graph)
        end

        info = graph.symbol_definition(sym_name)
        unless info
          all_sym_names = SymbolToolSupport.fuzzy_candidate_names(graph)
          candidates = FuzzyMatcher.best_matches(sym_name, all_sym_names)
          not_found = ToolOutput.error(DiagnosticReporter.render_symbol_not_found(sym_name, candidate_symbols: candidates))
          return SymbolToolSupport.with_warmup_notice(not_found, graph)
        end

        lines = [
          "Symbol: #{info[:name]} [#{info[:kind].to_s.upcase}]",
          "File: #{info[:file]} (lines #{info[:line_start]}-#{info[:line_end]})",
          "Signature: #{info[:signature]}"
        ]
        lines << "Docstring: #{info[:docstring]}" if info[:docstring] && !info[:docstring].empty?
        lines << "Calls: #{info[:calls].join(', ')}" unless info[:calls].empty?
        lines << "\n--- Body ---\n#{info[:body]}" if info[:body] && !info[:body].empty?
        SymbolToolSupport.with_warmup_notice(lines.join("\n"), graph)
      end
    end
  end
end
