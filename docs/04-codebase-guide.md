# buenzli — Living Codebase Guide

> **Last Updated:** All Phases (1–3) Complete (Gleam CLI + Loopback HTTP/SSE Server + SolidJS/Tauri Desktop + Rust `ratatui` TUI + GitHub PR & Basic Post-Merge Check + Cross-Platform Release Packaging)  
> **Purpose:** Single-stop map of how `buenzli` works—updated at the end of every milestone so the owner can inspect any subsystem without gating every PR.

---

## 1. Module Map

| Path | Language | Responsibility | Status |
| :--- | :--- | :--- | :--- |
| `backend/src/buenzli.gleam` | Gleam | CLI entrypoint (`argv` → `cli.run` → exit code via `proc.halt`) | **Complete** |
| `backend/src/buenzli/review.gleam` | Gleam | Pure review domain (`Facet`, `Severity`, `RiskLevel`, `RunnerSource`, `Finding`, `QualityBar`, $O(k \log k)$ multi-model cluster merger, `evaluate_bar`, `apply_settled`) | **Complete** |
| `backend/src/buenzli/diff.gleam` | Gleam | Pure $O(n)$ unified-diff parser (hunk counts, renames, CRLF, deleted files), targeted snippet extractor, and strict $O(\text{max\_bytes})$ excerpt truncator | **Complete** |
| `backend/src/buenzli/config.gleam` | Gleam | Zero-dep `.buenzli.yml` parser (quote/comment-aware) & polynomial two-pointer glob matcher (`*`, `**`, `?`, Windows/POSIX paths) | **Complete** |
| `backend/src/buenzli/prompt.gleam` | Gleam | 8 specialist facet prompt builders, per-finding chat prompt builder, neutralized untrusted PR/diff fences, and single-pass UTF-8 context budgets | **Complete** |
| `backend/src/buenzli/codec.gleam` | Gleam | Fenced-first + multi-candidate JSON extractor, strict `gleam_json` facet decoder, `--json` review & `--settle` codecs | **Complete** |
| `backend/src/buenzli_proc_ffi.erl` + `proc.gleam` | Erlang / Gleam | Safe argv-only `open_port({spawn_executable, ...})` runner (zero shell), `run`/`run_stdout`/`run_prefix` modes, OS-PID watchdog cleanup, UTF-8 sanitization, monotonic clock, exit code | **Complete** |
| `backend/src/buenzli/runner.gleam` | Gleam | ToS-compliant (`INV-06`) adapters: official read-only CLI headless modes (`claude`, `codex`, `gemini-cli`) + official HTTP APIs (`anthropic`, `openai`, `openai-compat`, `gemini`) | **Complete** |
| `backend/src/buenzli/orchestrator.gleam` | Gleam | Isolated BEAM/OTP sliding-window parallel facet pool with crash/timeout isolation and multi-model merging | **Complete** |
| `backend/src/buenzli/git.gleam` | Gleam | Isolated `git merge-base` + `git diff --no-ext-diff --no-textconv`, symlink-safe bounded `.buenzli.yml` & `AGENTS.md`/`CLAUDE.md`/`docs/*.md` loader | **Complete** |
| `backend/src/buenzli/github.gleam` | Gleam | Isolated (`INV-03`/`INV-06`) official `gh` CLI adapter: read-only PR loading (`--pr`), explicit confirmed PR comment publishing, short-SHA expansion, and basic post-merge CI status + first error excerpt | **Complete** |
| `backend/src/buenzli/render.gleam` | Gleam | Pure Markdown renderer (verdict, provenance, dynamic code fences, inline referenced code hunks, hint answers, takeaways, failures) + dry-run summary | **Complete** |
| `backend/src/buenzli/cli.gleam` | Gleam | `buenzli review`, `serve`, `post-merge`, and `comment` flag parser & pipelines (`--pr`, `--dry-run`, `--json`, `--require-ready`, `--require-pass`, `--confirm`, `--settle`, `--hint`, `--port`) | **Complete** |
| `backend/src/buenzli/state.gleam` | Gleam | Bounded OTP review state & monitored SSE pub-sub actor (active `repo_dir`, per-review `repo_dir` isolation, findings, status updates, per-finding chat history, concurrent review & subscriber caps) | **Complete** |
| `backend/src/buenzli/server.gleam` | Gleam | Loopback-only HTTP + SSE API (`mist`, fail-closed `Host` & `Origin`/CORS guards, bounded body streaming, dynamic `POST /api/repo` switcher, PR review/publish & `/api/post-merge/:target`) | **Complete** |
| `apps/desktop/src/` | TypeScript / SolidJS | Finding-centric desktop workbench (`api.ts`, `helpers.ts`, `App.tsx`, `ReviewLauncher`, `DiffSnippet`, `FindingChat`: topbar repo switcher, PR review, basic post-merge check, filters, cross-model comparison, inline hunks, chat, SSE) | **Complete** |
| `apps/desktop/src-tauri/` | Rust | Razor-thin Tauri v2 desktop window & managed loopback backend lifecycle (`BackendManager`: auto-discovers self-contained bundled `erlang-runtime` + `backend-shipment` or dev `backend/gleam.toml`, clean process-tree teardown, strict CSP) | **Complete** |
| `apps/tui/` | Rust (`ratatui`) | Thin keyboard-first TUI client (`models.rs`, `api.rs`, `app.rs`, `ui.rs`, `main.rs`: PR review, scrollable post-merge modal, SSE live updates, filters, inline hunks, model comparison, chat, launcher, terminal sanitizer, OSC 52 copy) | **Complete** |
| `.github/workflows/release.yml` | GitHub Actions | 3-OS release pipeline exporting portable Gleam `erlang-shipment`, `buenzli-tui` binaries, self-contained `buenzli-desktop` + `backend-shipment` + native `erlang-runtime` packages (with zero-PATH smoke tests), and `SHA256SUMS.txt` | **Complete** |

---

## 2. End-to-End Data Flow

```mermaid
flowchart LR
  CLI["buenzli review / serve / post-merge / comment (cli.gleam)"] --> Git["git.gleam (git diff + .buenzli.yml + AGENTS.md)"]
  CLI --> GH["github.gleam (Official gh CLI: PR diff, confirmed comment, post-merge CI)"]
  Git --> Diff["diff.gleam + config.gleam (Pure Hunk & Glob Filter)"]
  GH --> Diff
  Diff --> Prompt["prompt.gleam (8 Facet + Finding Chat Prompts)"]
  Prompt --> Orch["orchestrator.gleam (Isolated BEAM/OTP Sliding Pool)"]
  Orch -->|"Parallel (Runner, Facet)"| Run["runner.gleam (ToS-Compliant CLIs & HTTPS APIs)"]
  Run --> Codec["codec.gleam (Fenced-First Strict JSON Decoder)"]
  Codec --> Merge["review.gleam (O(k log k) Cluster Merger & Bar)"]
  Merge --> Out["render.gleam (Markdown + Inline Hunks) / --json"]
  Merge --> State["state.gleam (Bounded OTP Store + Monitored SSE PubSub)"]
  State --> API["server.gleam (Loopback mist HTTP + SSE)"]
  GH --> API
  API --> GUI["apps/desktop (Tauri v2 + SolidJS)"]
  API --> TUI["apps/tui (Rust ratatui)"]
```

---

## 3. Language Patterns Index (Learning Map)

### Gleam & BEAM (`backend/`)
- **Algebraic Data Types & Exhaustive Matching:** `Facet`, `Severity`, `RunnerSpec`, `BarVerdict`, `PostMergeTarget`, and `Command` across `review.gleam`, `runner.gleam`, `github.gleam`, and `cli.gleam` give compiler-enforced exhaustiveness whenever a facet, runner, or subcommand changes.
- **Record Update Syntax & Immutability:** `Finding(..primary, severity: severity)` (`review.gleam`), `ParserState(..state, ...)` (`diff.gleam`), and `ReviewOptions(..opts, ...)` (`cli.gleam`) update single fields cleanly without mutation.
- **Tail-Recursive Linear Accumulators:** `sweep_clusters` (`review.gleam`), `take_within_bytes` (`diff.gleam`, `prompt.gleam`), `match_segment_loop` (`config.gleam`), and `sanitize_marker_loop` (`github.gleam`) keep processing $O(n)$ on linked lists.
- **`use` Expressions with `gleam/dynamic/decode`:** `codec.gleam`, `runner.gleam`, and `github.gleam` compose strict typed JSON decoders with `decode.field` / `decode.optional_field`.
- **Erlang FFI & Monitored OTP Processes:** `buenzli_proc_ffi.erl` + `proc.gleam` demonstrate safe `{spawn_executable, Exe}` ports (`run`, `run_stdout`, `run_prefix`) with an OS-PID monitor watchdog; `orchestrator.gleam` and `state.gleam` show monitored unlinked workers, actor-serialized state, and atomic FIFO SSE snapshots.
- **Function-Type Dependency Injection:** `orchestrator.Executor` and `server.ServerConfig` make BEAM concurrency, timeouts, crashes, HTTP security headers, and GitHub adapter edge cases 100% deterministically testable without network or disk side effects.

### SolidJS (`apps/desktop/src/`)
- **Fine-Grained Store Reconciliation:** `App.tsx` pairs `createStore` + `reconcile(record, { key: "id" })` with `createMemo(() => reviewStore.review?.id ?? null)` so SSE updates mutate only changed DOM nodes without tearing down the `EventSource`.
- **O(1) Selection Highlighting:** `createSelector(selectedFindingId)` updates only the previously and newly selected finding cards when navigating with `j`/`k`.
- **Strict Zero-Inline CSP:** `tauri.conf.json` enforces loopback-only `connect-src` and zero `'unsafe-inline'` scripts/styles.

### Rust (`apps/tui/` & `apps/desktop/src-tauri/`)
- **RAII Terminal & Process Cleanup:** `TerminalGuard` (`apps/tui/src/main.rs`) restores raw mode and alternate screen on normal exit or panic; `BackendManager` (`apps/desktop/src-tauri/src/lib.rs`) spawns argv-only backend children (`Stdio::null()`, Windows `CREATE_NO_WINDOW`) and reaps them cleanly on `RunEvent::Exit` and `Drop`.
- **Untrusted Terminal Sanitization:** `sanitize_terminal_text` (`apps/tui/src/app.rs`) strips ANSI CSI/OSC/DCS escapes, C0/C1 control codes, and Unicode BiDi overrides before rendering untrusted repo/LLM strings in `ratatui`.
- **Async Non-Blocking Lifecycle Commands:** `apps/desktop/src-tauri/src/lib.rs` offloads loopback TCP polling and child process readiness checks to `tauri::async_runtime::spawn_blocking` while keeping lock scopes minimal (`StartingResetGuard`) so the UI thread never stalls.
