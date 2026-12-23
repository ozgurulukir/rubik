# frozen_string_literal: true

require_relative "../platform"
require_relative "../security/workspace_trust_store"
require_relative "frontmatter"
require_relative "skill"
require_relative "validator"

module Rubik
  module Skills
    DiscoveryResult = Struct.new(:skills, :issues, keyword_init: true)

    # The only discovery/scan layer of the skills subsystem (body reads live
    # in Manager#body, auxiliary listings in Skill#auxiliary_files). Pure
    # scanner: no lifecycle, no caching, no writers — it returns every
    # syntactically loadable skill (duplicates across scopes included);
    # precedence resolution lives in Registry#install. Per-directory failures
    # are collected as ValidationIssues and never abort the scan.
    class Storage
      MAX_SKILL_FILE_BYTES = 128 * 1024

      attr_reader :project_root, :user_root, :extra_paths

      def initialize(root_dir:, home_dir:, extra_paths: [])
        @root_dir = File.expand_path(root_dir.to_s)
        @project_root = File.join(@root_dir, ".rubik", "skills")
        @user_root = home_dir ? File.join(File.expand_path(home_dir), ".rubik", "skills") : nil
        @extra_paths = Array(extra_paths).map { |p| File.expand_path(p.to_s) }
      end

      # Ordered discovery roots; earlier scopes win precedence in the
      # Registry: project > user > extra paths (declaration order).
      def scoped_roots
        roots = [{ root: @project_root, scope: SCOPE_PROJECT }]
        roots << { root: @user_root, scope: SCOPE_USER } if @user_root
        @extra_paths.each { |path| roots << { root: path, scope: SCOPE_EXTRA } }
        roots
      end

      # => DiscoveryResult(skills:, issues:)
      def discover(disabled: [])
        skills = []
        issues = []
        disabled_names = Array(disabled).map(&:to_s)

        scoped_roots.each do |target|
          root = target[:root]
          next unless root && (File.exist?(root) || File.symlink?(root))

          if target[:scope] == SCOPE_PROJECT && !Rubik::Security::WorkspaceTrustStore.trusted?(@root_dir)
            issues << ValidationIssue.new(path: root, field: :trust, message: "skipped project skills: workspace is not trusted", level: :warning)
            next
          end

          if File.lstat(root).symlink?
            issues << ValidationIssue.new(path: root, field: :symlink, message: "symlink skills root rejected", level: :error)
            next
          end
          next unless File.directory?(root)

          if target[:scope] == SCOPE_PROJECT && !Rubik::Platform.resolved_path_under?(root, @root_dir)
            issues << ValidationIssue.new(path: root, field: :symlink, message: "project skills root escapes workspace", level: :error)
            next
          end

          Dir.children(root).sort.each do |dir_name|
            next if dir_name.start_with?(".")

            dir = File.join(root, dir_name)
            path = File.join(dir, "SKILL.md")
            next unless File.exist?(dir) || File.symlink?(dir)

            if File.lstat(dir).symlink?
              issues << ValidationIssue.new(path: dir, field: :symlink, message: "symlink skill directory rejected", level: :error)
              next
            end
            next unless File.directory?(dir)

            unless Rubik::Platform.resolved_path_under?(dir, root)
              issues << ValidationIssue.new(path: dir, field: :symlink, message: "skill directory escapes skills root", level: :error)
              next
            end

            if disabled_names.include?(dir_name)
              issues << ValidationIssue.new(path: path, field: :disabled, message: "skipped (listed in skills.disabled)", level: :warning)
              next
            end

            raw = read_contained_skill_file(path, dir, issues)
            next unless raw

            parsed = Frontmatter.parse(Rubik::Platform.safe_utf8(raw))
            skill, skill_issues = Validator.validate(
              dir_name: dir_name, root: dir, scope: target[:scope], path: path, frontmatter: parsed[:frontmatter]
            )
            skills << skill if skill
            issues.concat(skill_issues)
          rescue Frontmatter::Error => e
            issues << ValidationIssue.new(path: path, field: :frontmatter, message: e.message, level: :error)
          rescue StandardError => e
            issues << ValidationIssue.new(path: path, field: :io, message: "#{e.class}: #{e.message}", level: :error)
          end
        end

        DiscoveryResult.new(skills: skills.freeze, issues: issues.freeze)
      end

      private

      def read_contained_skill_file(path, dir, issues)
        unless File.exist?(path) || File.symlink?(path)
          issues << ValidationIssue.new(path: path, field: :skill_md, message: "missing SKILL.md", level: :error)
          return nil
        end

        stat = File.lstat(path)
        if stat.symlink?
          issues << ValidationIssue.new(path: path, field: :symlink, message: "symlink SKILL.md rejected", level: :error)
          return nil
        end
        unless stat.file?
          issues << ValidationIssue.new(path: path, field: :skill_md, message: "SKILL.md is not a regular file", level: :error)
          return nil
        end
        unless Rubik::Platform.resolved_path_under?(path, dir)
          issues << ValidationIssue.new(path: path, field: :symlink, message: "SKILL.md escapes skill directory", level: :error)
          return nil
        end
        if stat.size > MAX_SKILL_FILE_BYTES
          issues << ValidationIssue.new(path: path, field: :size, message: "SKILL.md exceeds #{MAX_SKILL_FILE_BYTES} bytes", level: :error)
          return nil
        end

        raw = File.binread(path, MAX_SKILL_FILE_BYTES + 1)
        if raw.bytesize > MAX_SKILL_FILE_BYTES
          issues << ValidationIssue.new(path: path, field: :size, message: "SKILL.md exceeds #{MAX_SKILL_FILE_BYTES} bytes", level: :error)
          return nil
        end

        raw
      end
    end
  end
end
