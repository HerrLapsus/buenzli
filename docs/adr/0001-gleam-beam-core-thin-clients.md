# ADR-0001: Gleam/BEAM Core with Thin Tauri+SolidJS and Rust `ratatui` Clients

- **Status:** Accepted
- **Date:** 2026-12-21
- **Related:** `INV-01`, `INV-02`, `INV-04`, `REQ-UI-01`, `REQ-UI-02`, `REV-01`

## Context

`buenzli` needs to run cleanly across Windows, macOS, and Linux, deliver both a native desktop GUI and a keyboard-first TUI (plus a dogfoodable CLI), and serve as a hands-on vehicle for learning **Gleam** and **SolidJS**.

## Decision

1. Put all domain logic, diff-hunk extraction, parallel facet orchestration, runner adapters, and state management in **Gleam on Erlang/OTP (`backend/`)**.
2. Expose the backend via both a direct CLI (`buenzli review`) and a local loopback HTTP/SSE API (`127.0.0.1`).
3. Keep **`apps/desktop/`** (Tauri v2 + SolidJS) and **`apps/tui/`** (Rust `ratatui` + `crossterm`) strictly thin presentation clients with zero review business logic.

## Alternatives Considered

1. **Tauri + Rust backend:** Single native binary, but removes Gleam/OTP as the core learning language.
2. **Electrobun + Gleam (JS target) + SolidJS:** Avoids bundling the BEAM runtime, but forfeits Erlang/OTP actor concurrency and supervision trees.
3. **Pure Gleam TUI on BEAM:** Keeps the TUI in Gleam, but BEAM raw-terminal/resize support on Windows is fragile compared to `ratatui`/`crossterm`.

## Trade-Offs

- **Gain:** Zero duplicated business logic across CLI, GUI, and TUI; idiomatic OTP actor concurrency for parallel review facets; rock-solid 3-OS terminal and desktop rendering.
- **Cost:** Requires a BEAM release/sidecar bundling step in Phase 3 (`REV-01`) and maintains a clean loopback HTTP/SSE contract between clients and backend.

## Revisit Trigger (`REV-01`)

Re-evaluate BEAM packaging or transport if Phase 3 installer size or startup latency across Windows/macOS/Linux exceeds acceptable daily-driver limits (candidates: Burrito single-binary wrapper, or compiling core to Gleam JS target).
