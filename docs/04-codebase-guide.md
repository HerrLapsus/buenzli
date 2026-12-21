# buenzli — Living Codebase Guide

> **Last Updated:** Phase 0 (Repository Initialization)  
> **Purpose:** Single-stop map of how `buenzli` works—updated at the end of every milestone so the owner can inspect any subsystem without gating every PR.

---

## 1. Module Map

| Path | Language | Responsibility | Status |
| :--- | :--- | :--- | :--- |
| `backend/src/buenzli.gleam` | Gleam | Backend/CLI entrypoint | Skeleton |
| `backend/src/buenzli/review.gleam` | Gleam | Pure review domain (`Severity`, `Finding`, later `Facet`, `RunnerSource`, `QualityBar`, merger) | Skeleton |
| `backend/src/buenzli/diff.gleam` | Gleam | Pure unified-diff parser & targeted hunk extractor | Phase 1 |
| `backend/src/buenzli/config.gleam` | Gleam | `.buenzli.yml` parser & ignore/focus glob filter | Phase 1 |
| `backend/src/buenzli/prompt.gleam` | Gleam | Specialist facet prompt builders & context assembly | Phase 1 |
| `backend/src/buenzli/codec.gleam` | Gleam | Strict JSON decoder/encoder for runner outputs & CLI/API payloads | Phase 1 |
| `backend/src/buenzli/runner.gleam` | Gleam | Pluggable runner boundary (CLI agents + direct HTTP LLM APIs) | Phase 1 |
| `backend/src/buenzli/orchestrator.gleam` | Gleam | Parallel BEAM/OTP facet execution & finding synthesis | Phase 1 |
| `backend/src/buenzli/cli.gleam` | Gleam | `buenzli review` CLI (git diff, repo context, Markdown/JSON output, dogfooding) | Phase 1 |
| `backend/src/buenzli/server.gleam` | Gleam | Local loopback HTTP/SSE API (`mist` + `wisp`) | Phase 2 |
| `apps/desktop/src/` | TypeScript / SolidJS | Finding-centric desktop UI (filters, inline hunks, model comparison, chat) | Skeleton |
| `apps/desktop/src-tauri/` | Rust | Razor-thin Tauri v2 desktop window & backend lifecycle | Skeleton |
| `apps/tui/` | Rust (`ratatui`) | Thin keyboard-first TUI client over loopback HTTP/SSE API | Phase 2 |

---

## 2. End-to-End Data Flow

```mermaid
flowchart LR
  Git["Local Git Diff / GitHub PR"] --> Diff["diff.gleam (Pure Hunk Extractor)"]
  Ctx["AGENTS.md / docs / .buenzli.yml"] --> Orch["orchestrator.gleam (BEAM/OTP Facet Actors)"]
  Diff --> Orch
  Orch -->|"Security / Perf / Slop / Arch / ..."| Run["runner.gleam (CLI Agents & LLM HTTP APIs)"]
  Run --> Merge["review.gleam (Pure Merger & Quality Bar)"]
  Merge --> CLI["buenzli review CLI (Markdown / JSON)"]
  Merge --> API["server.gleam (Loopback HTTP + SSE)"]
  API --> GUI["apps/desktop (Tauri v2 + SolidJS)"]
  API --> TUI["apps/tui (Rust ratatui)"]
```

---

## 3. Gleam Patterns in `buenzli`

*(Expanded at the end of every milestone with direct file/line references.)*

- **Algebraic Data Types (Custom Types):** `Severity` and `Finding` in `backend/src/buenzli/review.gleam` model closed domain states with compiler-checked exhaustiveness.
- **Exhaustive `case` Pattern Matching:** `severity_label` and `is_blocking` in `backend/src/buenzli/review.gleam` use pattern matching (`Info | Nit | Warning -> False`) so adding a new severity immediately flags every unhandled call site at compile time.
- **Built-in `assert` Testing:** `backend/test/buenzli_test.gleam` uses Gleam's native `assert` with `gleeunit` for fast, zero-boilerplate unit specs.
