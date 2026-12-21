## Summary

<!-- Briefly describe what this PR changes and why. -->

- Spec / Requirement ref: `REQ-...` / `INV-...` / `ADR-...` (if applicable)

## Design Decisions & Alternatives Considered

<!-- For non-trivial choices, note what else was considered and why this approach was chosen. -->

- **Decision:**
- **Alternatives considered:**
- **Trade-offs:**

## Gleam Concepts Used

<!-- Short walkthrough of Gleam idioms (custom types, pattern matching, Result/Option, pipelines, OTP actors, etc.) introduced in this PR. -->

-

## How to Verify

```bash
make fmt-check
make lint
make test
```

## Checklist

- [ ] PR is small and focused on a single logical change
- [ ] `make fmt-check`, `make lint`, and `make test` pass with zero warnings
- [ ] Architectural invariants (`docs/02-requirements-and-backlog.md`) are preserved
- [ ] Fresh-context adversarial review (`docs/03-review-checklist.md`) passed with 0 blockers and report posted as PR comment
- [ ] Docs / ADR / Codebase Guide updated where relevant
