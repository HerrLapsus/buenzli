# buenzli

[![CI](https://github.com/HerrLapsus/buenzli/actions/workflows/ci.yml/badge.svg)](https://github.com/HerrLapsus/buenzli/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

**buenzli** *(Swiss German for a stickler for rules, precision, and order)* — a lean, cross-platform, agent-first code review workbench (Desktop GUI + TUI + CLI) built with **Gleam**, **Tauri v2 + SolidJS**, and **Rust (`ratatui`)**.

Built from the ground up to run across **Windows, macOS, and Linux** and stay laser-focused on **multi-facet specialist agent reviews**, **cross-model comparison**, and **inline snippet verification**—leaving full-PR diff reading to your IDE or GitHub.

## Tech Stack

- **Backend & Orchestrator (`backend/`):** [Gleam](https://gleam.run/) on Erlang/OTP (BEAM) — pure review domain, diff-hunk extraction, parallel specialist facet actors (Security, Performance, Slop, Architecture, Contracts, Tests), and pluggable runners (local CLIs + direct LLM APIs).
- **Desktop GUI (`apps/desktop/`):** [Tauri v2](https://v2.tauri.app/) + [SolidJS](https://www.solidjs.com/) + TypeScript — thin native window for inspecting findings, referenced code hunks, model comparisons, and per-finding agent chat.
- **TUI Client (`apps/tui/`, Phase 2):** Rust ([`ratatui`](https://ratatui.rs/)) — keyboard-first terminal UI over the exact same Gleam backend API.

## Documentation & Specs

- [docs/01-architecture.md](docs/01-architecture.md) — Core architecture, tech stack decisions, repository layout, and phased roadmap
- [docs/02-requirements-and-backlog.md](docs/02-requirements-and-backlog.md) — Architectural invariants (`INV-*`), explicit non-goals, revisit triggers (`REV-*`), and traceable requirements (`REQ-*`)
- [docs/03-review-checklist.md](docs/03-review-checklist.md) — 4-facet adversarial review checklist (Correctness, Security/Invariants, Performance, Sloppiness)
- [docs/04-codebase-guide.md](docs/04-codebase-guide.md) — Living Codebase Guide (module map, Mermaid data-flow diagram, Gleam patterns index)
- [docs/adr/](docs/adr/) — Architecture Decision Records
- [AGENTS.md](AGENTS.md) — Autonomous CI-gated + adversarial-review coworking guidelines

## Dev Setup

### Option A — Docker Dev Container (Zero Host Toolchain Setup)

Requires Docker Engine (or compatible runtime) with the Compose plugin (`docker compose`).

```bash
git clone https://github.com/HerrLapsus/buenzli.git
cd buenzli

# Build and start the interactive dev container
docker compose up -d --build dev
docker compose exec dev bash
```

Or open the repository in VS Code with the **Dev Containers** extension and choose **Reopen in Container** (`.devcontainer/devcontainer.json`).

### Option B — Local Toolchains

Requires **Erlang/OTP 27+**, **Gleam 1.14+**, **Node.js 22+**, and **Rust (stable)** (plus Tauri OS prerequisites).

```bash
make fmt-check   # Check Gleam and Rust formatting
make lint        # TypeScript typecheck + Rust clippy (-D warnings)
make test        # Gleam unit tests + Rust tests
make build       # Build Gleam backend + SolidJS frontend
```

## CI / CD

- **CI (`.github/workflows/ci.yml`):** Runs on every push and PR to `main` across **Linux, Windows, and macOS** — verifies `gleam format --check`, `gleam test`, SolidJS `typecheck` + `build`, Tauri `cargo fmt` + `cargo clippy -- -D warnings` + `cargo test`, and builds `.devcontainer/Dockerfile`.
- **Dependabot (`.github/dependabot.yml`):** Weekly automated update PRs for npm, Cargo, and GitHub Actions.

## License

Licensed under the [MIT License](LICENSE). Software is provided "as is", without warranty of any kind.
