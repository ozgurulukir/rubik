# frozen_string_literal: true

require_relative "../../platform"
require_relative "../../repo_context_reader"

module Rubik
  module Prompt
    class ContextBuilder
      module WorkspaceSections
        def self.find_protocol_files(root_dir = Dir.pwd)
          Rubik::RepoContextReader.new(root_dir: root_dir).find_protocol_files
        end

        def self.build_protocol_xml(root_dir = Dir.pwd, config: nil)
          Rubik::RepoContextReader.new(root_dir: root_dir, config: config).read_protocol_xml
        end

        def self.build_workspace_xml(context_index = nil, root_dir = Dir.pwd)
          esc = Rubik::Platform.method(:xml_escape)
          proj_name = File.basename(root_dir)
          git_branch = detect_git_branch(root_dir) || "no-git"

          summary = context_index&.status_summary || { file_count: 0, languages: [] }
          file_count = summary[:file_count] || 0
          langs = (summary[:languages] || []).join(", ")
          langs_str = langs.empty? ? "none detected" : langs

          files_hash = context_index&.files || {}

          structure_xml = if file_count.positive? && file_count <= 30
                            file_tags = files_hash.map do |path, info|
                              lang_attr = info[:language] ? " lang=\"#{esc.call(info[:language])}\"" : ""
                              "    <file#{lang_attr}>#{esc.call(path)}</file>"
                            end.join("\n")
                            <<~FILES.strip
                              <workspace_files count="#{file_count}">
                              #{file_tags}
                              </workspace_files>
                            FILES
                          elsif file_count > 30
                            top_dirs = files_hash.keys.filter_map { |f| f.include?("/") ? f.split("/").first : nil }.uniq.sort
                            entry_points = files_hash.keys.select do |f|
                              ["Gemfile", "package.json", "Cargo.toml", "go.mod", "Makefile", "pyproject.toml", "Rakefile", "index.html",
                               "README.md"].include?(File.basename(f)) ||
                                f.start_with?("bin/") || f.start_with?("main.") || f.start_with?("app.") || f.start_with?("index.")
                            end

                            dirs_str = top_dirs.empty? ? "root" : top_dirs.map { |d| "#{esc.call(d)}/" }.join(", ")
                            entries_str = entry_points.empty? ? "none" : entry_points.map { |e| esc.call(e) }.join(", ")

                            <<~STRUCT.strip
                              <workspace_structure count="#{file_count}">
                                <top_level_directories>#{dirs_str}</top_level_directories>
                                <entry_points>#{entries_str}</entry_points>
                              </workspace_structure>
                            STRUCT
                          else
                            "<workspace_files count=\"0\" />"
                          end

          <<~XML.strip
            <workspace_status>
              <project_name>#{esc.call(proj_name)}</project_name>
              <working_directory>#{esc.call(root_dir)}</working_directory>
              <git_branch>#{esc.call(git_branch)}</git_branch>
              <languages>#{esc.call(langs_str)}</languages>
              #{structure_xml}
            </workspace_status>
          XML
        end

        def self.build_buffer_xml(buffer_manager = nil, snapshot_store = nil, auto_apply: "manual")
          dirty = buffer_manager&.dirty? || false
          dirty_list = if buffer_manager.nil?
                         []
                       elsif buffer_manager.dirty_files.is_a?(Hash)
                         buffer_manager.dirty_files.keys
                       else
                         Array(buffer_manager.dirty_files)
                       end
          conflicts = if buffer_manager.respond_to?(:last_conflicts)
                        Array(buffer_manager.last_conflicts)
                      else
                        []
                      end
          snap_count = if snapshot_store.respond_to?(:snapshots)
                         snapshot_store.snapshots.size
                       elsif snapshot_store.respond_to?(:history)
                         snapshot_store.history.size
                       else
                         0
                       end

          dirty_tags = dirty_list.map { |f| "    <file>#{Rubik::Platform.xml_escape(f)}</file>" }.join("\n")
          dirty_section = dirty_list.empty? ? "" : "\n#{dirty_tags}\n  "
          conflict_section = if conflicts.any?
                               tags = conflicts.map do |c|
                                 "    <conflict path=\"#{Rubik::Platform.xml_escape(c)}\" reason=\"externally modified on disk\" />"
                               end.join("\n")
                               "\n  <conflicts count=\"#{conflicts.size}\">\n#{tags}\n  </conflicts>"
                             else
                               ""
                             end
          notice = if conflicts.any?
                     "\n    <notice>⚠️ Conflict: #{conflicts.size} file(s) had external disk modifications during apply. " \
                       "Use 'read_file(path: ..., reload: true)' to inspect latest disk content.</notice>"
                   elsif dirty
                     "\n    <notice>⚠️ Notice: #{dirty_list.size} unapplied buffer changes in memory. " \
                       "External shell and test tools run against disk. Use 'apply_buffer' to sync.</notice>"
                   else
                     ""
                   end

          <<~XML.strip
            <buffer_status dirty="#{dirty}" auto_apply="#{auto_apply}">
              <dirty_files count="#{dirty_list.size}">#{dirty_section}</dirty_files>
              <snapshot_count>#{snap_count}</snapshot_count>#{conflict_section}#{notice}
            </buffer_status>
          XML
        end

        def self.detect_git_branch(root_dir)
          Rubik::RepoContextReader.new(root_dir: root_dir).read_git_branch
        rescue StandardError => e
          Rubik::Log.warn(:context, "detect_git_branch failed: #{e.class}: #{e.message}")
          nil
        end
      end
    end
  end
end
