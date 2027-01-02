# Rubik Documentation

Use this index to find installation instructions, operating guides, API details,
and explanations of Rubik's runtime. Start with the
[README](../README.md) for a short overview and quickstart.

## Tutorial

Learning-oriented lessons designed to guide newcomers through an end-to-end task.

- [First session](tutorials/first-session.md) — install Rubik, connect a provider,
  and review a staged change.

## How-to guides

Problem-oriented, step-by-step recipes for completing specific tasks.

- [Installation](how-to/installation.md) — install the gem or run from a source
  checkout, including platform notes.
- [Connect a provider](how-to/connect-a-provider.md) — add an LLM provider with
  the interactive connect wizard.
- [Configuration](how-to/configuration.md) — configure providers, models, tools,
  workspace, and runtime behavior.
- [Language servers](how-to/language-servers.md) — connect and troubleshoot LSP servers.
- [Plugins](how-to/plugins.md) — install, trust, and reload plugins.

## Reference

Information-oriented technical descriptions, syntax catalogs, and specifications.

- [Ruby API](reference/api.md) — embed Rubik in a Ruby application, including the versioned headless-core command/event contract.
- [REPL commands](reference/commands.md) — command syntax and behavior.
- [Environment variables](reference/environment.md) — variables read by Rubik.
- [Built-in tools](../TOOLS.md) — generated tool catalog (currently written in Turkish), including the `vakanuvis` chronicler (recall / record / forget / digest / topics / digest_status).

## Explanations

Understanding-oriented discussions clarifying architecture, contracts, and design rationale.

- [Architecture](explanation/architecture.md) — runtime domains and design.
- [PowerShell classifier parity](explanation/powershell-classifier-parity.md) —
  audit of `Parsers::PowerShell` and `PwshRules` gaps gating Windows `pwsh` default routing.
- [Runtime repair](explanation/runtime-repair.md) — service verification,
  promotion, rollback, and persistence contracts.
- [Self-evolution](explanation/self-evolution.md) — synthesized tools and runtime
  extensions.
- [Security practices](../SECURITY.md) — command checks, workspace boundaries,
  sandbox behavior, and vulnerability reporting.
- [Spatiotemporal composability protocol](../AGENTS.md) — lifecycle invariants
  and agent-facing project instructions.

## Development

- [Testing](development/testing.md) — run and write the test suite.
- [Contributing](../CONTRIBUTING.md) — development setup and pull request
  workflow.

## Project information

- [Code of Conduct](../CODE_OF_CONDUCT.md)
- [Changelog](../CHANGELOG.md)
- [Attributions](../ATTRIBUTION.md)
- [License](../LICENSE)

## Turkish translations

Turkish pages sit beside their English sources and may lag behind. The English
pages are authoritative; each translation states this at the top.

- [Türkçe README](../README.tr.md)
- [Yapılandırma](how-to/configuration.tr.md)
- [Sağlayıcı bağlama](how-to/connect-a-provider.tr.md)
- [Dil sunucuları](how-to/language-servers.tr.md)
- [Eklentiler](how-to/plugins.tr.md)
- [Ruby API](reference/api.tr.md)
- [REPL komutları](reference/commands.tr.md)
- [Ortam değişkenleri](reference/environment.tr.md)
- [Mimari](explanation/architecture.tr.md)
- [Öz-evrim](explanation/self-evolution.tr.md)
- [Testler](development/testing.tr.md)

---

Return to the [README](../README.md).
