import buenzli/cli.{Help, Review, Version}
import buenzli/git
import buenzli/review.{Blocked, Performance, Ready, Security, Standard}
import buenzli/runner.{ClaudeCli, OpenAiApi}
import gleam/option.{Some}

pub fn parse_args_handles_help_version_dedup_and_review_flags_test() {
  assert cli.parse_args([]) == Ok(Help)
  assert cli.parse_args(["--help"]) == Ok(Help)
  assert cli.parse_args(["review", "--help"]) == Ok(Help)
  assert cli.parse_args(["version"]) == Ok(Version)

  let assert Ok(Review(opts)) =
    cli.parse_args([
      "review",
      "--repo",
      "../repo",
      "--base",
      "origin/main",
      "--committed",
      "--facets",
      "security,perf,security",
      "--runners",
      "claude:opus,openai:gpt-4.1,claude:opus",
      "--hint",
      "Check auth",
      "--hint",
      "Check locks",
      "--bar",
      "standard",
      "--diff-budget",
      "12000",
      "--context-budget",
      "4000",
      "--concurrency",
      "2",
      "--timeout",
      "60000",
      "--json",
      "--require-ready",
      "--dry-run",
    ])

  assert opts.repo_dir == "../repo"
  assert opts.base_ref == "origin/main"
  assert opts.committed_only == True
  assert opts.facets == Some([Security, Performance])
  assert opts.runners
    == [
      ClaudeCli(Some("opus")),
      OpenAiApi("gpt-4.1", "OPENAI_API_KEY", "https://api.openai.com"),
    ]
  assert opts.hints == ["Check auth", "Check locks"]
  assert opts.bar == Some(Standard)
  assert opts.diff_budget_bytes == 12_000
  assert opts.context_budget_bytes == 4000
  assert opts.concurrency == 2
  assert opts.timeout_ms == 60_000
  assert opts.json_output == True
  assert opts.require_ready == True
  assert opts.dry_run == True
}

pub fn exit_code_for_is_fail_closed_under_require_ready_test() {
  assert cli.exit_code_for(True, Ready, 0) == 0
  assert cli.exit_code_for(True, Ready, 1) == 2
  assert cli.exit_code_for(True, Blocked(["err"]), 0) == 3
  assert cli.exit_code_for(True, Blocked(["err"]), 2) == 3
  assert cli.exit_code_for(False, Blocked(["err"]), 1) == 0
}

pub fn parse_args_rejects_invalid_flags_and_git_ref_injection_test() {
  assert case cli.parse_args(["review", "--base", "--exec=evil"]) {
    Error(_) -> True
    Ok(_) -> False
  }
  assert case cli.parse_args(["review", "--facets", "unknown"]) {
    Error(_) -> True
    Ok(_) -> False
  }
  assert case cli.parse_args(["review", "--concurrency", "0"]) {
    Error(_) -> True
    Ok(_) -> False
  }
  assert case cli.parse_args(["review", "--base"]) {
    Error(_) -> True
    Ok(_) -> False
  }
  assert case git.validate_git_ref("-bad") {
    Error(_) -> True
    Ok(_) -> False
  }
  assert case git.validate_git_ref("main\u{001b}[31m") {
    Error(_) -> True
    Ok(_) -> False
  }
}
