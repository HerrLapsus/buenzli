# buenzli — Architecture & Repo-Initialization Spec

**Version:** 0.2.0 (Draft)  
**Name:** **buenzli** (*Bünzli* — Swiss German for a stickler for rules, precision, and order)  
**Goal:** A lean, cross-platform, agent-first code review tool (Desktop GUI + TUI + CLI) that runs parallel specialist review agents across multiple models/runners and displays only the targeted code snippets each finding references.

---

## 1. Design Goals & Platform Support

- **Agent-First, Not an IDE or PR Inbox:** Deliberately focused on thorough, multi-facet agentic reviews, interactive drill-down on findings, and cross-model comparison. Full-PR diff reading stays in your IDE or GitHub; `buenzli` renders only the specific diff hunks and code snippets cited by agent findings.
- **Cross-Platform First:** Windows, macOS, and Linux are first-class targets across Desktop, TUI, and CLI.
- **One Gleam/OTP Brain, Thin Clients:** All review orchestration, diff-hunk extraction, finding merging, and multi-runner execution live in **Gleam (Erlang/BEAM)**. Both the **Tauri + SolidJS** desktop app and the **Rust `ratatui` TUI** are thin presentation clients over the same local loopback API.

| Surface | Stack | Role |
| :--- | :--- | :--- |
| **Backend & Core (`backend/`)** | Gleam (Erlang/OTP) | Domain model, unified diff/hunk extraction, parallel specialist facet actors, runner adapters, merger, local HTTP/SSE API, non-interactive CLI |
| **Desktop App (`apps/desktop/`)** | Tauri v2 + SolidJS + TypeScript | Native cross-platform window displaying findings, inline referenced hunks, model comparisons, and per-finding agent chat |
| **TUI Client (`apps/tui/`)** | Rust (`ratatui` + `crossterm`) | Keyboard-first terminal UI over the exact same Gleam backend API (Windows, macOS, Linux) |

---

## 2. Architecture & Key Decisions

### Decision 1: Three-Layer Split (`Gleam/BEAM` Core + Thin `Tauri/SolidJS` & `ratatui` Clients)

- **Decision:** Keep all review, git, forge, and agent orchestration logic in Gleam on Erlang/OTP (`backend/`), exposed over a local loopback HTTP/SSE API consumed by both `apps/desktop` (Tauri v2 + SolidJS) and `apps/tui` (Rust `ratatui`).
- **Alternatives considered:**
  1. **Tauri + Rust backend:** Avoids the BEAM runtime, but removes the goal of learning Gleam and OTP concurrency for parallel specialist agents.
  2. **Electrobun + Gleam (JS target) + SolidJS:** Single JS runtime, but skips Erlang/OTP actors and supervision trees.
  3. **Pure Gleam (`Mist` + `Wisp` + `Lustre`) browser app:** Simpler packaging, but gives up SolidJS's ecosystem and native desktop window ergonomics.
- **Trade-offs:** Packaging a BEAM release alongside Tauri/TUI adds a release-bundling step in Phase 3, in exchange for a clean OTP actor model, zero duplicated logic across GUI/TUI/CLI, and razor-thin Rust/TS clients.

### Decision 2: Rust (`ratatui`) for the TUI Client

- **Decision:** Build the TUI-only client (`apps/tui`) in Rust using `ratatui` + `crossterm`, sharing a tiny thin HTTP/SSE client crate with `apps/desktop/src-tauri` where helpful.
- **Alternatives considered:**
  1. **Pure Gleam TUI on BEAM:** Keeps the whole CLI/TUI in Gleam, but BEAM raw-terminal/resize support on Windows is rougher and widget libraries are immature.
  2. **TypeScript TUI (`Ink` / `OpenTUI`):** Shares types with SolidJS, but adds Node/Bun startup and runtime overhead for a terminal tool.
- **Trade-offs:** Introduces UI layout code in Rust (`apps/tui`), while keeping business logic strictly in Gleam (`INV-01`) and reusing the Rust toolchain already present in CI and the Dev Container.

### Decision 3: Parallel Specialist Facet Actors + All-Runner Abstraction

- **Decision:** Instead of sending one monolithic prompt to a single runner, model each review facet (Security, Performance, Sloppiness, Architecture, Correctness/Concurrency, Contracts, Tests, Holistic/Description) as an independent Gleam/OTP actor executing through a pluggable, **ToS-compliant (`INV-06`)** runner interface that supports **both official CLI headless modes** (`claude`, `codex`, `gemini`, etc.) **and official direct LLM HTTP APIs** (Anthropic, OpenAI, Google Gemini, OpenAI-compatible/LiteLLM/Ollama). Preserve `(runner, model, facet)` provenance on every finding so results can be compared and merged across models.
- **Alternatives considered:**
  1. **Single CLI runner (e.g., Claude Code only):** Faster initial wiring, but locks out Codex/Gemini/direct APIs and prevents cross-provider model comparison.
  2. **Monolithic single prompt for all facets:** Fewer tokens up front, but blurs focus, hurts depth on subtle facets (security, slop, contracts), and prevents running different models per facet.
- **Trade-offs:** Slightly higher prompt/merge coordination overhead, mitigated by Gleam's pure deterministic merger and OTP parallel execution.

---

## 3. Repository Layout

```text
buenzli/
├── AGENTS.md                        # Mode C (review-first, learning-focused) agent rules
├── CONTRIBUTING.md
├── Makefile                         # Unified fmt, lint, test, build, and Docker helpers
├── docker-compose.yml               # Reproducible dev container (Gleam + OTP + Rust + Node)
├── .devcontainer/
├── .github/
│   ├── dependabot.yml
│   ├── pull_request_template.md
│   └── workflows/ci.yml             # 3-OS CI (Ubuntu, Windows, macOS)
├── docs/
│   ├── 01-architecture.md           # This document
│   ├── 02-requirements-and-backlog.md
│   ├── 03-review-checklist.md       # 4-facet adversarial review checklist
│   ├── 04-codebase-guide.md         # Living codebase map, Mermaid flows & Gleam patterns
│   └── adr/                         # Architecture Decision Records
├── backend/                         # Gleam (BEAM) domain core, facet actors, runner adapters, HTTP/SSE API
│   ├── gleam.toml
│   ├── src/
│   └── test/
└── apps/
    ├── desktop/                     # Tauri v2 + SolidJS + TypeScript + Vite GUI
    │   ├── package.json
    │   ├── src/
    │   └── src-tauri/               # Razor-thin Tauri shell (window + backend lifecycle)
    └── tui/                         # Phase 2: Rust ratatui TUI client (thin API consumer)
```

---

## 4. Phased Roadmap

### Phase 0 — Repository & Skeleton (Completed)
- Initialize monorepo, initial review-first workflow, 3-OS CI, Docker dev container, Gleam starter domain, and Tauri v2 + SolidJS shell.

### Phase 1 — Dogfoodable `buenzli review` CLI (Pure Gleam Core + Parallel Facets + Runners)
- Expand Gleam pure domain types (`Facet`, `RunnerSource`, `Finding`, `QualityBar`, `Verdict`, pure merger) and unified-diff targeted hunk extraction (`diff.gleam` + `.buenzli.yml` filtering).
- Implement specialist facet prompt builders, strict JSON output decoding, pluggable all-runner adapters (local CLI agents + direct LLM HTTP APIs), and parallel BEAM/OTP facet orchestration.
- Ship a working `buenzli review` CLI (reading local `git diff` + `AGENTS.md`/`docs/`, rendering inline referenced hunks in Markdown/JSON, supporting `--hint`, `--bar`, `--require-ready`, and round settlement) so **buenzli dogfoods itself on every subsequent PR**.

### Phase 2 — Local Loopback HTTP/SSE Server, SolidJS Desktop GUI & Rust `ratatui` TUI
- Expose the Gleam orchestrator over a local loopback HTTP/SSE API (`mist` + `wisp`) with per-finding interactive follow-up chat and finding settlement.
- Build the finding-centric SolidJS desktop workbench (`apps/desktop`) and the thin Rust `ratatui` TUI client (`apps/tui`) consuming the exact same API.

### Phase 3 — GitHub Integration, Basic Post-Merge Check & Packaging
- Load GitHub PR diffs/descriptions (via `gh`/GitHub API) and publish explicitly approved findings as PR comments (private by default).
- Add a **basic post-merge check** (merge-commit CI/workflow pass/fail status + first error excerpt on failure).
- Bundle the Gleam backend cleanly for Windows, macOS, and Linux across Desktop and TUI.
