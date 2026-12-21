# buenzli — Architecture & Repo-Initialization Spec

**Version:** 0.1.0 (Draft)  
**Name:** **buenzli** (*Bünzli* — Swiss German for a stickler for rules, precision, and order)  
**Goal:** A lean, cross-platform desktop app for fast, focused, agent-assisted code reviews across Windows, macOS, and Linux.

---

## 1. Design Goals & Platform Support

- **Lean & Focused:** Inspired by [sylvra](https://github.com/mduu/sylvra), but intentionally smaller in scope—built around a crisp diff & review loop rather than recreating an IDE.
- **Cross-Platform First:** Windows, macOS, and Linux are first-class targets from day one.
- **Learning-Friendly Stack:** Core domain and agent orchestration are written in **Gleam (Erlang/BEAM)**, the UI in **SolidJS**, and the desktop shell in minimal **Tauri v2**.

| Platform | Desktop Shell | UI | Backend |
| :--- | :--- | :--- | :--- |
| **Windows** | Tauri v2 (WebView2) | SolidJS | Gleam (BEAM) |
| **macOS** | Tauri v2 (WebKit) | SolidJS | Gleam (BEAM) |
| **Linux** | Tauri v2 (WebKitGTK) | SolidJS | Gleam (BEAM) |

---

## 2. Architecture & Key Decisions

### Decision 1: Three-Layer Split (`Tauri` + `SolidJS` + `Gleam/BEAM`)

- **Decision:** Keep `apps/desktop/src-tauri` as a razor-thin OS shell, build the reactive diff UI in SolidJS (`apps/desktop`), and run all review logic, git/PR ingestion, and AI agent orchestration in Gleam on Erlang/OTP (`backend/`), exposed to the UI over a local loopback HTTP/SSE API.
- **Alternatives considered:**
  1. **Tauri + Rust backend:** Avoids a second runtime, but removes the goal of learning Gleam and OTP concurrency.
  2. **Electrobun + Gleam (JS target) + SolidJS:** Single runtime without BEAM, but skips Erlang/OTP actors & supervision trees.
  3. **Pure Gleam (`Mist` + `Wisp` + `Lustre`) browser app:** Even simpler packaging, but lacks a native desktop shell and SolidJS's TS/JS diff ecosystem.
- **Trade-offs:** Bundling a BEAM backend with Tauri requires a sidecar/release strategy in later phases (e.g., Erlang release or Burrito), in exchange for a pure Gleam/OTP backend, a fast SolidJS UI, and a minimal Rust shell.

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
│   └── 02-requirements-and-backlog.md
├── backend/                         # Gleam (BEAM) domain core, git/forge adapters, agent runner
│   ├── gleam.toml
│   ├── src/
│   └── test/
└── apps/
    └── desktop/                     # Tauri v2 + SolidJS + TypeScript + Vite
        ├── package.json
        ├── src/
        └── src-tauri/               # Razor-thin Tauri shell (window + sidecar lifecycle)
```

---

## 4. Phased Roadmap

### Phase 0 — Repository & Skeleton (Current)
- Initialize monorepo, Mode C way of working, 3-OS CI, Docker dev container, Gleam starter domain, and Tauri v2 + SolidJS shell.

### Phase 1 — Local Git Diff & Gleam HTTP/SSE Backend
- Define core diff/review types in Gleam (`ReviewTarget`, `FileDiff`, `Hunk`, `Finding`).
- Add a local loopback Gleam HTTP server (`mist` + `wisp`) serving repo status and parsed diffs.
- Wire SolidJS to fetch and render file trees and syntax-highlighted diffs.

### Phase 2 — Agentic Review Loop
- Define a provider-agnostic agent runner interface in Gleam (starting with local CLI agents or direct LLM API calls).
- Stream structured findings (`Severity`, file/line anchor, explanation, suggested fix) over SSE into the SolidJS diff view.
- Support human triage actions (`accept`, `dismiss`, `note`).

### Phase 3 — Forge Integration & Packaging
- Add GitHub PR fetching and review-comment publishing (behind an isolated forge adapter).
- Wire Tauri sidecar lifecycle to spawn/stop the bundled Gleam backend cleanly across Windows, macOS, and Linux.
