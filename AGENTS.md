# Agent Collaboration Guidelines (`AGENTS.md`)

Instructions for AI coding agents working on **buenzli** with the repository owner. (Human contributors should follow the general guidelines in [CONTRIBUTING.md](CONTRIBUTING.md).)

## Collaboration Style (Mode C — Review-First & Learning-Focused)

1. **Always use branches and Pull Requests:**
   - Never push feature or refactor commits directly to `main`.
   - Create a short-lived branch (`feat/<topic>`, `fix/<topic>`, `chore/<topic>`) and open a GitHub PR for review.
   - Wait for the user to review and merge—do not self-merge unless explicitly asked.

2. **Keep PRs small and single-purpose:**
   - Target roughly **50–250 lines of code** (typically 1–3 files) per PR whenever practical.
   - Split multi-step features into clean, reviewable vertical slices (each PR should compile, pass tests, and leave `main` shippable).

3. **Always explain decisions & alternatives considered:**
   - For every meaningful design, architecture, library, or API choice—both in chat and in the PR description—explicitly state:
     - **Decision:** What was chosen.
     - **Alternatives considered:** 1–3 realistic alternatives that were evaluated.
     - **Why / Trade-offs:** Concrete reasons for picking this option (and what we're deferring or giving up).

4. **Include a concise Gleam walkthrough in every code PR:**
   - Add a short **Gleam Concepts Used** section to the PR description explaining key Gleam idioms, custom types/ADTs, pattern matching, `Result`/`Option` pipelines, `use` expressions, OTP actors, or SolidJS/Tauri integration choices introduced by the diff so the owner builds real Gleam fluency through reviews.

5. **Respect architecture invariants & verification:**
   - Follow `INV-01`–`INV-05` and scope boundaries in [docs/02-requirements-and-backlog.md](docs/02-requirements-and-backlog.md).
   - Run `make fmt-check`, `make lint`, and `make test` (locally or inside the `buenzli-dev` container) before pushing; maintain a zero-warning baseline.
   - Keep `apps/desktop/src-tauri` and `apps/tui` razor-thin (presentation/OS/terminal shells only) and keep `backend/` pure and portable so cross-platform CI (`ubuntu`, `windows`, `macos`) stays green.
