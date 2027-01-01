#!/usr/bin/env ruby
# frozen_string_literal: true

# Regenerates the Nanoc documentation content from the authoritative docs/ tree on main.
# Usage: ruby bin/sync_docs.rb <main-checkout-dir>

require "fileutils"
require "yaml"

CATEGORIES = {
  "index" => ["Documentation", "Dokümantasyon", 0],
  "tutorials" => ["Tutorial", "Öğretici", 1],
  "how-to" => ["How-to", "Nasıl Yapılır", 2],
  "explanation" => ["Explanation", "Kavramlar", 3],
  "reference" => ["Reference", "Başvuru", 4],
  "development" => ["Development", "Geliştirme", 5]
}.freeze

def doc_key(rel_path)
  rel_path.sub(/\.tr\.md\z/, "").sub(/\.md\z/, "")
end

def lang_for(rel_path)
  rel_path.end_with?(".tr.md") ? "tr" : "en"
end

def title_from(body)
  body.split(/^```/, 2).first.to_s[/^#\s+(.+)$/, 1]&.strip || "Rubik Documentation"
end

def description_from(body)
  lines = body.each_line.drop_while { |line| line.strip.empty? || line.start_with?("#", ">", "---") }
  paragraph = lines.take_while { |line| !line.strip.empty? && !line.start_with?("#", ">", "---") }.join(" ")
  text = paragraph.gsub(/\[([^\]]+)\]\([^)]+\)/, '\1').gsub(/[`*]/, "").gsub(/\s+/, " ").strip
  return text if text.length <= 180

  head = text[0, 177]
  cut = head.rpartition(" ").first
  "#{cut.empty? ? head : cut}..."
end

def resolve_path(path, source_dir)
  parts = ["docs"]
  parts.concat(source_dir.split("/")) unless source_dir == "."
  parts.concat(path.split("/"))
  stack = []
  parts.each do |part|
    case part
    when ".", "" then next
    when ".." then stack.pop
    else stack << part
    end
  end
  stack.join("/")
end

def rewrite_links(body, rel_path, all_paths, repo_url, base_path)
  lang = lang_for(rel_path)
  source_dir = File.dirname(rel_path)
  own_key = doc_key(rel_path)
  base = base_path.to_s.sub(%r{/\z}, "")

  body.split(/(^```[^\n]*\n.*?^```[^\n]*$)/m).map.with_index do |segment, index|
    next segment if index.odd? || segment.start_with?("```")

    segment.gsub(/\[([^\]]+)\]\(([^)\s]+)(?:\s+"[^"]*")?\)/) do
      md = Regexp.last_match
      match = md[0]
      label, target = md[1], md[2]
      next match if target.start_with?("http://", "https://", "#", "mailto:")

      path, fragment = target.split("#", 2)
      next match if path.nil? || path.empty?

      resolved = resolve_path(path, source_dir)
      anchor = fragment ? "##{fragment}" : ""

      if resolved.start_with?("docs/") && resolved.end_with?(".md")
        key = doc_key(resolved.delete_prefix("docs/"))
        use_tr = lang == "tr" && all_paths.include?("#{key}.tr.md") && key != own_key
        "[#{label}](#{base}#{use_tr ? '/tr' : ''}/docs/#{key}/#{anchor})"
      else
        "[#{label}](#{repo_url}/blob/main/#{resolved}#{anchor})"
      end
    end
  end.join
end

main_dir = File.expand_path(ARGV.fetch(0, "main-src"))
docs_dir = File.join(main_dir, "docs")
site_dir = File.expand_path("..", __dir__)
nanoc_yaml = File.join(site_dir, "nanoc.yaml")

abort "Cannot [sync docs] because #{docs_dir} does not exist. Checkout main into #{main_dir} first." unless File.directory?(docs_dir)

version_file = File.join(main_dir, "lib/rubik/version.rb")
abort "Cannot [sync docs] because #{version_file} does not exist." unless File.file?(version_file)
version = File.read(version_file)[/VERSION\s*=\s*"([^"]+)"/, 1]
abort "Cannot [sync docs] because VERSION could not be parsed from #{version_file}." unless version

config = File.read(nanoc_yaml)
repo_url = config[/^repo_url:\s*"([^"]+)"$/, 1]
abort "Cannot [sync docs] because repo_url is missing from nanoc.yaml." unless repo_url
base_path = config[/^base_path:\s*"([^"]+)"$/, 1] || ""
abort "Cannot [sync docs] because project_version is missing from nanoc.yaml." unless config.match?(/^project_version:\s*".*"$/)

all_paths = Dir.glob(File.join(docs_dir, "**", "*.md")).map { |p| p.delete_prefix("#{docs_dir}/") }.sort
abort "Cannot [sync docs] because no markdown files were found in #{docs_dir}." if all_paths.empty?

%w[content/docs content/tr/docs].each do |dir|
  target = File.join(site_dir, dir)
  FileUtils.rm_rf(target)
  FileUtils.mkdir_p(target)
end

counts = Hash.new(0)
all_paths.each do |rel_path|
  lang = lang_for(rel_path)
  key = doc_key(rel_path)
  category_key = key == "index" ? "index" : key.split("/").first
  en_category, tr_category, rank = CATEGORIES.fetch(category_key, [category_key.capitalize, category_key.capitalize, 9])
  order = rank * 100 + counts[category_key]
  counts[category_key] += 1

  body = File.read(File.join(docs_dir, rel_path))
  frontmatter = {
    "title" => title_from(body),
    "description" => description_from(body),
    "category" => lang == "tr" ? tr_category : en_category,
    "order" => order,
    "lang" => lang,
    "doc_id" => key
  }
  output_dir = lang == "tr" ? "content/tr/docs" : "content/docs"
  output_path = File.join(site_dir, output_dir, "#{key}.md")
  FileUtils.mkdir_p(File.dirname(output_path))
  File.write(output_path, "#{YAML.dump(frontmatter)}---\n\n#{rewrite_links(body, rel_path, all_paths, repo_url, base_path)}")
end

updated = config.sub(/^project_version:\s*".*"$/, "project_version: #{version.inspect}")
File.write(nanoc_yaml, updated) if updated != config

puts "Synced #{all_paths.size} docs from #{docs_dir} (v#{version})"
