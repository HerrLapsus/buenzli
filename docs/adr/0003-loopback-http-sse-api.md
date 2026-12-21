# ADR-0003: Loopback HTTP + SSE API Contract for Thin Clients

- **Status:** Accepted
- **Date:** 2026-12-21

## Context

`buenzli` serves two interactive clients in addition to the CLI:
1. A cross-platform Desktop GUI (`apps/desktop/`, Tauri v2 + SolidJS)
2. A keyboard-first Terminal UI (`apps/tui/`, Rust `ratatui` + `crossterm`)

Per `INV-01` (thin clients) and `INV-02` (pure Gleam domain core), neither client should re-implement diff parsing, finding clustering, quality-bar gating, runner invocation, or prompt building. Both clients need live progress streaming during parallel facet execution, finding inspection with targeted inline diff snippets, finding status transitions (accept/dismiss/fix), and interactive per-finding follow-up chat.

## Decision

Expose a **loopback-only JSON + Server-Sent Events (SSE) HTTP server** directly from the Gleam/OTP backend via `mist` (`buenzli serve --repo <dir> --port <port>`, default `127.0.0.1:4800`):

- **Transport & Framework:** Use `mist` directly (with `gleam_otp` actor state) rather than adding `wisp`, because `mist` provides first-class SSE (`mist.server_sent_events`), bounded request-body reads, and minimal dependencies.
- **Security Boundaries:**
  - Bind strictly to `127.0.0.1` (never `0.0.0.0`).
  - Reject requests whose `Host` header is not loopback (`127.0.0.1`, `localhost`, `[::1]`) to mitigate DNS rebinding.
  - Enforce an exact `Origin` allowlist (`http://localhost:1420`, `http://127.0.0.1:1420`, `http://localhost:<port>`, `http://127.0.0.1:<port>`, `tauri://localhost`, `http://tauri.localhost`, `https://tauri.localhost`). Requests carrying an unrecognized `Origin` receive `403 Forbidden`; native clients without an `Origin` header (TUI, `curl`) are permitted.
  - Lock `repo_dir` to the server's startup `--repo` flag (never accept arbitrary filesystem paths from HTTP request bodies).
  - Cap request bodies at 256 KB and never return environment variable values or API keys in responses.
- **Bounded In-Memory OTP State (`buenzli/state`):**
  - Keep up to 20 review runs in memory (evicting the oldest completed run when full), up to 24 chat messages per finding, and up to 16 SSE subscribers per review (auto-pruned via BEAM process monitors on disconnect).
- **Endpoints:**
  - `GET /api/health`
  - `GET /api/config`
  - `GET /api/reviews`
  - `POST /api/reviews` (returns `202 Accepted` with initial review snapshot)
  - `GET /api/reviews/:id`
  - `GET /api/reviews/:id/events` (SSE stream: `snapshot`, `progress`, `completed`, `finding_status`, `chat`, `error`, `heartbeat`)
  - `GET /api/reviews/:id/settled`
  - `POST /api/reviews/:id/findings/:finding_id/status`
  - `POST /api/reviews/:id/findings/:finding_id/chat`

## Alternatives Considered

1. **Tauri IPC commands + separate RPC for Rust TUI:** Rejected — forces duplicating serialization and streaming across two protocols and breaks `INV-01`.
2. **WebSockets instead of REST + SSE:** Rejected — client actions are discrete request/response mutations while live updates are strictly server-to-client, making HTTP + SSE simpler to debug, cache-free, and trivial to consume from both browser `EventSource` and Rust HTTP streams.
3. **SQLite persistence in Phase 2:** Deferred — review sessions are ephemeral local workbench runs; settled finding IDs are already exportable as portable JSON (`GET /api/reviews/:id/settled`).

## Trade-offs

- **Pros:** One narrow seam shared identically by SolidJS and `ratatui`; full unit testability of HTTP routing and security checks without binding sockets; zero duplicate domain logic.
- **Cons:** In-memory review state resets when `buenzli serve` restarts.

## Revisit Trigger

Revisit persistence (e.g., local SQLite cache) only if users need cross-restart review history or multi-repo dashboards.
