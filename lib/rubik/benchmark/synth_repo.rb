# frozen_string_literal: true

require "fileutils"

module Rubik
  module Benchmark
    # Deterministic synthetic repository generator for tool-latency and
    # acceptance benchmarks (Plan 52 §8). Default profile is small enough
    # for the test suite; tool_latency.rb uses the 5.000-file profile.
    module SynthRepo
      module_function

      EXTENSIONS = [".rb", ".rb", ".rb", ".ts", ".py", ".rs", ".go"].freeze
      MARKER_FILE = ".rubik_synth_repo"

      # @return [Integer] number of files written
      def generate(root_dir, count: 200, force: false)
        target = File.expand_path(root_dir)
        guard_target!(target, force: force)
        FileUtils.rm_rf(target) if File.exist?(target) || File.symlink?(target)
        FileUtils.mkdir_p(target)
        File.write(File.join(target, MARKER_FILE), "rubik synthetic benchmark repository\n")

        count.times do |idx|
          dir = File.join(target, format("src/mod_%03d", idx % 20))
          FileUtils.mkdir_p(dir)
          ext = EXTENSIONS[idx % EXTENSIONS.size]
          marker = (idx % 50).zero? ? "needle_rare_marker" : "ordinary_#{idx}"
          File.write(File.join(dir, "worker_#{idx}#{ext}"), source(idx, marker))
        end

        File.write(File.join(target, ".gitignore"), "node_modules/\ntmp/\n*.log\n")
        init_git(target)
        count
      end

      def guard_target!(target, force:)
        raise ArgumentError, "Cannot overwrite filesystem root #{target}. To fix, pass a dedicated subdirectory." if File.dirname(target) == target
        return unless File.exist?(target) || File.symlink?(target)
        return if File.directory?(target) && !File.symlink?(target) && Dir.empty?(target)
        return if File.directory?(target) && !File.symlink?(target) && File.file?(File.join(target, MARKER_FILE))
        return if force

        raise ArgumentError,
              "Cannot overwrite existing path #{target} because it is not an empty directory or marked synthetic repo (#{MARKER_FILE}). " \
              "To fix, pass a new/empty directory or force: true (--force)."
      end

      # Best-effort `git init` so the GitLister fast path is exercised; a
      # missing git leaves a plain directory (fast path then skips itself).
      def init_git(root_dir)
        system("git", "-C", root_dir, "init", "-q", out: File::NULL, err: File::NULL)
      rescue SystemCallError
        nil
      end

      def source(idx, marker)
        body = (1..30).map { |step| "  step_#{step} = compute(#{step}, payload) # context line" }.join("\n")
        <<~SRC
          # Synthetic module #{idx}
          class Worker#{idx}
            def initialize(payload)
            #{body}
            end

            def process_#{idx}
              result = transform(#{marker})
              result
            end
          end
        SRC
      end
    end
  end
end
