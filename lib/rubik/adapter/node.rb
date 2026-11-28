# frozen_string_literal: true

require "json"
require "shellwords"
require_relative "../log"
require_relative "base"

module Rubik
  module Adapter
    class NodeAdapter < BaseAdapter
      def initialize(name = "node", binary_name = "node")
        super
      end

      def available?
        !Rubik::Platform.which("node").nil? ||
          !Rubik::Platform.which("npm").nil? ||
          !Rubik::Platform.which("bun").nil?
      end

      def resolve_test_cmd(root_dir = Dir.pwd, path: nil)
        base = if @custom_test_cmd && !@custom_test_cmd.strip.empty?
                 validate_custom_command!(@custom_test_cmd)
                 @custom_test_cmd
               else
                 base_node_test_cmd(root_dir)
               end
        return base if path.nil? || path.to_s.strip.empty?

        targeted_test_cmd(base, path.to_s.strip)
      end

      def base_node_test_cmd(root_dir)
        runner = runner_for(root_dir)
        pkg_file = File.join(root_dir, "package.json")

        if File.exist?(pkg_file)
          begin
            parsed = JSON.parse(File.read(pkg_file))
            scripts = parsed.is_a?(Hash) && parsed["scripts"].is_a?(Hash) ? parsed["scripts"] : {}

            target_script = if scripts.key?("test:run")
                              "test:run"
                            elsif scripts.key?("test")
                              "test"
                            elsif scripts.key?("test:unit")
                              "test:unit"
                            end

            if target_script
              return target_script == "test" ? "#{runner} test" : "#{runner} run #{target_script}"
            end
          rescue JSON::ParserError, SystemCallError => e
            Rubik::Log.debug(:adapter, "package.json unavailable (#{e.class}); using default test command")
          end
        end

        "#{runner} test"
      end

      def targeted_test_cmd(base_cmd, path)
        clean_path = path.to_s.tr("\\", "/")
        if base_cmd.include?("%s")
          format(base_cmd, Shellwords.escape(clean_path))
        elsif base_cmd =~ /(?:npm|pnpm|yarn)\s+(?:run\s+)?test/
          "#{base_cmd} -- #{Shellwords.escape(clean_path)}"
        else
          "#{base_cmd} #{Shellwords.escape(clean_path)}"
        end
      end

      def check_syntax(file_path)
        return unavailable_result unless available?

        ext = File.extname(file_path).downcase
        escaped = Shellwords.escape(file_path)

        cmd = case ext
              when ".ts", ".tsx"
                tsc = local_project_binary("tsc", file_path)
                return unavailable_result(reason: "No local project tsc found for TypeScript files. Install typescript in node_modules.") unless tsc

                "#{Shellwords.escape(tsc)} --noEmit #{escaped}"
              when ".vue"
                vue_tsc = local_project_binary("vue-tsc", file_path)
                return unavailable_result(reason: "No local project vue-tsc found for Vue files. Install vue-tsc in node_modules.") unless vue_tsc

                "#{Shellwords.escape(vue_tsc)} --noEmit"
              else
                "node --check #{escaped}"
              end

        ProcessRunner.run(cmd)
      end

      # Only a compiler installed in the project's own node_modules is safe to
      # execute: `npx tsc` resolves to the unrelated npm package named "tsc"
      # and would download/run it (issue #675). Walk up from the source file
      # so nested packages still find their workspace's compiler.
      def local_project_binary(name, file_path)
        dir = File.expand_path(File.dirname(file_path.to_s))
        loop do
          candidate = File.join(dir, "node_modules", ".bin", name)
          return candidate if Rubik::Platform.executable_file?(candidate)

          parent = File.dirname(dir)
          break if parent == dir

          dir = parent
        end
        nil
      end

      def resolve_format_cmd(file_path)
        if @custom_format_cmd && !@custom_format_cmd.strip.empty?
          validate_custom_command!(@custom_format_cmd)
          if @custom_format_cmd.include?("%s")
            format(@custom_format_cmd, Shellwords.escape(file_path))
          else
            "#{@custom_format_cmd} #{Shellwords.escape(file_path)}"
          end
        else
          escaped = Shellwords.escape(file_path)
          dir = File.dirname(file_path)
          discovered = Runtime::Discovery.discover_formatters(root_dir: dir, lang: @name)
          if discovered.first
            "#{discovered.first} #{escaped}"
          elsif Runtime::Discovery.binary_available?("biome")
            "biome format --write #{escaped}"
          elsif Runtime::Discovery.binary_available?("prettier")
            "prettier --write #{escaped}"
          else
            default_format_cmd(file_path)
          end
        end
      end

      protected

      def runner_for(root_dir)
        if File.exist?(File.join(root_dir, "pnpm-lock.yaml"))
          "pnpm"
        elsif File.exist?(File.join(root_dir, "yarn.lock"))
          "yarn"
        elsif File.exist?(File.join(root_dir, "bun.lockb"))
          "bun"
        else
          "npm"
        end
      end

      def default_test_cmd
        "npm test"
      end

      def default_format_cmd(file_path)
        "prettier --write #{Shellwords.escape(file_path)}"
      end
    end
  end
end
