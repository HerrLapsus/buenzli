import buenzli/diff
import buenzli/prompt.{ContextDoc, PromptInput}
import buenzli/review.{Performance, Security}
import gleam/bit_array
import gleam/option.{None, Some}
import gleam/string

pub fn build_prompt_includes_facet_untrusted_pr_hints_and_settled_test() {
  let files =
    diff.parse(
      "diff --git a/src/auth.gleam b/src/auth.gleam\n--- a/src/auth.gleam\n+++ b/src/auth.gleam\n@@ -1 +1 @@\n-old\n+new\n",
    )
  let built =
    prompt.build(PromptInput(
      facet: Security,
      diff_files: files,
      context_docs: [ContextDoc("AGENTS.md", "Follow INV-01")],
      focus_paths: ["src/auth/**"],
      published_paths: ["api/openapi.yaml"],
      hints: ["Is token validation constant-time?"],
      settled_ids: ["src/auth.gleam:1:security:old-nit"],
      pr_title: Some("Harden auth"),
      pr_body: Some("Adds token check"),
      diff_budget_bytes: 8000,
      context_budget_bytes: 2000,
    ))

  assert string.contains(built, "## Facet: Security")
  assert string.contains(built, "<<<untrusted_pr_metadata")
  assert string.contains(built, "Is token validation constant-time?")
  assert string.contains(built, "src/auth.gleam:1:security:old-nit")
  assert string.contains(built, "Follow INV-01")
  assert string.contains(built, "+new")
}

pub fn build_prompt_enforces_context_byte_budget_test() {
  let huge_doc = ContextDoc("docs/spec.md", string.repeat("a", 500))
  let built =
    prompt.build(PromptInput(
      facet: Performance,
      diff_files: [],
      context_docs: [huge_doc],
      focus_paths: [],
      published_paths: [],
      hints: [],
      settled_ids: [],
      pr_title: None,
      pr_body: None,
      diff_budget_bytes: 1000,
      context_budget_bytes: 80,
    ))

  assert string.contains(built, "context truncated to byte budget")
  assert bit_array.byte_size(bit_array.from_string(built)) < 1800
}
