# frozen_string_literal: true

require "json"
require_relative "../uris"

module Rubik
  module Storage
    # Okuma düzlemi biçimlendiricisi: rubik://storage URI'leri read_file
    # üzerinden okunduğunda insan/ajan-okur markdown, ".json" ekinde ham
    # JSON üretilir. Yazı katmanı (Store) hash döndürür; biçim burada kalır.
    module Render
      module_function

      def entity(record, project:)
        <<~MD
          # #{record['id']}

          **Type:** #{record['type']} · **Row:** #{record['row']} · **Status:** #{record['status']} · **Version:** #{record['version']}
          **Title:** #{record['title']}
          **Created:** #{record['created_at']} · **Updated:** #{record['updated_at']}
          **Hash:** #{record['hash']}
          **Tags:** #{Array(record['tags']).join(', ')}
          #{links_line(record)}
          **URI:** #{Rubik::Uris.storage_entity(project: project, type: record['type'], id: record['id'])}

          ---

          #{record['body'].to_s.empty? ? '(no body)' : record['body']}
        MD
      end

      def listing(project:, type:, summaries:, uri_hint: nil, refs: {})
        header = "# #{project}/#{type}\n\n"
        header << "_Read list entries via #{uri_hint}_\n\n" if uri_hint
        header << "| row | id | status | updated | title |\n|---|---|---|---|---|\n"
        pointed = refs.select { |_alias, id| id.start_with?("#{type}.") }
        header << "Refs: #{pointed.map { |a, id| "#{a} → #{id}" }.join('; ')}\n\n" unless pointed.empty?
        return header << "_(empty — no #{type} entities yet)_\n" if summaries.empty?

        summaries.each do |s|
          title = s[:title].to_s.slice(0, 80).gsub(/[\\|]/) { |ch| "\\#{ch}" }
          header << "| #{s[:row]} | `#{s[:id]}` | #{s[:status]} | #{s[:updated_at]} | #{title} |\n"
        end
        header
      end

      # Kompakt terminal kartı (!storage komutu): meta gürültüsü (Hash,
      # Version) yok — kimlik satırı + URI + gövde. Varlık birden çok
      # ref'e bağlıysa ilk alias görünür (tamamı !storage refs'te); alias
      # yoksa başlıkta ref belirtilmez.
      def card(record, project:, refs: {})
        alias_name = refs.key(record["id"])
        head = "📝 #{record['title']} — #{record['type']}.#{record['row']} · #{record['status']} · updated #{record['updated_at']}"
        head << " · ref: #{alias_name}" if alias_name
        body = record["body"].to_s.empty? ? "(no body)" : record["body"].to_s.chomp
        <<~CARD
          #{head}
          URI: #{Rubik::Uris.storage_entity(project: project, type: record['type'], id: record['id'])}

          #{body}
        CARD
      end

      def project(project_name, summary)
        counts = summary["entity_counts"].to_h.map { |t, n| "#{t}: #{n}" }.join(", ")
        refs = summary["refs"].to_h.map { |k, v| "#{k} → #{v}" }.join("; ")
        out = <<~MD
          # Storage project: #{project_name}

          **Path:** #{summary['path']}
          **Entities:** #{counts.empty? ? '(none)' : counts}
          **Created:** #{summary['created_at']} · **Updated:** #{summary['updated_at']}
          **Refs:** #{refs.empty? ? '(none)' : refs}
        MD
        if summary["legacy_project"]
          fallback_types = Array(summary["legacy_fallback_types"])
          serving = fallback_types.empty? ? "none active" : "serving: #{fallback_types.join(', ')}"
          out << "**Legacy fallback:** #{summary['legacy_project']} (#{serving})\n"
        end
        out
      end

      def doctor(report)
        out = "# Storage doctor: #{report['project']}\n\n"
        out << "**Canonical path:** #{report['path']}\n"
        out << if report["legacy_project"]
                 "**Legacy project:** #{report['legacy_project']} (#{report['legacy_path']})\n\n"
               else
                 "**Legacy project:** (none)\n\n"
               end
        out << "| type | canonical rows | legacy rows | overlapping ids | active source |\n|---|---|---|---|---|\n"
        report.fetch("types", {}).each do |type, stats|
          out << "| #{type} | #{stats['canonical_rows']} | #{stats['legacy_rows']} | #{stats['overlapping_ids']} | #{stats['active_source']} |\n"
        end
        out
      end

      def index(snapshot)
        out = +"# Rubik storage central index\n\n"
        out << "**Root updated:** #{snapshot['updated_at'] || '(never written)'}\n\n"
        projects = snapshot["projects"].to_h.reject { |_name, entry| entry.is_a?(Hash) && entry["superseded"] }
        return out << "_(no projects registered yet)_\n" if projects.empty?

        out << "| project | entities | updated |\n|---|---|---|\n"
        projects.sort.each do |name, entry|
          total = entry["entity_counts"].to_h.values.sum
          out << "| #{name} | #{total} (#{entry['entity_counts'].to_h.map { |t, n| "#{t}=#{n}" }.join(' ')}) | #{entry['updated_at']} |\n"
        end
        out
      end

      def migration(result, dry_run:)
        mode = dry_run ? "dry-run" : "apply"
        out = "# Storage legacy migration (#{mode})\n\n"
        out << "**Canonical:** #{result.canonical_dir}\n"
        out << "**Legacy:** #{result.legacy_dir || '(none)'}\n"
        out << "**Status:** #{result.status}\n"
        if result.noop?
          out << "**Detail:** #{result.error}\n"
          return out
        end
        if result.failed?
          out << "**Error:** #{result.error}\n"
          return out
        end

        out << "**Moved types:** #{result.moved_types.empty? ? '(none)' : "#{result.moved_types.join(', ')} (#{result.moved_rows} rows)"}\n"
        merged_summary = if result.merged_types.empty?
                           "(none)"
                         else
                           "#{result.merged_types.join(', ')} (#{result.merged_rows} rows, " \
                             "#{result.skipped_rows} duplicate(s) skipped)"
                         end
        out << "**Merged types:** #{merged_summary}\n"
        out << "**Conflicts left in place:** #{result.conflicts.empty? ? '(none)' : result.conflicts.join(', ')}\n"
        out << "\nRun `!storage migrate --apply` to apply.\n" if dry_run && result.changed?
        out
      end

      def links_line(record)
        links = record["links"].to_h
        links.empty? ? "**Links:** (none)" : "**Links:** #{links.map { |k, v| "#{k}=#{v}" }.join(', ')}"
      end
    end
  end
end
