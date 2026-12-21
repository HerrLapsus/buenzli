# buenzli

[![CI](https://github.com/HerrLapsus/buenzli/actions/workflows/ci.yml/badge.svg)](https://github.com/HerrLapsus/buenzli/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

**buenzli** *(Swiss German for a stickler for rules, precision, and order)* — a lean, cross-platform, agent-first code review workbench (**CLI + Desktop GUI + Rust TUI**) built with **Gleam**, **Tauri v2 + SolidJS**, and **Rust (`ratatui`)**.

Built from the ground up to run across **Windows, macOS, and Linux** and stay laser-focused on **multi-facet specialist agent reviews**, **cross-model comparison**, **inline snippet verification**, and a **minimal post-merge CI check**—leaving full-PR diff reading to your IDE or GitHub.

---

## Core Capabilities

- **8 Parallel Specialist Facets (BEAM/OTP):** Runs isolated actors for `security`, `performance`, `sloppiness`, `architecture`, `correctness`, `contracts`, `tests`, and `holistic` with bounded concurrency, per-facet timeouts, and crash isolation.
- **Targeted Inline Code Hunks:** Extracts only the specific diff hunks referenced by agent findings so you can verify issues immediately without a bloated full-PR diff viewer.
- **Multi-Runner & Cross-Model Comparison (`INV-06` ToS-Compliant):** Run one or multiple runners in parallel, track `(runner, model, facet)` provenance, merge overlapping findings in $O(k \log k)$, and filter by consensus vs. model-unique findings.
- **Per-Finding Agent Chat & Copy for Agent:** Drill into any finding with follow-up chat (optionally switching runners/models) or copy the finding + referenced diff hunk as Markdown for your coding agent.
- **GitHub PR Target & Basic Post-Merge Check:** Load GitHub PR diffs read-only via the official `gh` CLI (`--pr`), explicitly publish confirmed comments (`--confirm`), and run a minimal post-merge CI status check with the first failing error excerpt (`post-merge`).
- **3 Interfaces Over One Backend:**
  - **CLI (`buenzli review` / `serve` / `post-merge` / `comment`)** — Gleam on Erlang/OTP (`backend/`)
  - **Desktop GUI (`apps/desktop/`)** — Tauri v2 + SolidJS + TypeScript (auto-manages the local loopback backend)
  - **TUI (`apps/tui/`)** — Rust `ratatui` + `crossterm` keyboard-first client with live SSE and OSC 52 clipboard

---

## Quick Start

### 0. Standalone Desktop Release (Zero Toolchains Needed)

Download the archive for your OS from [GitHub Releases](https://github.com/HerrLapsus/buenzli/releases) (`buenzli-desktop-windows-x86_64.zip`, `buenzli-desktop-macos-aarch64.tar.gz`, or `buenzli-desktop-linux-x86_64.tar.gz`), extract it, and run `buenzli-desktop(.exe)`. It bundles both the compiled Gleam backend (`backend-shipment/`) and a minimal relocatable Erlang runtime (`erlang-runtime/`), boots the local loopback server automatically, lets you switch target repositories from the topbar, and cleans up on exit — **no Erlang, Gleam, Node, or Rust required**.

### 1. CLI Review (Zero Server Needed)

```bash
# Dry-run: parse local diff, .buenzli.yml, and repo context docs without calling any LLM
cd backend
gleam run -- review --repo .. --base main --dry-run

# Run a multi-facet review with one or more ToS-compliant runners
gleam run -- review --repo .. --base main \
  --facets security,performance,sloppiness,architecture \
  --runners claude,openai:gpt-4.1 \
  --bar strict \
  --hint "Check Windows path handling" \
  --require-ready

# Review a GitHub PR read-only via official `gh` CLI
gleam run -- review --repo .. --pr "#15" --runners claude

# Basic post-merge CI check (merged PR number, PR URL, or commit SHA)
gleam run -- post-merge "#15" --repo .. --require-pass

# Explicitly publish a comment to a PR (requires --confirm)
gleam run -- comment --pr "#15" --body "Verified fix locally." --confirm --repo ..
```

### 2. Loopback Server + Desktop GUI or Rust TUI

Start the local loopback-only HTTP + SSE server (`127.0.0.1:4800`):

```bash
make serve
# equivalent to: cd backend && gleam run -- serve --repo .. --port 4800
```

Then launch either thin client:

```bash
# Desktop GUI (SolidJS dev server or full Tauri v2 desktop window)
make dev-ui                           # Vite UI at http://localhost:1420
cd apps/desktop && npm run tauri dev  # Native Tauri v2 window (auto-starts local backend)

# Keyboard-first Rust TUI
make dev-tui
# equivalent to: cd apps/tui && cargo run -- --url http://127.0.0.1:4800
```

**TUI Keybindings:** `j`/`k` select finding · `J`/`K` scroll detail/hunk · `f`/`m`/`g`/`h` cycle facet/model/agreement/settled filters · `a`/`d`/`x`/`o` mark accepted/dismissed/fixed/open · `c` finding chat · `y` copy for agent (OSC 52) · `n` new review · `p` post-merge check · `r` switch review · `R` reconnect · `q` quit.

---

## Supported Runners (ToS-Compliant, Read-Only)

All runners use exclusively official documented CLI headless modes or official HTTP APIs with your own API keys (`INV-06`):

| Runner Spec | Kind | Auth / Prerequisite |
| :--- | :--- | :--- |
| `claude[:model]` | Official CLI | `claude` CLI installed & authenticated |
| `codex[:model]` | Official CLI | `codex` CLI installed & authenticated |
| `gemini-cli[:model]` | Official CLI | `gemini` CLI installed & authenticated |
| `anthropic[:model]` | Official HTTP API | `ANTHROPIC_API_KEY` |
| `openai[:model]` | Official HTTP API | `OPENAI_API_KEY` |
| `gemini[:model]` | Official HTTP API | `GEMINI_API_KEY` |
| `openai-compat:<model>` | Official OpenAI-compatible HTTP API | `BUENZLI_OPENAI_BASE_URL` (default `http://127.0.0.1:11434`, e.g. Ollama / LiteLLM) + optional `BUENZLI_OPENAI_API_KEY` |

---

## Repo-Local Config (`.buenzli.yml`)

Drop a `.buenzli.yml` file in your repository root to tune ignore globs, focus paths, published contract paths, default facets, standing hints, and quality bar:

```yaml
bar: strict
facets:
  - security
  - performance
  - sloppiness
  - architecture
  - correctness
  - contracts
  - tests
  - holistic
ignore:
  - "**/package-lock.json"
  - "**/Cargo.lock"
focus:
  - "backend/src/**"
published:
  - "docs/02-requirements-and-backlog.md"
hints:
  - "Verify Windows, macOS, and Linux portability."
```

---

## Dev Setup

### Option A — Docker Dev Container (Zero Host Toolchain Setup)

```bash
git clone https://github.com/HerrLapsus/buenzli.git
cd buenzli
docker compose up -d --build dev
docker compose exec dev bash
```

Or open the repository in VS Code with the **Dev Containers** extension (`.devcontainer/devcontainer.json`).

### Option B — Local Toolchains

Requires **Erlang/OTP 27+**, **Gleam 1.19+**, **Node.js 22+**, and **Rust (stable)** (plus Tauri OS prerequisites).

```bash
make fmt-check       # Check Gleam and Rust formatting
make lint            # TypeScript typecheck + Rust clippy (-D warnings)
make test            # Gleam + SolidJS + Tauri + Rust TUI unit tests
make build           # Build Gleam backend, SolidJS frontend, and Rust TUI
make review-dry-run  # Dogfood dry-run review against main
```

---

## Documentation & Specs

- [docs/01-architecture.md](docs/01-architecture.md) — Core architecture, tech stack decisions, repository layout, and phased roadmap
- [docs/02-requirements-and-backlog.md](docs/02-requirements-and-backlog.md) — Architectural invariants (`INV-01`–`INV-06`), explicit non-goals, revisit triggers (`REV-*`), and traceable requirements (`REQ-*`)
- [docs/03-review-checklist.md](docs/03-review-checklist.md) — 4-facet adversarial review checklist (Correctness, Security/Invariants, Performance, Sloppiness)
- [docs/04-codebase-guide.md](docs/04-codebase-guide.md) — Living Codebase Guide (module map, Mermaid data-flow diagram, Gleam/SolidJS/Rust patterns index)
- [docs/adr/](docs/adr/) — Architecture Decision Records (`ADR-0001`, `ADR-0002`, `ADR-0003`)
- [AGENTS.md](AGENTS.md) — Autonomous CI-gated + adversarial-review coworking guidelines

---

## CI & Releases

- **CI (`.github/workflows/ci.yml`):** Runs 11 jobs on every push/PR across **Linux, Windows, and macOS** — Gleam format/tests/dogfood dry-run, SolidJS typecheck/tests/build, Tauri & Rust TUI fmt/clippy/tests, `cargo-deny` (Desktop + TUI), and Dev Container image build.
- **Releases (`.github/workflows/release.yml`):** Triggered on `v*` tags or manual dispatch — exports the portable Gleam `erlang-shipment`, builds 3-OS `buenzli-tui` release binaries and self-contained 3-OS `buenzli-desktop` packages (bundling `backend-shipment/` + minimal native `erlang-runtime/`, verified with zero-PATH boot & `crypto`/`ssl` smoke tests), and publishes SHA-256 checksums to GitHub Releases.

## License

Licensed under the [MIT License](LICENSE). Software is provided "as is", without warranty of any kind.
