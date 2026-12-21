# buenzli — Requirements, Invariants & Backlog

> **Status:** Living Specification (v0.2.0)  
> **Purpose:** Capture architectural invariants (`INV-*`), explicit non-goals (keeping **buenzli** lean and focused), and traceable requirements (`REQ-*`) across Gleam backend, Desktop GUI, TUI, and CLI.

---

## 1. Architectural Invariants (Do Not Regress)

- **INV-01 — Razor-Thin Clients (Tauri & TUI):** Keep `apps/desktop/src-tauri` and `apps/tui` strictly limited to presentation, native window/terminal lifecycle, and talking to the Gleam backend. Never put diff parsing, facet orchestration, forge APIs, or runner logic in Rust or TypeScript.
- **INV-02 — Pure Gleam Domain Core:** Keep review models, unified diff/hunk extraction, finding deduplication/merging, quality-bar evaluation, and round-settlement logic in pure Gleam modules with zero direct shell, filesystem, or HTTP side effects so `gleam test` stays instant and deterministic.
- **INV-03 — Runner- & Forge-Agnostic Boundaries:** Isolate `git`, GitHub/forge APIs, local CLI agents (`claude`, `codex`, `gemini`, etc.), and direct LLM HTTP APIs behind clean Gleam module boundaries so comparing or adding models never leaks into the core domain or UIs.
- **INV-04 — Cross-Platform Parity:** Linux, Windows, and macOS remain green in CI across Gleam, Desktop (Tauri + SolidJS), and TUI (`ratatui`). Avoid OS-specific path, shell, or terminal assumptions.
- **INV-05 — Lean & Agent-First (Anti-Bloat):** `buenzli` is an **agentic review workbench**, not a PR inbox, full diff viewer, or IDE clone. Only display code hunks referenced by agent findings; defer any feature not directly improving agent review quality or finding verification.

---

## 2. Explicit Non-Goals

- **No PR Inbox / Triage Manager:** No multi-repo PR inbox, drag-to-order to-do list, waiting-on-others dimming, Safe Links drop target, offline PR cache, or stacked-PR inbox UI.
- **No Full Diff Viewer / Mini-IDE:** No full-PR side-by-side ribbon renderer, file tree with GitHub `Viewed` sync, overview ruler, commit-by-commit stepping, or go-to-declaration / find-usages symbol indexing (use your IDE or GitHub for full diff reading).
- **No Comment Writing Coach:** No tone checker, rephrase wizard, or EN↔DE translation helper.
- **No Full CD / Delivery Orchestrator:** No deployment stage DAGs, deployment approval buttons, or Datadog/monitoring MCP before-vs-after metric verification (replaced by a minimal post-merge status check in `REQ-POST-01`).
- **No Embedded Terminal, Worktree Manager, or Auto-PR Builder:** No embedded terminal tabs, automatic git worktree lifecycle management, or agent-built follow-up draft PRs.
- **No Visual Diagram Renderer or Window Layout Engine:** No auto-generated interactive UML/sequence/flow diagram renderer and no multi-display saved layout presets.

### Revisit Triggers (Architecture Decisions to Re-Evaluate)

| ID | Current Decision | Trigger to Re-Evaluate | Candidate Alternatives |
| :--- | :--- | :--- | :--- |
| `REV-01` | Gleam/BEAM backend bundled as a local server/sidecar behind Tauri + `ratatui` (`ADR-0001`) | Phase 3 installer size or startup latency across Windows/macOS/Linux becomes painful for daily use | Burrito single-binary BEAM release, or Gleam JS target |
| `REV-02` | Independent OTP actor per review facet (`ADR-0002`) | Dogfooding shows excessive latency/token cost on tiny (<50-line) diffs | Auto-bundle lightweight facets (Description + Slop) on small diffs |
| `REV-03` | Minimal hand-parsed `.buenzli.yml` / config | Config grows beyond simple flat keys/lists or needs layered global + repo + profile merging | Full YAML/TOML schema library |

---

## 3. Requirements Backlog (`REQ-*`)

### A. Specialist Review Facets & Findings (`REQ-FAC`)

| ID | Phase | Requirement |
| :--- | :--- | :--- |
| `REQ-FAC-01` | Phase 2 | **Dedicated Parallel Specialist Agents:** Run focused OTP actors per facet: **Security**, **Performance**, **Sloppiness/Slop**, **Architecture & Patterns**, **Correctness & Concurrency**, **Contracts & Breaking Changes**, and **Test Quality**. |
| `REQ-FAC-02` | Phase 2 | **Holistic Whole-PR & Description Pass:** Evaluate overall simplicity/bloat (`simpler`, `tooMuchCode`, `scattered`), compare PR description vs. actual diff (`matches`/`incomplete`/`outdated`/`missing`), and optionally extract 1–3 "worth remembering" (`knowledge`) takeaways. |
| `REQ-FAC-03` | Phase 2 | **Repository Context Ingestion:** Automatically supply `AGENTS.md`, `CLAUDE.md`, and repo `docs/`/`specs/` to specialist agents so repo guidelines and architectural patterns are enforced with line-level evidence. |
| `REQ-FAC-04` | Phase 1 | **Targeted Diff Hunk Extraction:** Extract only the specific diff hunks and surrounding context lines referenced by each finding (`path`, `start_line..end_line`) so reviewers can verify every finding directly inside `buenzli` without loading a full-PR diff viewer. |
| `REQ-FAC-05` | Phase 2 | **Severity, Impact & Quality Bar:** Classify findings (`Critical`, `Major`, `Minor`, `Nit`) with impact/likelihood and evaluate a configurable quality bar (`lenient`, `standard`, `strict`) for clear pass/fail verdicts and non-zero CLI exit codes (`--require-ready`). |

### B. Multi-Runner & Model Comparison (`REQ-RUN`)

| ID | Phase | Requirement |
| :--- | :--- | :--- |
| `REQ-RUN-01` | Phase 2 | **All-Runner Adapter Boundary:** Support both local CLI coding agents (`claude`, `codex`, `gemini`, custom CLI commands) and direct LLM HTTP APIs (Anthropic, OpenAI, Google Gemini, OpenAI-compatible/LiteLLM/Ollama) in read-only mode. |
| `REQ-RUN-02` | Phase 2 | **Multi-Model Comparison & Merging:** Allow running the same facet(s) across multiple models/runners, track `(runner, model, facet)` provenance on every finding, merge overlapping findings in pure Gleam, and display side-by-side agreement/differences in GUI and TUI. |
| `REQ-RUN-03` | Phase 2 | **Per-Facet Model Routing:** Allow assigning different models or effort levels to specific facets (e.g., high-reasoning model for Security/Architecture, fast model for Slop/Description). |

### C. Agent Interaction & Review Workflow (`REQ-AGT`)

| ID | Phase | Requirement |
| :--- | :--- | :--- |
| `REQ-AGT-01` | Phase 2 | **Interactive Per-Finding Chat:** Start a focused follow-up conversation on any finding (preloaded with the finding rationale and its referenced code hunk) to challenge, clarify, or refine a fix. |
| `REQ-AGT-02` | Phase 2 | **Reviewer Hints (`--hint`):** Accept ad-hoc focus questions before a run and surface explicit per-hint answers alongside facet findings. |
| `REQ-AGT-03` | Phase 2 | **Multi-Round Settled Memory:** Persist dismissed/fixed findings across review rounds so re-running after new commits does not re-report already-settled issues. |
| `REQ-AGT-04` | Phase 2 | **Private-by-Default & Agent Export:** Agents never post to GitHub automatically. Support one-click **Copy for agent** (clean Markdown with file/line anchors) and optional `$EDITOR` jump (`file:line`) without worktree management. |
| `REQ-AGT-05` | Phase 2 | **Repo-Local Config (`.buenzli.yml`):** Configure ignore globs, focus paths, published contract paths, standing hints, enabled facets, and minimum quality bar per repository. |
| `REQ-AGT-06` | Phase 1–2 | **Local Pre-PR CLI & Agent Skills:** Run `buenzli review` directly against a local git branch (`base..HEAD` + uncommitted changes) with Markdown/JSON output, suitable for local coding-agent skills. |

### D. Frontends: Desktop GUI & TUI (`REQ-UI`)

| ID | Phase | Requirement |
| :--- | :--- | :--- |
| `REQ-UI-01` | Phase 1–2 | **Desktop GUI (`apps/desktop` — Tauri v2 + SolidJS):** Finding-centric workspace showing facet/model filters, merged & comparable findings, inline syntax-highlighted diff hunks for the selected finding, and per-finding agent chat. |
| `REQ-UI-02` | Phase 2 | **TUI-Only Client (`apps/tui` — Rust `ratatui`):** Full keyboard-first terminal interface over the exact same Gleam backend API (facet navigation, finding list, inline hunk preview, model comparison, and finding chat). |

### E. GitHub & Basic Post-Merge Check (`REQ-POST`)

| ID | Phase | Requirement |
| :--- | :--- | :--- |
| `REQ-GH-01` | Phase 3 | **PR Target & Explicit Comment Publishing:** Load a GitHub PR by URL/number (using `gh` auth) as a review target and optionally post explicitly approved findings as PR comments. |
| `REQ-POST-01` | Phase 3 | **Very Basic Post-Merge Check:** Given a merged PR/commit, report a minimal CI/workflow pass/fail check status and, if red, surface the failing job name and first error excerpt (no delivery graphs, approvals, or telemetry integrations). |
| `REQ-PKG-01` | Phase 3 | **Cross-Platform Packaging:** Bundle the Gleam backend cleanly with the Tauri Desktop app and the `ratatui` TUI binary across Windows, macOS, and Linux. |
