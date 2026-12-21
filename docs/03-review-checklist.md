# Adversarial Review Checklist (`docs/03-review-checklist.md`)

Used by fresh-context reviewer subagents (and by `buenzli review` itself once dogfooding is active) before any PR is merged.

## Verdict Protocol

- Every finding must cite `path:line` and be tagged **`BLOCKER`** or **`NIT`**.
- **Verdict:**
  - `APPROVE` — 0 `BLOCKER`s remaining.
  - `REQUEST_CHANGES` — 1 or more `BLOCKER`s must be fixed and re-reviewed.
- Do not invent speculative problems; report only concrete issues grounded in the diff.

---

## Facet 1: Correctness & Cross-Platform Portability

- **Gleam (`backend/`):**
  - Exhaustive pattern matching; no `let assert` / `panic` / `todo` in non-test production paths.
  - Clean `Result` error propagation; malformed external inputs (git diffs, runner JSON, `.buenzli.yml`) degrade with typed errors rather than crashes.
  - OTP actors/processes handle timeouts, crashes, and cancellation cleanly without leaking orphaned OS subprocesses.
- **Rust (`apps/desktop/src-tauri/`, `apps/tui/`):**
  - No `unwrap()` / `expect()` on fallible runtime I/O in non-test code.
  - Proper terminal cleanup on panic/exit in `apps/tui` (restore raw mode / alternate screen).
- **SolidJS / TypeScript (`apps/desktop/src/`):**
  - Proper SolidJS reactivity (no accidental signal destructuring losing reactivity, proper cleanup of SSE/event listeners via `onCleanup`).
- **3-OS Portability (`INV-04`):**
  - No hardcoded Unix `/` path assumptions, POSIX-only shell flags, or macOS-only shortcuts.
- **Tests:**
  - Non-trivial logic has deterministic unit tests covering edge cases and failure paths.

## Facet 2: Security & Architectural Invariants (`INV-01`–`INV-06`)

- **`INV-01` Thin Clients:** Zero diff parsing, facet orchestration, forge logic, or runner execution leaked into `apps/desktop/src/`, `apps/desktop/src-tauri/`, or `apps/tui/`.
- **`INV-02` Pure Gleam Core:** Core domain, diff parser, merger, and bar evaluator contain zero filesystem, shell, or HTTP side effects.
- **`INV-03` Runner & Forge Isolation:** Provider-specific CLI flags, HTTP payloads, and `gh` calls stay strictly inside their adapter modules.
- **Read-Only Agent Enforcement:** Review runners never mutate the working tree, commit, push, or post GitHub comments without explicit user action.
- **Secret Hygiene:** API keys, `gh` tokens, and env credentials are never logged, persisted to disk, echoed into error messages, or passed as world-readable CLI flags when env/stdin is safer.
- **Input & Subprocess Safety:** No shell interpolation (`sh -c`) with untrusted PR titles, branch names, file paths, or prompts; pass arguments cleanly and cap untrusted prompt/diff sizes.
- **`INV-06` Provider ToS Compliance:** Verify every runner uses only official documented APIs (with user-supplied API keys) or officially documented headless CLI invocations—zero token/cookie harvesting, client spoofing, or ToS bypasses.

## Facet 3: Performance

- **Large-Diff Resilience:** Diff parsing and hunk extraction scale linearly ($O(n)$) with diff size; avoid quadratic string concatenation or repeated full-file scans.
- **Bounded Memory & Payloads:** Cap excerpt/context sizes sent to runners and limit retained output buffers so massive PRs or binary/generated files don't OOM or stall runs.
- **Concurrency & Responsiveness:**
  - Parallel facet execution uses bounded concurrency and per-runner timeouts.
  - Never block the Tauri main thread or `ratatui` render loop on synchronous network/process I/O.
  - SolidJS lists/diff hunks avoid unnecessary full-tree re-renders on streaming SSE updates.
- **No Redundant I/O:** Fetch `git diff` and repo context once per review run and share across facets instead of re-reading per agent.

## Facet 4: Sloppiness & Anti-Bloat (`INV-05`)

- **No Speculative Abstractions:** Reject unused traits/wrappers, premature plugin frameworks, or dead code.
- **No Scope Creep:** Verify changes stay strictly inside `buenzli`'s agent-first scope (no PR inbox, full-PR diff clone, worktree manager, etc.).
- **Signal-Only Comments:** Flag comments that merely restate what the code already says; keep comments focused on *why* or invariants.
- **Meaningful Tests:** Reject tautological tests (mocks asserting mocks, assertions that cannot fail).
- **Clean Module Seams:** Verify changes respect narrow boundaries so future swaps (runners, UIs, transports) stay localized.
