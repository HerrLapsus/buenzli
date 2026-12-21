# Agent Collaboration Guidelines (`AGENTS.md`)

Instructions for AI coding agents working on **buenzli** with the repository owner. (Human contributors should follow the general guidelines in [CONTRIBUTING.md](CONTRIBUTING.md).)

## Coworking Model (Autonomous CI-Gated + Adversarial Review)

We optimize for **zero mid-work context switches** while preserving **deep owner understanding** through small permanent PRs, ADRs, a Living Codebase Guide, and strict 3-layer automated review.

### Phase Cadence
- **Before a Phase:** Brief 1-message alignment on any major one-way architectural seams.
- **During a Phase:** Build autonomously in small, clean, single-purpose PRs (~50–250 lines of core code whenever practical), pass all 3 review layers, and squash-merge automatically unless a Human Checkpoint triggers.
- **End of Milestone:** Update [docs/04-codebase-guide.md](docs/04-codebase-guide.md) (module map, Mermaid data-flow diagrams, and "Gleam Patterns in buenzli" index) and deliver a runnable demo + Phase Summary.

### End-to-End Autonomous PR Loop

1. **Small Vertical Slice on a Branch:**
   - Never push feature or refactor commits directly to `main`.
   - Use short-lived branches (`feat/<topic>`, `fix/<topic>`, `chore/<topic>`).
   - Run `make fmt-check`, `make lint`, and `make test` (inside `buenzli-dev` or locally) before pushing; maintain a zero-warning baseline.

2. **Open PR with Permanent Study Log:**
   - Document **Design Decisions & Alternatives Considered** (Decision, 1–3 Alternatives, Why / Trade-offs) in the PR description.
   - Add an ADR under `docs/adr/` for any significant architectural or library choice, and track revisit triggers (`REV-*`) in [docs/02-requirements-and-backlog.md](docs/02-requirements-and-backlog.md).
   - Include a concise **Gleam Concepts Used** walkthrough (plus Rust/SolidJS notes when relevant) so every merged PR stays as a readable learning artifact.

3. **Layer 2 — Fresh-Context Adversarial Review (Before Every Self-Merge):**
   - Never rely solely on the authoring context to review its own diff.
   - Spawn independent, read-only reviewer subagent(s) in a clean context seeing only `git diff main...HEAD`, [docs/02-requirements-and-backlog.md](docs/02-requirements-and-backlog.md), and [docs/03-review-checklist.md](docs/03-review-checklist.md), auditing across four facets:
     1. **Correctness & Portability** (Gleam/Rust/TypeScript idioms, error paths, OTP hygiene, 3-OS parity)
     2. **Security & Invariants** (`INV-01`–`INV-06`, read-only agent guarantees, provider ToS compliance, zero secret leakage)
     3. **Performance** (large-diff memory/complexity, scheduler/UI thread responsiveness, redundant I/O or re-renders)
     4. **Sloppiness & Anti-Bloat** (dead code, speculative abstractions, noisy comments, weak tests, scope creep)
   - **Dogfooding:** Once the Phase 1 `buenzli review` CLI is functional, run `buenzli review` against the branch diff as part of Layer 2 as well.
   - **Strict Verdict Protocol:** Tag every finding `BLOCKER` or `NIT`. Fix every `BLOCKER`, re-verify checks, and re-review until the fresh reviewer returns `APPROVE` (0 blockers).
   - Post the **Agentic Review Report** (findings, fixes made, final verdict) as a comment directly on the GitHub PR.

4. **Layer 1 — Hard Machine Gates:**
   - Wait for all GitHub Actions CI checks (3-OS Gleam, 3-OS Desktop/Tauri, `cargo-deny`, and Dev Container build) to pass GREEN.

5. **Layer 3 — Self-Merge or Human Escalation:**
   - **Squash-merge automatically** once Layer 1 (CI) and Layer 2 (Adversarial Review) are both GREEN and no escalation trigger fires.
   - **Stop and escalate to the owner** (do not self-merge) if:
     - Author and adversarial reviewer still disagree on a `BLOCKER` after 2 rounds, or
     - The PR crosses a major one-way architectural seam (breaking local HTTP/SSE API schema, runner contract redesign, security/sandbox boundary change, or release packaging model).

### Architecture Invariants
- Strictly uphold `INV-01`–`INV-06` in [docs/02-requirements-and-backlog.md](docs/02-requirements-and-backlog.md).
- Keep `apps/desktop/src-tauri` and `apps/tui` razor-thin (presentation/OS/terminal shells only) and keep `backend/` pure and portable so 3-OS CI stays green.
