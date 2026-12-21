# ADR-0002: Parallel Specialist Facet Actors and All-Runner Abstraction

- **Status:** Accepted
- **Date:** 2026-12-21
- **Related:** `INV-02`, `INV-03`, `INV-06`, `REQ-FAC-01`, `REQ-RUN-01`, `REQ-RUN-02`, `REV-02`

## Context

`buenzli` exists to make sure every critical dimension of a change is reviewed thoroughly without building a bloated IDE clone. The owner also wants to compare findings across different AI models and providers over time.

## Decision

1. Split each review run into independent specialist facets (**Security**, **Performance**, **Sloppiness**, **Architecture & Patterns**, **Correctness & Concurrency**, **Contracts & Breaking Changes**, **Test Quality**, and **Holistic / PR Description**) executed concurrently as BEAM/OTP actors.
2. Isolate all AI execution behind a single Gleam runner boundary supporting **both officially documented CLI headless modes** (`claude`, `codex`, `gemini`, custom read-only commands) **and official direct LLM HTTP APIs** (Anthropic, OpenAI/OpenAI-compatible, Google Gemini), strictly complying with each provider's Terms of Service (`INV-06`).
3. Tag every finding with provenance `(runner, model, facet)` and merge overlapping findings deterministically in pure Gleam so users can compare models side by side.

## Alternatives Considered

1. **Monolithic single review prompt:** Fewer LLM calls, but dilutes focus across facets and prevents routing different models to different facets.
2. **Single CLI runner (e.g., Claude Code only):** Simpler adapter code initially, but blocks cross-provider model comparison and direct API usage.

## Trade-Offs

- **Gain:** Sharper specialist prompts, natural fit for OTP concurrency, vendor independence, and first-class model comparison.
- **Cost:** Higher total token usage when running all facets across multiple models; mitigated by per-facet opt-in/routing and bounded diff excerpts.

## Revisit Trigger (`REV-02`)

Re-evaluate facet granularity or prompt batching if real-world dogfooding shows excessive latency/cost on small PRs (candidate: auto-bundling lightweight facets like Description + Slop on tiny diffs).
