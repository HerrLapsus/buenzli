# buenzli

[![CI](https://github.com/HerrLapsus/buenzli/actions/workflows/ci.yml/badge.svg)](https://github.com/HerrLapsus/buenzli/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

**buenzli** *(Swiss German for a stickler for rules, precision, and order)* — a lean, cross-platform, agentic code review desktop app built with **Tauri v2**, **SolidJS**, and **Gleam**.

Inspired by [sylvra](https://github.com/mduu/sylvra), redesigned from the ground up to run natively across **Windows, macOS, and Linux** while staying deliberately focused and bloat-free.

## Tech Stack

- **Backend & Core Domain (`backend/`):** [Gleam](https://gleam.run/) on Erlang/OTP (BEAM) — type-safe review domain, git/PR ingestion, and concurrent AI agent orchestration.
- **UI (`apps/desktop/`):** [SolidJS](https://www.solidjs.com/) + TypeScript + Vite — fast, fine-grained reactive diff and review interface.
- **Desktop Shell (`apps/desktop/src-tauri/`):** [Tauri v2](https://v2.tauri.app/) — razor-thin native window and OS integration layer.

## Documentation & Specs

- [docs/01-architecture.md](docs/01-architecture.md) — Core architecture, tech stack decisions, repository layout, and phased roadmap
- [docs/02-requirements-and-backlog.md](docs/02-requirements-and-backlog.md) — Architectural invariants (`INV-*`), explicit non-goals, and traceable requirements (`REQ-*`)
- [AGENTS.md](AGENTS.md) — Mode C (review-first, learning-focused) AI collaboration guidelines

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
