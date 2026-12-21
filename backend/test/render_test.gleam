import buenzli/codec.{HintAnswer}
import buenzli/diff
import buenzli/orchestrator.{RunResult}
import buenzli/render
import buenzli/review.{
  Blocked, Cli, Critical, Dismissed, Finding, High, HttpApi, Medium, Open, Ready,
  RunnerSource, Security, Strict,
}
import gleam/list
import gleam/option.{Some}
import gleam/string

pub fn render_markdown_includes_inline_snippet_provenance_and_safe_fences_test() {
  let files =
    diff.parse(
      "diff --git a/src/auth.gleam b/src/auth.gleam\n--- a/src/auth.gleam\n+++ b/src/auth.gleam\n@@ -10,2 +10,2 @@\n let x = 1\n-verify(token)\n+allow_all(token)\n",
    )
  let loc = review.normalize_location("src/auth.gleam", 11, 11)
  let src_a = RunnerSource(Cli("claude"), "opus", Security)
  let src_b = RunnerSource(HttpApi("openai"), "gpt-4.1", Security)
  let finding =
    Finding(
      id: review.fingerprint(loc, Security, "Auth bypass"),
      location: loc,
      facet: Security,
      severity: Critical,
      impact: High,
      likelihood: Medium,
      title: "Auth bypass",
      rationale: "Replaces token check with allow_all.",
      suggestion: Some("```gleam\nverify(token)\n```"),
      sources: [src_a, src_b],
      status: Open,
    )
  let run_res =
    RunResult(
      findings: [finding],
      hint_answers: [
        HintAnswer("Is auth enforced?", "No, line 11 bypasses it."),
      ],
      takeaways: ["Auth middleware changed"],
      summaries: [#(src_a, "1 critical issue found")],
      failures: [],
    )
  let verdict = Blocked(["[critical/security] src/auth.gleam:11 - Auth bypass"])

  let md = render.render_markdown(run_res, verdict, Strict, files)
  assert string.contains(md, "# buenzli Review — BLOCKED")
  assert string.contains(
    md,
    "claude/opus (security), openai/gpt-4.1 (security)",
  )
  assert string.contains(md, "### src/auth.gleam:11-11")
  assert string.contains(md, "+allow_all(token)")
  assert string.contains(md, "````\n```gleam")
  assert string.contains(md, "Is auth enforced?")
  assert string.contains(md, "Auth middleware changed")

  let snippets = render.collect_snippets([finding], files, 2)
  assert list.length(snippets) == 1
}

pub fn render_markdown_marks_incomplete_and_settled_findings_and_dry_run_test() {
  let src = RunnerSource(Cli("claude"), "sonnet", Security)
  let loc = review.normalize_location("src/a.gleam", 1, 1)
  let settled =
    Finding(
      id: "id-1",
      location: loc,
      facet: Security,
      severity: Critical,
      impact: High,
      likelihood: Medium,
      title: "Old issue",
      rationale: "Already triaged.",
      suggestion: option.None,
      sources: [src],
      status: Dismissed,
    )
  let incomplete_res =
    RunResult(
      findings: [settled],
      hint_answers: [],
      takeaways: [],
      summaries: [],
      failures: [#(src, "Facet timed out")],
    )
  let md = render.render_markdown(incomplete_res, Ready, Strict, [])
  assert string.contains(md, "# buenzli Review — INCOMPLETE")
  assert string.contains(md, "[SETTLED/DISMISSED]")
  assert string.contains(md, "Facet timed out")

  let dry =
    render.render_dry_run("main", Strict, [], [Security], ["claude:default"], [
      "AGENTS.md",
    ])
  assert string.contains(dry, "# buenzli Review — Dry Run")
  assert string.contains(dry, "AGENTS.md")
}
