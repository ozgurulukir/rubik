# frozen_string_literal: true

require "fileutils"
require_relative "../log"

module Rubik
  module Runtime
    # Directory layout and lazy directory setup for project/global overlay
    # commands and tools. Owns the frozen allowed-overlay-dirs table consumed
    # by OverlayGuard.
    class OverlayLayout
      attr_reader :root_dir, :home_dir

      def initialize(root_dir: Dir.pwd, home_dir: ENV.fetch("HOME", nil))
        @root_dir = File.expand_path(root_dir)
        @home_dir = File.expand_path(home_dir || ENV["HOME"] || ".")
      end

      def project_commands_dir
        File.join(@root_dir, ".rubik", "commands")
      end

      def global_commands_dir
        File.join(@home_dir, ".rubik", "commands")
      end

      def project_tools_dir
        File.join(@root_dir, ".rubik", "tools")
      end

      def global_tools_dir
        File.join(@home_dir, ".rubik", "tools")
      end

      def ensure_directories
        [project_commands_dir, global_commands_dir, project_tools_dir, global_tools_dir].each do |dir|
          FileUtils.mkdir_p(dir)
        rescue SystemCallError => e
          Rubik::Log.warn(:overlay, "Failed to create overlay directory #{dir}: #{e.message}") if ENV["RUBIK_DEBUG"]
        end
      end

      # Directory layout → guard wiring (issue #447): the containment guard
      # needs the legit overlay dirs and their trusted roots; the layout owns
      # the paths, the guard owns the enforcement.
      def allowed_overlay_dirs
        [
          [project_commands_dir, @root_dir],
          [global_commands_dir, @home_dir],
          [project_tools_dir, @root_dir],
          [global_tools_dir, @home_dir]
        ].freeze
      end
    end
  end
end
