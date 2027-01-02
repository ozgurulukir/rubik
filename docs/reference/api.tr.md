# Rubik API — Ajan Runtime'ını Gömme

> Bu belge, [API reference](api.md) dosyasının Türkçe çevirisidir ve güncelliğini yitirmiş olabilir; çelişki halinde İngilizce sürüm esastır.

Rubik'i başka bir Ruby programı içinde barındırmaya yönelik programatik
başvuru: bir config, bir tool registry ve bir LLM sağlayıcı bağlanır, ardından
orkestratör döngüsü sürülür. Aşağıdaki tüm imzalar, atıf yapılan dosyalardaki
kaynak kodla doğrulanmıştır.

## 1. Kurulum ve require

```ruby
# Gemfile
gem "rubik"          # rubik.gemspec içindeki gem adı; sürüm yayımla birlikte değişir.
```

```ruby
require "rubik"                   # lib/rubik.rb tüm yığını yükler: Config, LLM,
                                  # Tools, Orchestrator, Runtime, Buffer, Security, Sandbox.
require "rubik/runtime/kernel"    # Yalnızca Context / ComponentFiber / Manager için minimal giriş noktası
                                  # (LSP, plugin, storage, security, tools veya orchestrator yok).
require "rubik/ast"               # Yalnızca AST çıkarımı ve sembol grafı
                                  # (security, tools, repl, orchestrator, runtime, lsp, plugin, buffer, llm veya prompt yok).
require "rubik/security"          # Yalnızca Guard, sınıflandırıcı, yol politikası ve AST ayrıştırıcı desteği
                                  # (storage, buffer, tools, repl, orchestrator, llm, prompt, runtime, lsp, plugin veya ui yok).
require "rubik/config"            # Yapılandırma yükleme, şema ve varsayılanlar
                                  # (llm, repl, orchestrator, tools, prompt, storage, runtime, buffer veya ui yok).
require "rubik/buffer"            # Bellek içi sanal tampon ve snapshot deposu
                                  # (llm, repl, orchestrator, tools, prompt, storage, runtime, ui, lsp, plugin veya mcp yok).
require "rubik/storage"           # Kalıcı artifact depolama ve yerleşim
                                  # (config, llm, security, runtime, tools, orchestrator veya repl yok).
require "rubik/prompt"            # İstem (prompt) birleştirme ve şablonlar
                                  # (llm, buffer, context, sandbox, orchestrator, tools, repl, ui, runtime, storage, session, security, mcp veya cli yok).
require "rubik/session"           # Oturum kaydı, yeniden oynatma ve devamlılık
                                  # (llm, prompt, buffer, context, sandbox, orchestrator, tools, repl, ui, runtime, storage, security, mcp veya cli yok).
require "rubik/transcript"        # Konuşma transkripti kalıcılığı ve biçimlendirme
                                  # (llm, config, orchestrator, tools, repl, ui, prompt, security, buffer, context, runtime, lsp, plugin veya mcp yok).
require "rubik/subagent_contract" # Alt-ajan sözleşme şemaları ve doğrulama
                                  # (llm, config, orchestrator, tools, repl, ui, prompt, security, storage, buffer, context, runtime, lsp, plugin veya mcp yok).
require "rubik/shell_sync"        # UI-bağımsız embedder Shell post-apply senkronizasyon sözleşmesi
                                  # (yalnızca çekirdek `platform`'a bağlı; bileşen bağımlılığı yok).
require "rubik/api"               # Sürümlü headless-core komut/olay sözleşmesi (v1.0).
                                   # repl/, ui/, orchestrator, runtime, tools veya Reline yok;
                                   # `Rubik::API::HeadlessCore`, `rubik/api/core` üzerinden otomatik yüklenir.
```

`require "rubik/security"` bilinçli olarak `ast` ayrıştırıcı yardımcılarını
yükler (bash/PowerShell komut sınıflandırıcıları için); bu nedenle yükleme ayak
izi `ast` ayrıştırıcı desteğinin üst kümesidir ancak ajan yığınının geri
kalanını dışarıda tutar.

Gem kökü `Rubik::Error` (temel sınıf) ve `Rubik::StateError < Rubik::Error`
(paylaşılan durum-makinesi ihlal hatası), sade `Rubik.current_shell`/
`Rubik.runtime_manager` erişimcileri ve kullanımdan kaldırılmış bir
ambient erişimciyi (`Rubik.runtime` — uyarı verir; bunun yerine
context/`shell` coeffect'ini kullanın, bkz. §4) ortaya çıkarır.

## 2. Minimal Gömme Örneği

`test/support/scripted_agent_harness.rb` üzerinde modellenmiştir (çalışan
referans bağlantı şeması). `ScriptedProvider` yerine gerçek bir sağlayıcıyla
değiştirin.

```ruby
require "rubik"

root_dir = File.expand_path("~/my-agent-workspace")

# Config: defaults deep-merged with global + project YAML.
config = Rubik::Config.new(root_dir: root_dir)
config.set("models.default", { "provider" => "ollama", "name" => "qwen3.5:9b" })
spec = config.model_spec(:default)   # => {"provider"=>..., "name"=>..., "endpoint"=>...}

# Buffer: in-memory edits over the workspace, applied to disk atomically.
buffer_manager = Rubik::Buffer::Manager.new(root_dir: root_dir)
context_index  = Rubik::Context::Index.new(root_dir: root_dir)

# Toolbelt: built-in tools. Service kwargs resolve explicitly; anything you
# omit falls back to a fail-closed fresh default (Tools::Services FRESH table).
registry = Rubik::Tools::Registry.build_default(
  buffer_manager:   buffer_manager,
  context_index:    context_index,
  ast_graph:        Rubik::AST::Graph.new,
  adapter_registry: Rubik::Adapter::Registry.new,
  guard:            Rubik::Security::Guard.new,
  sandbox_runner:   Rubik::Sandbox::Runner.new(root_dir: root_dir),
  root_dir:         root_dir
)

# Provider contract (lib/rubik/llm/provider.rb): implement #complete OR
# #stream_chat — each derives the other. A blocking provider returns an
# LLM::Response; tool calls may ride `tool_calls:` (native) or be encoded in
# `text` as `{"tool": name, "args": {...}}` JSON (bare or ```json-fenced),
# which the loop parses (TurnExecutor.parse_tool_call).
class ScriptedProvider < Rubik::LLM::BaseProvider
  def initialize(responses)
    super()
    @responses = responses.dup
  end

  def complete(_messages, _opts = {})
    text = @responses.shift || '{"tool": "finish", "args": {"message": "done"}}'
    Rubik::LLM::Response.new(text: text)
  end
end

# Shell: döngünün işbirlikçilerini okuduğu minimal facade. Altı slotun tamamı
# nil olabilir; araçlar/akış için gerekenler dışında (harness üçünü nil geçirir).
# Post-apply senkronizasyonu isteğe bağlıdır (aşağıdaki sözleşmeye bakın):
# AutoApply.apply_and_sync ve ApplyBufferTool Rubik::ShellSync.call(shell, files)
# çağırır; shell sync_context_and_ast'e yanıt vermiyorsa no-op'tur.
Shell = Struct.new(:buffer_manager, :snapshot_store, :context_index,
                   :lsp_manager, :config, :runtime_manager)
shell = Shell.new(buffer_manager, nil, context_index, nil, config, nil)

agent = Rubik::Orchestrator::Loop.new(
  provider:      ScriptedProvider.new(['{"tool": "write_file", "args": {"path": "notes.txt", "content": "hi"}}']),
  tool_registry: registry,
  shell:         shell,
  max_steps:     25
)

result = agent.run("Create notes.txt saying hi")
result[:ok]      # => true
result[:steps]   # => 2 (loop.rb#turn_result: {ok:, steps:, tokens:, streamed:, loop_instance:})
result[:tokens]  # => {input: 0, output: 0}
result[:output]  # final assistant text (present on success)

# Düzenlemeler tampona düşer; memnun kaldığınızda diske yazın.
buffer_manager.apply! if buffer_manager.dirty?
# Veya diske yazma + post-apply senkronizasyonunu tek adımda yapın (minimal shell ile uyumlu):
Rubik::Orchestrator::AutoApply.apply_and_sync(buffer_manager, shell)
```

`Loop#run` imzası: `run(task_prompt, model: nil, plan_only: false,
goal_mode: false, initial_context: nil, conversation_history: [])`
(lib/rubik/orchestrator/loop.rb:130). Yukarıdaki sonuç hash'ini döndürür —
hata durumunda `:output` yerine `:error` (string) döner.

### Embedder Shell senkronizasyon sözleşmesi

`Rubik::ShellSync` (`lib/rubik/shell_sync.rb`, `require "rubik/shell_sync"` ile
bağımsız yüklenebilir) UI-bağımsız post-apply sözleşmesini tanımlar:

- **Zorunlu callback:** `sync_context_and_ast(files)` — arity 1; `files`,
  tampon `root_dir`'ine göre **göreli** yollar içeren bir dizidir. `nil`/boş
  `files` no-op'tur; dönüş değeri callback'in değeridir (no-op'ta `nil`).
  Gerçekleştirilmiş bir callback hata fırlatırsa
  `Rubik::Orchestrator::AutoApply::SyncFailedError`
  (`"index sync failed (changes ARE on disk)"`) olarak yüzeye çıkar.
- **İsteğe bağlı servisler:** `context_index`, `ast_graph`, `lsp_manager`,
  `cache_store` (`ShellSync::OPTIONAL_SERVICES`). Context/AST/LSP servisi
  olmayan bir host callback'i tamamen atlayabilir veya no-op olarak tanımlayabilir
  (`def sync_context_and_ast(_files); end`).
- **Kanonik uygulama:**
  `Rubik::ShellSync.sync!(files, root_dir:, context_index:, ast_graph: nil,
  lsp_manager: nil, cache_store: nil)` her göreli yol için
  `context_index.update_file(rel)` çağırır, diskte var olan dosyaları
  `ast_graph.index_file(full_path)` ile indeksler (silinmiş dosyalarda
  `ast_graph.remove_file(full_path)`), LSP senkronizasyonunu yalnızca
  `lsp_manager.enabled?` iken yapar (`sync_buffer_file`, `did_save_file`,
  `did_close_file`) ve `cache_store` verildiğinde
  `ast_graph.save_to_cache(cache_store)` çağırır. `context_index` çekirdektir;
  diğer üç servis isteğe bağlıdır. `REPL::Shell#sync_context_and_ast` buraya
  delege eder; embedder'lar REPL iç ayrıntılarına ihtiyaç duymaz.

`ShellSync.sync!` kullanan, REPL'e bağlı olmayan bir host:

```ruby
class EmbedderShell < Struct.new(:buffer_manager, :config, :runtime_manager, :output,
                                 :context_index, :ast_graph, :lsp_manager, :cache_store,
                                 keyword_init: true)
  def sync_context_and_ast(files)
    Rubik::ShellSync.sync!(files, root_dir: buffer_manager.root_dir,
                                  context_index: context_index, ast_graph: ast_graph,
                                  lsp_manager: lsp_manager, cache_store: cache_store)
  end
end
```

## 3. Çekirdek Nesneler

| Nesne | Sorumluluk | Önemli metotlar |
| :--- | :--- | :--- |
| `Rubik::Config` | Birleştirilmiş config deposu + model rolleri | `new(root_dir:, home_dir: nil)`, `fetch(key, default=nil)`, `set(key, value, persist: nil)` (→ `{ok:…}` sonuç hash'i), `on_change(prefix = nil, &block)` (→ abonelikten çıkma proc'u), `model_spec(role = :default)`; `ModelCatalog`: `upsert_provider_model(provider, model, context_limit:, persist: nil)`, `remove_provider_model`, `provider_spec` |
| `Rubik::LLM::Registry` | Sağlayıcı örnekleri + model kataloğu | `new(config = nil)`, `register(name, provider)`, `get(name)`, `get_for(spec)`, `list`, `catalog`, `context_limit_for`, `max_output_tokens_for` |
| `Rubik::LLM::Router` | Rol → sağlayıcı çözümlemesi | `new(config:, registry: nil)`, `route(task_type: :auto, prompt: "")` → `{provider:, model:, role:, spec:, context_limit:, max_output_tokens:}`, `stream_chat(messages, …, &block)` |
| `Rubik::LLM::BaseProvider` | Sağlayıcı sözleşmesi | `#complete(messages, opts = {})` → `LLM::Response` veya `LLM::Chunk` üreten `#stream_chat` (`done: true` sonlandırıcısı) implement edilir; `estimate_tokens` |
| `Rubik::Tools::Registry` | Toolbelt + şemalar | `Registry.build_default(buffer_manager:, root_dir:, …)` — servis override slot'ları: `guard, context_index, adapter_registry, ast_graph, task_manager, sandbox_runner, subagent_supervisor, dmesg` (bilinmeyen kwargs `ArgumentError` fırlatır); `register(tool, aliases: [], origin:)`, `get`, `list`, `schemas` (coeffect koşullu), `swap`, `unregister` |
| `Rubik::Buffer::Manager` | Tamponlanmış düzenlemeler, atomik apply | `new(root_dir:, …)`, `write(path, content, reset_baseline: false)`, `dirty?(path = nil)`, `apply!(target_paths = nil, policy: nil)` (baseline-hash çakışma denetimi; `policy: "overwrite"`), `last_conflicts`, `diff_all`, `add_root(path, rw: false)` |
| `Rubik::Runtime::Context` | Coeffect'ler + geri döndürülebilir etkiler | bkz. §4 |
| `Rubik::Runtime::Manager` | Reaktif bileşen yaşam döngüsü | `new(context = nil)`, `register_component(name, inject: [], requires: [], provides: [], config: {}, &factory)`, `provide`/`unprovide` (reaktif), `reconcile_all(changed_service: nil)`, `swap_component`, `dispose!` |
| `Rubik::Orchestrator::Loop` | Ajan döngüsü | `initialize(provider:, tool_registry:, shell:, max_steps:)` (ayrıca `warn_at_ratio:`, `model:`, `on_step:`, `context_limit:`, `max_output_tokens:`), `run(task_prompt, …)` → sonuç hash'i |
| `Rubik::ShellSync` | UI-bağımsız embedder Shell senkronizasyon sözleşmesi | `REQUIRED_CALLBACKS`, `OPTIONAL_SERVICES`, `supported?(shell)`, `call(shell, files)`, `sync!(files, root_dir:, context_index:, ast_graph: nil, lsp_manager: nil, cache_store: nil)` (bkz. §2) |

`ComponentFiber` durumları: `[:unloaded, :pending, :active, :failed, :disposed]`
(lib/rubik/runtime/fiber.rb:46). Factory, `factory.call(sub_context, config)`
şeklinde çağrılır.

## 4. Context Protokolü (kısaca)

`Rubik::Runtime::Context`, AGENTS.md sözleşmesini uygular: **geri
döndürülebilir etkiler** (revertible effects, §1.A) — her yan etki tersini
`on_dispose`/`register_disposable` aracılığıyla kaydeder ve `dispose`, bunları
katı LIFO sırasıyla geri sarar; **coeffect'ler** (§1.B) — bağımlılıklar, açık
bir context zinciri üzerinden `provide`/`require` ile bildirilip çözümlenir
(kanonik anahtarlar `Rubik::Coeffects` içinde, legacy takma adlar saydamca
çözülür), asla ambient singleton'lar üzerinden değil. `provide`, anahtar
başına tam olarak bir silme-tersi tutar (yeniden provide etmek değeri
değiştirir; `unprovide` simetrik biçimde geri çeker), `extend`, ebeveyniyle
birlikte dispose edilen bir alt context'i kapsama alır ve başarısız bir ters
işlem hata-izolelidir: drenajı yarıda kesmeden kayda geçirilir (bkz.
`last_dispose_errors`, §5). Aktivasyon ortasında hata fırlatan bir factory,
kısmi ters işlemlerini atomik olarak geri alır (§2 — fiber `Active → Failed`).

Host tarafındaki reaktif bağlantı şeması:

```ruby
manager = Rubik::Runtime::Manager.new
manager.register_component("cache", inject: ["config"], provides: []) do |ctx, cfg|
  svc = CacheService.new(ctx.require("config"))
  ctx.on_dispose { svc.shutdown }    # inverse-by-construction
  svc
end
manager.provide("config", config)    # reactive: activates pending fibers
manager.dispose!                     # full LIFO unwind
```

## 5. Hata Sözleşmeleri

| Hata | Fırlatan | Anlam |
| :--- | :--- | :--- |
| `Rubik::Error` | gem kökü | Rubik hataları için temel sınıf |
| `Rubik::LLM::ClientError` | sağlayıcılar/HTTP istemcisi (llm/client.rb) | Sağlayıcı isteği başarısız; `RateLimitError < ClientError` `retry_after` ekler |
| `Rubik::Buffer::InvalidPathError` | `Buffer::Manager#sanitize_path`/`write` | Kök/ek kök dizinler/izinli dizinler dışında kalan yol (traversal engellenir) |
| `Rubik::Runtime::CoeffectMissingError` | `Context#require` | Bildirilen coeffect, tüm context zincirinde karşılanmıyor |
| `Rubik::Runtime::ContextDisposedError` | `Context#extend` | Dispose edilmiş bir context'in extend edilmesi (fail fast — fallback yok) |

Sağlayıcı `ClientError`'ları döngü içinde kurtarılır (retry/switch); yalnızca
sözleşme ihlalleri host'a yansır.

## 6. Sonraki Adımlar

- [Test kılavuzu](../development/testing.md) — bu belgedeki örneğin
  modellendiği scripted harness.
- [Yapılandırma kılavuzu](../how-to/configuration.md) — config dosyaları,
  kapsamlar, model rolleri ve provider spec'leri.
- [Yerleşik araç kataloğu](../../TOOLS.md) — araçlar, şemalar ve özel araçlar.
- [Mimari](../explanation/architecture.md) ve
  [eklenti kılavuzu](../how-to/plugins.md) — runtime ve plugin barındırma.
- [Güvenlik uygulamaları](../../SECURITY.md) — komut denetimleri, çalışma alanı
  sınırları ve sandbox davranışı.

---

## 7. Headless çekirdek komut/olay sözleşmesi (v1.0)

> Bu bölüm İngilizce kaynak ([api.md](api.md)) ile eşitlenmemiş olabilir; çelişki halinde İngilizce sürüm esastır.

Issue #1375, herhangi bir ön yüz (TUI, editör eklentisi, web, betik) ile Rubik
ajan çekirdeği arasında açık, sürümlü bir sınır tanımlar. Çekirdek konsolu ne
okur ne yazar; ön yüz çekirdeği yalnızca komutlarla sürer ve JSON-serializable
olayları tüketir.

### Giriş noktaları ve sürümleme

- `require "rubik/api"`: yalnızca sözleşme — `API_VERSION` (`"1.0"`), `COMMANDS`,
  `EVENTS`, olay oluşturma/doğrulama yardımcıları ve `Rubik::API::Error` ailesi.
  `repl/`, `ui/` veya Reline yüklemez.
- `require "rubik/api/core"`: uygulama — `HeadlessCore`, `EventStream`,
  `ApprovalGate`, `EventedProvider`, `CommandHost`. Yine `repl/`, `ui/` veya
  Reline yüklemez.

Sürümleme: her olayda `"v"` alanı `API_VERSION` taşır. `1.x` içinde yeni olay
türü/isteğe bağlı alan eklemek uyumludur; alan kaldırma veya değiştirme ana
sürüm artışı gerektirir.

### Komutlar ve olaylar

Komutlar: `submit_prompt`, `cancel`, `resolve_approval`, `run_command`,
`subscribe`, `unsubscribe`, `snapshot` (+ `notify`). `subscribe` filtresi
abone olunurken doğrulanır; geri çağrı (callback) teslimatı `seq` sırasını
garantiler ve engellemeyen/kısa olmalıdır (kuyruk aboneliği önerilir).
`API_EVENTS` kodu ön yüz geliştiricileri için ayrılmıştır; çekirdek olayları
doğrudan `EventStream` üzerinden yayınlar. `API_APPROVAL` onayı sonrası aynı
çağrının iç `UI_APPROVAL` onayı ikinci bir `approval_requested` üretmeden
kısa devre yapılır.
Olaylar (`v`, `seq`, `ts`, `session_id`, `turn_id`, `type` ortak alanlarıyla):
`turn_started`, `turn_finished`, `assistant_delta`, `assistant_message`,
`tool_call`, `tool_result`, `approval_requested`, `approval_resolved`,
`notice`, `buffer_changed`, `error`.

Tam alan tabloları, örnek istemci, `ctx`/`on_dispose` yaşam döngüsü ve ilk
kesit sınırlamaları için İngilizce kaynağa bakın.

---

[English source](api.md) · [Belge dizini](../index.md) · [Türkçe README](../../README.tr.md).
