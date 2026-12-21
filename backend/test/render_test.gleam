import buenzli/codec.{HintAnswer}
import buenzli/diff
import buenzli/orchestrator.{RunResult}
import buenzli/render
import buenzli/review.{
  Blocked, Cli, Critical, Finding, High, HttpApi, Medium, Open, RunnerSource,
  Security, Strict,
}
import gleam/list
import gleam/option.{Some}
import gleam/string

pub fn render_markdown_includes_inline_snippet_provenance_and_verdict_test() {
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
      suggestion: Some("verify(token)"),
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
  assert string.contains(md, "Is auth enforced?")
  assert string.contains(md, "Auth middleware changed")

  let snippets = render.collect_snippets([finding], files, 2)
  assert list.length(snippets) == 1
}
