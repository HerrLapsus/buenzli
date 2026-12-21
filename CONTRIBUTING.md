# Contributing to buenzli

Thanks for your interest in contributing to **buenzli**!

## Getting Started

1. Read [docs/01-architecture.md](docs/01-architecture.md) and the architectural invariants (`INV-*`) in [docs/02-requirements-and-backlog.md](docs/02-requirements-and-backlog.md).
2. Use the Docker dev setup in [README.md](README.md) (or local Gleam + Erlang/OTP + Node.js + Rust toolchains):

```bash
docker compose up -d --build dev
docker compose exec dev bash
```

## Pull Request Guidelines

- **Keep PRs small and focused:** Prefer one logical change per PR so reviews stay fast and clear.
- **Target `main` via PRs:** All changes go through pull requests and must pass the 3-OS CI checks (Linux, Windows, macOS).
- **Document non-trivial trade-offs:** When a PR introduces a design or library decision, briefly note what alternatives were considered and why the chosen approach won.
- **Respect architectural invariants:** Keep the Tauri Rust shell minimal (`INV-01`), keep the Gleam review domain pure (`INV-02`), isolate git/forge/agent adapters (`INV-03`), preserve 3-OS parity (`INV-04`), and avoid scope bloat (`INV-05`).
- **Keep builds warning-free:** Ensure formatting, linting, and tests pass before opening or updating a PR:

```bash
make fmt-check
make lint
make test
```

## Licensing

By contributing to `buenzli`, you agree that your contributions will be licensed under the [MIT License](LICENSE).
