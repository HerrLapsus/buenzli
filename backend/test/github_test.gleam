import buenzli/cli
import buenzli/diff.{Added, CodeSnippet, DiffLine}
import buenzli/github.{
  PostMergeFailed, PostMergeNoRuns, PostMergeNotMerged, PostMergePassed,
  PostMergePending, PostMergePr, PostMergeReport, PostMergeSha, PrNumber, PrUrl,
  WorkflowRun,
}
import buenzli/review.{
  Cli, CodeLocation, Finding, High, Major, Medium, Open, RunnerSource, Security,
}
import gleam/bit_array
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import gleeunit/should

pub fn parse_pr_ref_validates_numbers_and_github_urls_test() {
  github.parse_pr_ref("14") |> should.equal(Ok(PrNumber(14)))
  github.parse_pr_ref("#42") |> should.equal(Ok(PrNumber(42)))
  github.parse_pr_ref("https://github.com/HerrLapsus/buenzli/pull/15")
  |> should.equal(Ok(PrUrl("HerrLapsus", "buenzli", 15)))

  // Reject unsafe/invalid refs
  github.parse_pr_ref("") |> should.be_error
  github.parse_pr_ref("-14") |> should.be_error
  github.parse_pr_ref("--repo=evil") |> should.be_error
  github.parse_pr_ref("http://github.com/HerrLapsus/buenzli/pull/15")
  |> should.be_error
  github.parse_pr_ref("https://evil.example/HerrLapsus/buenzli/pull/15")
  |> should.be_error
  github.parse_pr_ref("https://github.com/../buenzli/pull/15")
  |> should.be_error
  github.parse_pr_ref("https://github.com/a/b/pull/15?foo=1")
  |> should.be_error
  github.parse_pr_ref("https://github.com:8443/a/b/pull/15")
  |> should.be_error
  github.parse_pr_ref("https://user@github.com/a/b/pull/15")
  |> should.be_error
  github.parse_pr_ref("https://github.com/a/b/pull/15#frag")
  |> should.be_error
  github.parse_pr_ref("0")
  |> should.be_error
  github.parse_pr_ref("#0")
  |> should.be_error
}

pub fn parse_post_merge_target_accepts_pr_or_hex_sha_test() {
  github.parse_post_merge_target("#12")
  |> should.equal(Ok(PostMergePr(PrNumber(12))))
  github.parse_post_merge_target("2621738")
  |> should.equal(Ok(PostMergeSha("2621738")))
  github.parse_post_merge_target("ABCDEF1234567890")
  |> should.equal(Ok(PostMergeSha("abcdef1234567890")))

  // Reject too-short or non-hex SHAs or flags
  github.parse_post_merge_target("abc12") |> should.be_error
  github.parse_post_merge_target("zzzzzzz") |> should.be_error
  github.parse_post_merge_target("--commit=main") |> should.be_error
}

pub fn decode_pr_metadata_and_workflow_runs_test() {
  let pr_json =
    "{\"number\":14,\"title\":\"Add TUI\",\"body\":\"Implements ratatui client\",\"baseRefName\":\"main\",\"headRefName\":\"feat/tui\",\"url\":\"https://github.com/HerrLapsus/buenzli/pull/14\",\"state\":\"MERGED\",\"mergeCommit\":{\"oid\":\"2621738abcdef\"}}"
  let assert Ok(meta) = github.decode_pr_metadata(pr_json)
  meta.number |> should.equal(14)
  meta.title |> should.equal("Add TUI")
  meta.merge_commit_sha |> should.equal(Some("2621738abcdef"))

  let runs_json =
    "[{\"databaseId\":101,\"name\":\"CI\",\"status\":\"completed\",\"conclusion\":\"failure\",\"url\":\"https://github.com/HerrLapsus/buenzli/actions/runs/101\"}]"
  let assert Ok(runs) = github.decode_workflow_runs(runs_json)
  let #(status, failing, summary) = github.classify_post_merge_runs(runs)
  status |> should.equal(PostMergeFailed)
  failing |> should.be_some
  string.contains(summary, "FAILED") |> should.be_true

  // Reject hostile mergeCommit.oid and non-positive databaseId from untrusted JSON
  let bad_sha_json =
    "{\"number\":14,\"title\":\"X\",\"baseRefName\":\"main\",\"headRefName\":\"b\",\"url\":\"https://github.com/a/b/pull/14\",\"state\":\"MERGED\",\"mergeCommit\":{\"oid\":\"--evil-flag\"}}"
  github.decode_pr_metadata(bad_sha_json) |> should.be_error

  let bad_run_id_json =
    "[{\"databaseId\":0,\"name\":\"CI\",\"status\":\"completed\",\"conclusion\":\"failure\",\"url\":\"\"}]"
  github.decode_workflow_runs(bad_run_id_json) |> should.be_error
  let neg_run_id_json =
    "[{\"databaseId\":-7,\"name\":\"CI\",\"status\":\"completed\",\"conclusion\":\"failure\",\"url\":\"\"}]"
  github.decode_workflow_runs(neg_run_id_json) |> should.be_error
}

pub fn classify_post_merge_runs_handles_all_states_test() {
  let #(s_empty, _, _) = github.classify_post_merge_runs([])
  s_empty |> should.equal(PostMergeNoRuns)

  let ok_run = WorkflowRun(1, "CI", "completed", "success", "https://example")
  let pending_run = WorkflowRun(2, "Release", "in_progress", "", "")
  let #(s_ok, _, _) = github.classify_post_merge_runs([ok_run])
  s_ok |> should.equal(PostMergePassed)

  let #(s_pend, _, _) = github.classify_post_merge_runs([ok_run, pending_run])
  s_pend |> should.equal(PostMergePending)
}

pub fn extract_first_error_excerpt_finds_error_and_renders_markdown_test() {
  let raw_log =
    "Step 1: checkout\nStep 2: build\n##[error]error: expected Int, found String\n  --> src/app.gleam:42\nProcess exited with code 1\n"
  let assert Some(excerpt) = github.extract_first_error_excerpt(raw_log)
  string.contains(excerpt, "##[error]error: expected Int") |> should.be_true
  string.contains(excerpt, "Step 1") |> should.be_false

  let report =
    PostMergeReport(
      target: "#14",
      commit_sha: Some("2621738"),
      status: PostMergeFailed,
      summary: "Post-merge check FAILED in workflow 'CI'",
      failing_run_name: Some("CI"),
      failing_run_url: Some(
        "https://github.com/HerrLapsus/buenzli/actions/runs/1",
      ),
      error_excerpt: Some(excerpt),
      runs: [],
    )
  let md = github.render_post_merge_markdown(report)
  string.contains(md, "FAILED") |> should.be_true
  string.contains(md, "First Error Excerpt") |> should.be_true
}

pub fn format_finding_comment_uses_dynamic_fences_and_sanitizes_marker_test() {
  let finding =
    Finding(
      id: "src/a.gleam:2:security:bad-->id",
      location: CodeLocation("src/a.gleam", 2, 3),
      facet: Security,
      severity: Major,
      impact: High,
      likelihood: Medium,
      title: "Unsafe token",
      rationale: "Do not echo secret",
      suggestion: Some("```gleam\nredact(tok)\n```"),
      sources: [RunnerSource(Cli("claude"), "default", Security)],
      status: Open,
    )
  let snippet =
    CodeSnippet("src/a.gleam", 2, 2, [
      DiffLine(Added, None, Some(2), "echo(tok)"),
    ])
  let comment = github.format_finding_comment(finding, Some(snippet))
  string.contains(
    comment,
    "<!-- buenzli-finding-id: src/a.gleam:2:security:bad-id -->",
  )
  |> should.be_true
  string.contains(comment, "````\n```gleam") |> should.be_true

  // Nested breakout payloads cannot reconstruct `-->` or `--!>`
  let nested = github.sanitize_comment_marker("a---->>b--!>c")
  string.contains(nested, "--") |> should.be_false
  string.contains(nested, ">") |> should.be_false
}

pub fn build_comment_args_enforces_equals_flag_and_windows_argv_budget_test() {
  let huge_body = "-" <> string.repeat("a", 30_000)
  let args = github.build_comment_args(PrNumber(15), huge_body)
  let assert Ok(body_arg) =
    list.find(args, fn(a) { string.starts_with(a, "--body=-") })
  let body_bytes = body_arg |> bit_array.from_string |> bit_array.byte_size
  { body_bytes <= 24_050 } |> should.be_true
}

pub fn extract_excerpt_and_post_merge_exit_codes_edge_cases_test() {
  github.extract_first_error_excerpt("") |> should.equal(None)
  github.extract_first_error_excerpt("   \n\r\n  ") |> should.equal(None)
  let assert Some(fallback) =
    github.extract_first_error_excerpt("line one\nline two\n")
  string.contains(fallback, "line one") |> should.be_true

  // All 5 post-merge exit codes with and without --require-pass
  cli.post_merge_exit_code(False, PostMergeFailed) |> should.equal(0)
  cli.post_merge_exit_code(True, PostMergePassed) |> should.equal(0)
  cli.post_merge_exit_code(True, PostMergeFailed) |> should.equal(3)
  cli.post_merge_exit_code(True, PostMergePending) |> should.equal(2)
  cli.post_merge_exit_code(True, PostMergeNoRuns) |> should.equal(2)
  cli.post_merge_exit_code(True, PostMergeNotMerged) |> should.equal(2)
}

pub fn comment_cli_allows_help_flag_as_body_value_test() {
  let assert Ok(cli.Comment(opts)) =
    cli.parse_args(["comment", "--pr", "15", "--body", "--help", "--confirm"])
  opts.body |> should.equal("--help")
  opts.confirmed |> should.be_true

  cli.parse_args(["comment", "--help"]) |> should.equal(Ok(cli.Help))
  cli.parse_args(["comment", "--pr", "15", "--body", "   "])
  |> should.be_error
  cli.parse_args(["post-merge", "15", "extra"]) |> should.be_error
}
