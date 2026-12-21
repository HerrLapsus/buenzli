# buenzli — Requirements, Invariants & Backlog

> **Status:** Living Specification (v0.1.0)  
> **Purpose:** Capture architectural invariants (`INV-*`), explicit non-goals (keeping **buenzli** lean), and traceable starter requirements (`REQ-*`) to be refined as daily-driver needs evolve.

---

## 1. Architectural Invariants (Do Not Regress)

- **INV-01 — Razor-Thin Tauri Shell:** Keep `apps/desktop/src-tauri` strictly limited to native window lifecycle, OS integration, and spawning/monitoring the local Gleam backend. Never put diff parsing, forge APIs, or agent orchestration in Rust.
- **INV-02 — Pure Gleam Domain Core:** Keep review models, diff parsing, and finding triage logic in pure Gleam modules with zero direct shell, filesystem, or HTTP side effects so `gleam test` stays instant and deterministic.
- **INV-03 — Isolated Adapters (Git / Forge / Agent):** Hide `git`, GitHub/GitLab APIs, and AI providers/CLIs behind clean Gleam module boundaries so switching providers never leaks into the core domain or UI.
- **INV-04 — Cross-Platform Parity:** Linux, Windows, and macOS remain green in CI; avoid OS-specific path, shell, or keybinding assumptions in core logic.
- **INV-05 — Lean by Default (Anti-Bloat):** Say no to IDE sprawl (no built-in full code editor, terminal multiplexer, or kitchen-sink dashboards). Add features only when real review friction justifies them.

---

## 2. Explicit Non-Goals (v0.x)

- Building a full IDE or general-purpose git client (branch graph editor, interactive rebase UI, etc.).
- Locking into a single AI vendor or requiring a hosted cloud account.
- Supporting macOS-only native frameworks.

---

## 3. Starter Requirements Backlog (`REQ-*`)

*(To be refined with your specific workflow requirements before Phase 1 PRs.)*

| ID | Phase | Requirement |
| :--- | :--- | :--- |
| `REQ-DIFF-01` | Phase 1 | Open a local git repository and inspect staged, unstaged, or branch diffs (`base..HEAD`). |
| `REQ-DIFF-02` | Phase 1 | Render file tree, unified/split diff view, and keyboard navigation in SolidJS. |
| `REQ-AGT-01` | Phase 2 | Run an agentic review pass against the current diff via a pluggable Gleam agent adapter. |
| `REQ-AGT-02` | Phase 2 | Stream structured findings (`Info`, `Nit`, `Warning`, `Blocker`) anchored to file + line ranges. |
| `REQ-AGT-03` | Phase 2 | Allow the reviewer to accept, dismiss, or edit findings into a clean review summary. |
| `REQ-PR-01` | Phase 3 | Load a GitHub Pull Request by URL/number and inspect its diff inside `buenzli`. |
| `REQ-PR-02` | Phase 3 | Post approved inline comments and review verdict back to GitHub. |
| `REQ-PKG-01` | Phase 3 | Bundle the Gleam backend cleanly with the Tauri desktop app for Windows, macOS, and Linux. |
