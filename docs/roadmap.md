# Zpi Roadmap (`v0.6.5` → `v0.7.0`)

This roadmap outlines Zpi's evolution from `v0.6.4` (sub-3 MB standalone binaries, 1.73 MB Linux headless builds, 5x faster release CI) to the `v0.7.0` stability milestone.

## Architectural Invariants (Non-Goals & Guarantees)

Every milestone below preserves Zpi's core engineering commitments:

- **Zero runtime tax**: Core CLI, TUI, headless runtime, and official plugins ship as native Zig binaries with zero Node.js, Python, or Electron dependency.
- **Explicit trust boundaries**: Untrusted workspace code (`AGENTS.md`, project skills, project hooks, project MCP configs) is never executed or trusted implicitly.
- **Bounded resources**: Filesystem checkpoints, off-context indexes, tool outputs, approval registries, and background tasks remain strictly memory- and disk-bounded.
- **Freestanding WASM parity**: Core context, compaction, provider wire codecs, and Context Mode 2.0 indexing remain 0-import `wasm32-freestanding` compatible.

---

## `v0.6.5` — Daily Reliability, Structural Retrieval & Ecosystem Interop *(Implemented)*

Focus: Turning Zpi into a resilient daily-driver coding agent with durable rollbacks, structure-aware retrieval, universal skill reuse, and cost/outage-aware routing.

- **Persistent Checkpoints & Branch Rollback (`/rewind`)**
  - Session-bound atomic `0600` sidecar persistence (`<session>.checkpoints.json`) surviving restarts and `/resume` with `(workspace_root, session_path, session_inode)` + leaf validation, canonical path-traversal/symlink rejection, and atomic file replacement.
  - `/rewind diff [last|<N>]` previews exact workspace deltas against current disk state before applying (explicitly flagging oversized, non-regular, or unreadable files).
  - Non-destructive branch rollback (`/rewind <N> --branch [--summary]`) validates/prepares branch navigation and persists a complete pre-rewind safety snapshot before mutating workspace files, enabling bidirectional undo/redo across conversation branches.
- **Context Mode 2.0 (Structure-Aware Indexing)**
  - Pure-Zig freestanding structural extractor (`src/core/structure_index.zig`) covering Zig, Rust, Go, Python, JS/TS, C-like languages, Markdown (H1–H6, delimiter/length-aware code fences), unified `git diff` files/hunks, JSON top-level keys (pretty and minified), and log diagnostics.
  - Compact digests include structural outlines (`fn`/`type`/`test`/`heading`/`diff` with line ranges) alongside key error signals.
  - Structure-aligned BM25 chunking with `camelCase`/`snake_case` identifier splitting, overlapping nested-section deduplication, selective symbol-name boosting, and byte-capped paginated outlines (`outline=true`); `context_search(kind, symbol)` and `context_read(outline=true | symbol=...)` share identical argument validation and persisted `content_kind` across native CLI and `zpi-core.wasm`.
- **Universal `SKILL.md` Ecosystem Compatibility**
  - Multi-ecosystem discovery across `~/.agents/skills`, `~/.zpi/agent/skills`, `~/.claude/skills`, `~/.codex/skills`, `~/.opencode/skills`, `settings.json` `skillPaths`, and (only with `--trust-project-skills`) the matching 5 project roots.
  - Symlinked skill directory support with canonical-path cycle protection (compatible with `npx skills add`).
  - Broad YAML frontmatter subset: multiline `description: >` / `|`, column-0 isolation for nested `metadata:`, `user-invocable`, `argument-hint`, `allowed-tools` (inline & list, surfaced as prompt metadata rather than automatic runtime permission grants), `license`, bounded `$ARGUMENTS`/`$1`..`$9`/`${CLAUDE_SKILL_DIR}` substitution, bundled `references/`/`scripts/`/`assets/` inventory, and `/skills` + `zpi doctor` untrusted project skill hints.
- **Tiered Model Routing & Provider Fallbacks (`routing`)**
  - Role-based model tiering in `settings.json`: `routing.compaction` (for `/compact`, auto-compaction, and `/tree --summary`, with automatic primary fallback), `routing.subagent`, and `routing.subagentReadOnly` (overridden by explicit per-task `model`).
  - Ordered primary fallback chain (`routing.fallbacks`) triggered after retry exhaustion on transient 429/5xx/network failures when no partial output has been emitted yet, surfaced in `/settings`.

---

## `v0.6.6` — Security Hardening, Prompt/Skill Governance & CI Automation Budgets *(In Progress)*

Focus: Delivering the security boundary hardening, prompt/skill ergonomics, model discovery upgrades, and non-interactive CI budget controls as a focused, high-confidence release ahead of the multi-session daemon milestone.

- **Security & Permission Boundary Hardening *(Implemented on `main`)***
  - Explicit `--permission-mode` (`interactive`, `once_only`, `deny`) with fail-stop enforcement across CLI, ACP, RPC, and `code_exec` bridges.
  - Endpoint-credential binding across `init`, `auth login`, `auth set`, `models sync`, and legacy `auth.json` entries; native read-only / Plan mode write guards, shell hook command redaction, atomic ACP `session/new` persistence, and Windows strict-isolation + `MoveFileExW` self-update fixes.
- **Prompt Customization & Tiered Skill Disclosure *(Implemented on `main`)***
  - User-level `~/.zpi/agent/SYSTEM.md` and `APPEND_SYSTEM.md` overrides with automatic fallback to built-in prompts.
  - Tiered skill prompt disclosure with an on-demand `skill_search` tool to keep default prompts compact when many skills are installed.
- **Model Discovery, Distribution Channels & ACP v1 SDK *(Implemented on `main`)***
  - Custom provider enrichment from `models.dev`, automatic `/models` endpoint probing during `zpi init`, `ZPI_MODELS_JSON` whole-provider replacement, TUI/ACP runtime model & credential hot-reload, opt-in Keenable `web_search`, and polished TUI model picker.
  - Verified Nightly & PR Preview distribution channels (`zpi-core.wasm` + SDK archive verification) and extracted native `acp_sdk` v1 (`ExitPlanMode` approval, standalone Zig Worker helper).
- **CI Execution Budgets & Official `zpi-action` *(Implemented on `main`)***
  - Hard execution budgets (`--max-cost <usd>`, `--timeout <sec>`) paired with existing `--max-turns`, `--output-schema`, and `--permission-mode deny`, emitting deterministic exit codes (`3` / `124` / `1`) and structured JSON termination reasons (including subagent cost aggregation).
  - Ready-to-use GitHub Action (`action.yml` / `zpi-action`) powered by the `1.73 MB` Linux headless archive with SHA-256 verification and turnkey recipes in `examples/github-actions/` for PR review, CI failure diagnosis, and issue triage (see [`docs/github-action.md`](github-action.md)).

---

## `v0.6.7` — Headless Daemon (`zpi serve`) & Structured Autonomous Loops (`/goal` v2) *(Planned)*

Focus: Turning Zpi's `1.73 MB` Linux `-Dtui=none` binary and `87.2 MiB` 32-session footprint into a best-in-class headless agent runtime for servers, containers, and remote control.

- **Persistent Multi-Session Daemon (`zpi serve` & `zpi attach`)**
  - Single long-lived daemon hosting bounded concurrent workspaces, sessions, background jobs, and permission approval queues over authenticated HTTP / WebSocket / SSE (loopback or `0600` Unix domain socket by default with high-entropy bearer token auth).
  - `zpi attach <session>` lets local terminals detach/reattach cleanly without interrupting running turns; exposes a clean control surface for `zpi-web`, editor clients, and remote controllers (e.g. mobile/Telegram/WebRTC bridges).
- **Structured Autonomous Loops (`/goal` v2)**
  - Upgrade `/goal` from flat iteration retries into a bounded multi-stage task DAG with per-stage verification commands, diagnostic failure feedback, stage-level `/rewind` checkpoints, cost/time circuit breakers, and auditable completion summaries.

---

## `v0.6.8` — Windows Production Readiness & Flagship ACP Experience *(Planned)*

Focus: Closing the remaining platform and editor gaps so Zpi feels native across every major developer environment.

- **Windows Graduation from Preview**
  - Evaluate and ship native Windows confinement primitives: Job Object process-tree cleanup and Restricted Token / AppContainer workspace isolation.
  - Automated E2E coverage on Windows Terminal (`pwsh` / Git Bash PTY, clipboard paste/copy, clean-profile `install.ps1` + `zpi update` verification) to remove the Preview label.
- **Flagship ACP (Agent Client Protocol) Experience**
  - Deepen `--mode acp` across Zed, Neovim, JetBrains, and VS Code ACP clients: workspace `pathAccess` approval negotiation, structured inline diff previews, persistent session restore, and `/rewind` checkpoint hooks directly from editors.

---

## `v0.7.0` — Stable Contracts & Reproducible Real-World Benchmarks *(Target Milestone)*

Focus: Consolidating `v0.6.5`–`v0.6.8` into a production-stable minor release backed by hard engineering evidence.

- **Frozen Public Contracts**
  - Stabilize JSONL RPC v1, Native Plugin ABI, and `settings.json` schema with documented migration guarantees and backwards-compatibility tests.
- **Project-Level Trusted Hooks (Opt-In)**
  - Add `--trust-project-hooks` with explicit content-hash binding and read-only snapshot execution to prevent TOCTOU tampering, plus preset security profiles (`--profile offline`, `--profile ci-strict`).
- **Reproducible Real-Repository Coding Benchmarks**
  - Complement startup/memory microbenchmarks with open, reproducible multi-step bug-fix and refactor benchmarks comparing Zpi against peer CLI agents on identical models across **total tokens consumed, USD cost, wall-clock completion time, and peak RSS** — quantifying Context Mode 2.0 and tiered routing savings end-to-end.
