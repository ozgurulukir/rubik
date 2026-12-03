# frozen_string_literal: true

require_relative "../base"
require_relative "../output"
require_relative "../../coeffects"
require_relative "../../uris"
require_relative "../../storage"
require_relative "../../security/redactor"

module Rubik
  module Tools
    # rubik://storage sanal FS-DB'nin yazma düzlemi (okuma düzlemi read_file
    # URI rotalarıdır — research archetype'ı storage aracına gerek olmadan
    # okur). maestro ve coder subagent'ları hedef/plan/bellek/wiki/transcript/
    # inceleme/not varlıklarını buradan yazar; worktree'ye iş dosyası
    # saçtırmadan merkezi depo tutar.
    class StorageTool < BaseTool
      # Registry#schemas, REQUIRES memnuniyetsizliğinde aracı gizler (storage
      # kapalı/bağlanmamışken reklam edilmez); plain (ctx'siz) registry'ler
      # her şeyi reklam etmeye devam eder.
      REQUIRES = [Rubik::Coeffects::STORAGE_STORE].freeze

      attr_accessor :store, :runtime_context

      DECLARATION = Declaration.new(
        name: "storage", aliases: ["rubik_storage"],
        description: "Central rubik://storage database for goals, plans, memory, wiki, transcripts, reviews, " \
                     "and notes. Actions: 'put' (create/update work artifacts — goal, plan, review, note; " \
                     "returns id and rubik://storage URI), 'get', 'list', 'search', 'set_ref' (alias), 'delete'. " \
                     "On update-by-id, omitted fields are preserved; pass replace:true to reset them to defaults. " \
                     "Title is required to create and optional when updating by id. " \
                     "When `vakanuvis` is in your toolbelt, write durable `memory` via `vakanuvis(action: 'record')` " \
                     "and compiled `wiki` via `vakanuvis(action: 'digest')`, reserving direct `put` on `memory`/`wiki` " \
                     "for roles or sessions where `vakanuvis` is unavailable. Keep agent workfiles HERE — not in " \
                     "the worktree. Read back any entity with read_file path 'rubik://storage/<type>/<id>'.",
        risk: :write, archetypes: [:coder], write_grant: true,
        maestro_blocked: false, # storage plane stays direct at root (TOOLS.md maestro policy)
        params_schema: {
          type: "object",
          properties: {
            action: {
              type: "string",
              enum: ["put", "get", "list", "search", "set_ref", "delete"],
              description: "Operation (default: 'list'). Use 'put' for goal/plan/review/note workfiles (or fallback writes when vakanuvis is unavailable)."
            },
            type: {
              type: "string",
              enum: Rubik::Storage::Store::TYPES,
              description: "Entity type: goal, plan, memory, wiki, transcript, review, or note (prefer vakanuvis record/digest for memory/wiki writes when available)."
            },
            title: { type: "string", description: "Entity title (required to create; optional when updating by id)." },
            body: { type: "string", description: "Entity body (markdown text)." },
            tags: {
              type: "array", items: { type: "string" },
              description: "Tags (array or comma-separated string)."
            },
            links: {
              type: "object", additionalProperties: { type: "string" },
              description: "Cross-references, e.g. {\"goal\": \"goal.1.<hash16>\"}."
            },
            status: { type: "string", description: "Lifecycle status (default 'active')." },
            id: { type: "string", description: "Entity id to update/get/delete: full 'plan.3.<hash16>', 'plan.3', row '3', hash prefix, or ref alias." },
            ref: { type: "string", description: "Alias name bound to the entity (upsert semantics)." },
            replace: {
              type: "boolean",
              description: "On update-by-id, omitted fields are preserved unless replace:true resets them to defaults."
            },
            query: { type: "string", description: "Search query over title/body/tags (case-insensitive)." },
            require_all: {
              type: "boolean",
              description: "Search relaxation (default: true). true requires every space-separated term (token-AND); " \
                           "false accepts records matching ANY term (ranked recall fallback), so callers need not " \
                           "guess fewer keywords."
            },
            format: { type: "string", enum: ["markdown", "json"], description: "Output format (default markdown)." }
          }
        }
      )
      def initialize(store = nil, runtime_context: nil, config: nil, root_dir: Dir.pwd)
        super(DECLARATION)
        @store = store
        @runtime_context = runtime_context
        @config = config
        @root_dir = root_dir
      end

      def execute(args = {})
        store = resolve_store
        unless store
          return ToolOutput.error("Storage is not available: disabled by config (storage.enabled=false) or no store wired. " \
                                  "Read-only rubik://storage URIs may still resolve if a store exists.")
        end

        action = (args["action"] || args[:action] || "list").to_s
        json = (args["format"] || args[:format]).to_s == "json"

        case action
        when "put" then handle_put(store, args, json)
        when "get" then handle_get(store, args, json)
        when "list" then handle_list(store, args, json)
        when "search" then handle_search(store, args, json)
        when "set_ref" then handle_set_ref(store, args)
        when "delete" then handle_delete(store, args)
        else ToolOutput.error("Unknown storage action '#{action}' (valid: put, get, list, search, set_ref, delete).")
        end
      rescue ArgumentError => e
        ToolOutput.error("storage #{action}: #{e.message}")
      rescue StandardError => e
        ToolOutput.error("storage error: #{e.class}: #{e.message}")
      end

      private

      # Üçlü zincir (Tools::Services ev hükümleri): ctor enjeksiyonu →
      # STORAGE_STORE coeffect'i (parent chain — subagent'lar buradan çözer)
      # → config'e dayalı tembel fresh default (storage kapalıysa nil).
      def resolve_store
        resolved = service(:storage_store, @store)
        return resolved if resolved

        @resolve_store ||= Rubik::Storage::Service.build(config: @config, root_dir: @root_dir)
      end

      def handle_put(store, args, json)
        # Work artifacts are persisted and searchable: apply the same
        # redaction the session recorder and transcript indexer use so a
        # credential pasted into a title/body cannot land in the DB (#673).
        # Only SUPPLIED fields are forwarded: Store#put preserves omitted
        # fields on update-by-id (issue #714), so forwarding a default here
        # would silently wipe them.
        fields = { type: arg(args, "type"), id: arg(args, "id"), ref: arg(args, "ref") }
        fields[:title] = Rubik::Security::Redactor.redact(field(args, "title").to_s) if supplied?(args, "title")
        fields[:body] = Rubik::Security::Redactor.redact(field(args, "body").to_s) if supplied?(args, "body")
        fields[:tags] = normalize_tags(args) if supplied?(args, "tags")
        fields[:links] = field(args, "links") || {} if supplied?(args, "links")
        if supplied?(args, "status")
          status = field(args, "status")
          fields[:status] = status unless status.nil?
        end
        # Adapters sometimes serialize the boolean as a string; never silently
        # discard an explicit request to reset omitted fields.
        replace = field(args, "replace")
        raise ArgumentError, "replace must be true or false (got #{replace.inspect})" unless [true, false, "true", "false", nil].include?(replace)

        fields[:replace] = true if [true, "true"].include?(replace)

        record = store.put(**fields)
        return JSON.pretty_generate(record) if json

        uri = store.uri_for(record["type"], record["id"])
        <<~MD
          Stored: #{record['id']} (version #{record['version']})
          URI: #{uri}
          Read back: read_file(path: '#{uri}')
        MD
      end

      def handle_get(store, args, json)
        type = arg(args, "type").to_s
        id = arg(args, "id").to_s
        record = store.get(type: type, id: id)
        unless record
          return ToolOutput.error("Entity not found: #{type}/#{id} in project '#{store.project}'. " \
                                  "Use action 'list' to see existing ids.")
        end

        json ? JSON.pretty_generate(record) : Rubik::Storage::Render.entity(record, project: store.project)
      end

      def handle_list(store, args, json)
        type = arg(args, "type")
        summaries = store.list(type: type)
        return JSON.pretty_generate(summaries.map(&:to_h)) if json

        type_label = type || "all types"
        uri_hint = "read_file #{Rubik::Uris.storage_listing(project: store.project, type: type_label)}/<id>"
        Rubik::Storage::Render.listing(project: store.project, type: type_label, summaries: summaries.map(&:to_h),
                                       uri_hint: uri_hint)
      end

      def handle_search(store, args, json)
        query = arg(args, "query").to_s
        return ToolOutput.error "storage search: 'query' is required." if query.strip.empty?

        # require_all:false relaxes token-AND to token-OR via the existing
        # ranked path (issue #723) — the caller gets the recall fallback the
        # vakanuvis layer already used instead of guessing fewer keywords.
        relaxed = [false, "false", "0"].include?(field(args, "require_all"))
        hits = if relaxed
                 store.search_ranked(query: query, type: arg(args, "type"), require_all: false)
               else
                 store.search(query: query, type: arg(args, "type"))
               end
        return "No storage entities match '#{query}'." if hits.empty?

        return JSON.pretty_generate(hits) if json

        hits.map { |r| "#{r['id']} — #{r['title']} (#{r['status']})" }.join("\n")
      end

      def handle_set_ref(store, args)
        result = store.set_ref(arg(args, "ref").to_s, arg(args, "id").to_s)
        "Ref set: #{result['ref']} → #{result['id']}\nURI: #{result['uri']}"
      end

      def handle_delete(store, args)
        type = arg(args, "type").to_s
        home_id = home_row_id(store, type)
        deleted = store.delete(type: type, id: arg(args, "id").to_s)
        return ToolOutput.error("Entity not found: #{arg(args, 'type')}/#{arg(args, 'id')}") unless deleted

        rebuild_home_quietly(store, type) unless home_id && deleted["id"] == home_id
        "Deleted: #{deleted['id']} (row #{deleted['row']} is never reused)."
      end

      # Manuel wiki silmesi kronikçinin flush ritmini beklemez — wiki.home
      # bayat girdiyle kalırdı (issue #100 P2 alan bulgusu). Silme sonrası
      # best-effort yeniden hesap: bir hata silme sonucunu ASLA maskelemez.
      # wiki.home'un KENDİSİNİN silmesi meşrudur — rebuild onu diriltmez
      # (review: "silindi" diyordu, entity bir sonraki get'te geri gelirdi).
      def home_row_id(store, type)
        return unless type == "wiki"

        store.get(type: "wiki", id: Rubik::Storage::Vakanuvis::Vocabulary::HOME_REF)&.[]("id")
      end

      def rebuild_home_quietly(store, type)
        return unless type == "wiki"

        Rubik::Storage::Vakanuvis::WikiSkeleton.rebuild_home(store)
      rescue StandardError => e
        Rubik::Storage::Vakanuvis.log_via(
          nil, :warn,
          "wiki row deleted but home rebuild failed (#{e.class}: #{e.message}) — the chronicler's next " \
          "flush retries it when the chronicler is enabled; otherwise rewrite wiki.home manually"
        )
      end

      def arg(args, key, default = nil)
        args[key] || args[key.to_sym] || default
      end

      def supplied?(args, key)
        args.key?(key) || args.key?(key.to_sym)
      end

      def field(args, key)
        args.key?(key) ? args[key] : args[key.to_sym]
      end

      def normalize_tags(args)
        # Anahtar-varlığıyla okunur: tags: false sessizce [] düşmesin —
        # üst-seviye boolean/sayı RET edilir (review H1: eskiden to_s
        # üzerinden "true"/"42" etiket olarak saklanıyordu).
        raw = if args.key?("tags") || args.key?(:tags)
                args["tags"] || args[:tags]
              else
                []
              end
        unless raw.is_a?(Array) || raw.is_a?(String)
          raise ArgumentError,
                "tags must be an array of strings or a comma-separated string — " \
                "got #{raw.class} (#{raw.inspect})."
        end

        # Dize olarak gelen etiketler virgülle ayrılır (LLM klavye alışkanlığı).
        # Dizi öğeleri arasındaki boolean/sayı da ret edilir (issue #100 P1) —
        # execute'ın ArgumentError köprüsü modele temiz araç hatası döner.
        list = raw.is_a?(Array) ? raw : raw.to_s.split(",").map(&:strip)
        list.each do |tag|
          next if tag.is_a?(String)

          raise ArgumentError,
                "tags must be strings — got #{tag.class} (#{tag.inspect}). " \
                "Pass an array of strings like [\"infra\"] or a comma-separated string."
        end
        list
      end
    end
  end
end
