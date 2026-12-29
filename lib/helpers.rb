# frozen_string_literal: true

use_helper Nanoc::Helpers::Rendering
use_helper Nanoc::Helpers::HTMLEscape

module SiteHelpers
  def base_path
    ENV.fetch("NANOC_BASE_PATH", @config[:base_path] || "").sub(%r{/\z}, "")
  end

  def url_for(path)
    normalized = path.start_with?("/") ? path : "/#{path}"
    "#{base_path}#{normalized}"
  end

  def current_lang
    (@item[:lang] || "en").to_s
  end

  def tr?
    current_lang == "tr"
  end

  def home_path
    tr? ? "/tr/" : "/"
  end

  def doc_items_for(lang)
    prefix = lang == "tr" ? "/tr/docs/" : "/docs/"
    @items
      .select { |i| i.identifier.to_s.start_with?(prefix) && i.identifier.ext == "md" }
      .sort_by { |i| [i[:order] || 999, (i[:title] || "").to_s] }
  end

  def grouped_docs_for(lang)
    doc_items_for(lang).group_by { |i| i[:category] || (lang == "tr" ? "Dokümantasyon" : "Documentation") }
  end

  def page_path(item)
    id = item.identifier.to_s
    return "/" if id == "/index.html"
    return "/tr/" if id == "/tr/index.html"

    "#{item.identifier.without_ext}/"
  end

  def active_page?(item)
    item.identifier == @item.identifier
  end

  DOC_LINKS = {
    start: "tutorials/first-session",
    commands: "reference/commands",
    configuration: "how-to/configuration",
    architecture: "explanation/architecture"
  }.freeze

  def doc_url(key)
    doc_id = DOC_LINKS.fetch(key)
    candidate = @items["#{tr? ? '/tr' : ''}/docs/#{doc_id}.md"] || @items["/docs/#{doc_id}.md"]
    candidate ? url_for(page_path(candidate)) : url_for("/")
  end

  def alternate_item(target_lang)
    doc_id = @item[:doc_id]
    if doc_id
      match = @items.find { |i| i[:doc_id] == doc_id && (i[:lang] || "en").to_s == target_lang }
      return match if match
    end

    target_home = target_lang == "tr" ? "/tr/index.html" : "/index.html"
    @items[target_home]
  end

  def alternate_url(target_lang)
    target = alternate_item(target_lang)
    target ? url_for(page_path(target)) : url_for(target_lang == "tr" ? "/tr/" : "/")
  end

  def prev_next_docs
    docs = doc_items_for(current_lang)
    idx = docs.index { |i| i.identifier == @item.identifier }
    return [nil, nil] unless idx

    [idx.positive? ? docs[idx - 1] : nil, docs[idx + 1]]
  end

  def t(key)
    strings = tr? ? TR_STRINGS : EN_STRINGS
    strings.fetch(key, key.to_s)
  end

  EN_STRINGS = {
    docs: "Docs",
    github: "GitHub",
    skip_to_content: "Skip to content",
    toggle_menu: "Toggle documentation menu",
    toggle_theme: "Toggle color theme",
    prev_page: "Previous",
    next_page: "Next",
    on_this_page: "Navigation",
    footer_tagline: "Pure-Ruby terminal coding agent with a reviewable virtual buffer and spatiotemporal runtime.",
    footer_license: "MIT License",
    footer_built_with: "Built with Nanoc (zero Node.js)",
    footer_docs: "Documentation",
    footer_project: "Project",
    footer_get_started: "Getting Started",
    footer_usage: "Usage & Commands",
    footer_config: "Configuration",
    footer_arch: "Architecture",
    footer_releases: "Changelog",
    footer_issues: "Issues",
    badge_ruby: "Ruby 3.4+",
    hero_subtitle: "Terminal coding agent and interactive REPL for Ruby. Review staged model edits in an in-memory virtual buffer before they touch disk.",
    cta_get_started: "Get Started",
    cta_view_docs: "Explore Docs",
    cta_github: "View on GitHub",
    lang_label: "Language",
    version_prefix: "v"
  }.freeze

  TR_STRINGS = {
    docs: "Belgeler",
    github: "GitHub",
    skip_to_content: "İçeriğe atla",
    toggle_menu: "Belge menüsünü aç/kapat",
    toggle_theme: "Renk temasını değiştir",
    prev_page: "Önceki",
    next_page: "Sonraki",
    on_this_page: "Gezinme",
    footer_tagline: "İncelenebilir sanal tampona ve spatiotemporal çalışma zamanına sahip saf Ruby terminal kodlama ajanı.",
    footer_license: "MIT Lisansı",
    footer_built_with: "Nanoc ile üretildi (sıfır Node.js)",
    footer_docs: "Dokümantasyon",
    footer_project: "Proje",
    footer_get_started: "Başlangıç",
    footer_usage: "Kullanım ve Komutlar",
    footer_config: "Yapılandırma",
    footer_arch: "Mimari",
    footer_releases: "Değişiklik Günlüğü",
    footer_issues: "Sorun Bildir",
    badge_ruby: "Ruby 3.4+",
    hero_subtitle: "Ruby ile yazılmış terminal kodlama ajanı ve etkileşimli REPL. Tamponlanan model düzenlemelerini diske yazmadan önce bellek içi sanal tamponda inceleyin.",
    cta_get_started: "Hemen Başla",
    cta_view_docs: "Belgelere Git",
    cta_github: "GitHub'da Gör",
    lang_label: "Dil",
    version_prefix: "v"
  }.freeze
end

use_helper SiteHelpers
