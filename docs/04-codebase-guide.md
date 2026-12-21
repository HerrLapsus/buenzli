# buenzli — Living Codebase Guide

> **Last Updated:** Phase 3 In Progress (GitHub PR Adapter + Basic Post-Merge Check)  
> **Purpose:** Single-stop map of how `buenzli` works—updated at the end of every milestone so the owner can inspect any subsystem without gating every PR.

---

## 1. Module Map

| Path | Language | Responsibility | Status |
| :--- | :--- | :--- | :--- |
| `backend/src/buenzli.gleam` | Gleam | CLI entrypoint (`argv` → `cli.run` → exit code via `proc.halt`) | **Phase 1 Done** |
| `backend/src/buenzli/review.gleam` | Gleam | Pure review domain (`Facet`, `Severity`, `RiskLevel`, `RunnerSource`, `Finding`, `QualityBar`, $O(k \log k)$ multi-model cluster merger, `evaluate_bar`, `apply_settled`) | **Phase 1 Done** |
| `backend/src/buenzli/diff.gleam` | Gleam | Pure $O(n)$ unified-diff parser (hunk counts, renames, CRLF, deleted files), targeted snippet extractor, and strict $O(\text{max\_bytes})$ excerpt truncator | **Phase 1 Done** |
| `backend/src/buenzli/config.gleam` | Gleam | Zero-dep `.buenzli.yml` parser (quote/comment-aware) & polynomial two-pointer glob matcher (`*`, `**`, `?`, Windows/POSIX paths) | **Phase 1 Done** |
| `backend/src/buenzli/prompt.gleam` | Gleam | 8 specialist facet prompt builders, neutralized untrusted PR/diff fences, and single-pass UTF-8 context budgets | **Phase 1 Done** |
| `backend/src/buenzli/codec.gleam` | Gleam | Fenced-first + multi-candidate JSON extractor, strict `gleam_json` facet decoder, `--json` review & `--settle` codecs | **Phase 1 Done** |
| `backend/src/buenzli_proc_ffi.erl` + `proc.gleam` | Erlang / Gleam | Safe argv-only `open_port({spawn_executable, ...})` runner (zero shell), OS-PID watchdog cleanup, UTF-8 sanitization, monotonic clock, exit code | **Phase 1 Done** |
| `backend/src/buenzli/runner.gleam` | Gleam | ToS-compliant (`INV-06`) adapters: official read-only CLI headless modes (`claude`, `codex`, `gemini-cli`) + official HTTP APIs (`anthropic`, `openai`, `openai-compat`, `gemini`) | **Phase 1 Done** |
| `backend/src/buenzli/orchestrator.gleam` | Gleam | Isolated BEAM/OTP sliding-window parallel facet pool with crash/timeout isolation and multi-model merging | **Phase 1 Done** |
| `backend/src/buenzli/git.gleam` | Gleam | Isolated `git merge-base` + `git diff --no-ext-diff --no-textconv`, symlink-safe bounded `.buenzli.yml` & `AGENTS.md`/`CLAUDE.md`/`docs/*.md` loader | **Phase 1 Done** |
| `backend/src/buenzli/github.gleam` | Gleam | Isolated (`INV-03`/`INV-06`) official `gh` CLI adapter: read-only PR loading (`--pr`), explicit confirmed PR comment publishing, and basic post-merge CI status + first error excerpt | **Phase 3 Done** |
| `backend/src/buenzli/render.gleam` | Gleam | Pure Markdown renderer (verdict, provenance, inline referenced code hunks, hint answers, takeaways, failures) + dry-run summary | **Phase 1 Done** |
| `backend/src/buenzli/cli.gleam` | Gleam | `buenzli review`, `serve`, `post-merge`, and `comment` flag parser & pipelines (`--pr`, `--dry-run`, `--json`, `--require-ready`, `--require-pass`, `--confirm`, `--settle`, `--hint`, `--port`) | **Phase 3 Done** |
| `backend/src/buenzli/state.gleam` | Gleam | Bounded OTP review state & monitored SSE pub-sub actor (findings, status updates, per-finding chat history) | **Phase 2 Done** |
| `backend/src/buenzli/server.gleam` | Gleam | Loopback-only HTTP + SSE API (`mist`, DNS-rebinding & Origin guards, `buenzli serve`, PR review/publish & `/api/post-merge/:target`) | **Phase 3 Done** |
| `apps/desktop/src/` | TypeScript / SolidJS | Finding-centric desktop workbench (`api.ts`, `App.tsx`, `ReviewLauncher`, `DiffSnippet`, `FindingChat`: PR review, basic post-merge check, filters, cross-model comparison, inline hunks, chat, SSE) | **Phase 3 Done** |
| `apps/desktop/src-tauri/` | Rust | Razor-thin Tauri v2 desktop window & backend lifecycle | Skeleton (Phase 3 next) |
| `apps/tui/` | Rust (`ratatui`) | Thin keyboard-first TUI client (`models.rs`, `api.rs`, `app.rs`, `ui.rs`, `main.rs`: PR review, post-merge modal, SSE live updates, filters, inline hunks, model comparison, chat, launcher, OSC 52 copy) | **Phase 3 Done** |

---

## 2. End-to-End Data Flow (Phase 3)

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

## 3. Gleam Patterns in `buenzli`

- **Algebraic Data Types & Exhaustive Matching:** `Facet`, `Severity`, `RunnerSpec`, `BarVerdict`, and `Command` across `review.gleam`, `runner.gleam`, and `cli.gleam` guarantee compiler-checked coverage whenever a new facet, runner, or CLI command is added.
- **Record Update Syntax & Immutability:** `Finding(..primary, severity: severity)` (`review.gleam`), `ParserState(..state, ...)` (`diff.gleam`), and `ReviewOptions(..opts, ...)` (`cli.gleam`) update single fields cleanly without mutation.
- **Tail-Recursive Linear Accumulators:** `sweep_clusters` (`review.gleam`), `take_within_bytes` (`diff.gleam`, `prompt.gleam`), and `match_segment_loop` (`config.gleam`) stay $O(n)$ on singly-linked lists with zero quadratic appends or exponential backtracking.
- **`use` Expressions with `gleam/dynamic/decode`:** `codec.gleam` (`raw_finding_decoder`) and `runner.gleam` (`extract_anthropic_text`, `extract_openai_text`, `extract_gemini_text`) compose typed JSON decoders cleanly with `decode.field` and `decode.optional_field`.
- **Erlang FFI & Monitored BEAM Processes:** `buenzli_proc_ffi.erl` + `proc.gleam` demonstrate safe `{spawn_executable, Exe}` ports with an independent monitor watchdog and `init:stop/1` graceful shutdown, while `orchestrator.gleam` shows mailbox-isolated coordinator processes (`process.spawn`), unlinked monitored workers (`process.spawn_unlinked` + `process.monitor` + `process.Selector`), and crash/timeout recovery.
- **Function-Type Dependency Injection:** `orchestrator.Executor` lets `orchestrator_test.gleam` exercise real parallel BEAM concurrency, panics, and timeouts deterministically without touching the network or disk.
