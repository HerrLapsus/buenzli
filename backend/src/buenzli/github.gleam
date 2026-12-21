import buenzli/diff.{type CodeSnippet}
import buenzli/proc
import buenzli/render
import buenzli/review.{type Finding}
import gleam/bit_array
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import gleam/uri

const gh_timeout_ms = 30_000

const max_gh_meta_bytes = 1_048_576

const max_gh_diff_bytes = 10_000_000

const max_gh_log_bytes = 2_097_152

const max_comment_bytes = 24_000

const max_excerpt_lines = 12

const max_excerpt_bytes = 1200

pub type PrTarget {
  PrNumber(number: Int)
  PrUrl(owner: String, repo: String, number: Int)
}

pub type PostMergeTarget {
  PostMergePr(PrTarget)
  PostMergeSha(String)
}

pub type PrMetadata {
  PrMetadata(
    number: Int,
    title: String,
    body: String,
    base_ref: String,
    head_ref: String,
    url: String,
    state: String,
    merge_commit_sha: Option(String),
  )
}

pub type PrContext {
  PrContext(meta: PrMetadata, raw_diff: String)
}

pub type WorkflowRun {
  WorkflowRun(
    id: Int,
    name: String,
    status: String,
    conclusion: String,
    url: String,
  )
}

pub type PostMergeStatus {
  PostMergePassed
  PostMergePending
  PostMergeFailed
  PostMergeNotMerged
  PostMergeNoRuns
}

pub type PostMergeReport {
  PostMergeReport(
    target: String,
    commit_sha: Option(String),
    status: PostMergeStatus,
    summary: String,
    failing_run_name: Option(String),
    failing_run_url: Option(String),
    error_excerpt: Option(String),
    runs: List(WorkflowRun),
  )
}

pub fn parse_pr_ref(raw: String) -> Result(PrTarget, String) {
  let clean = string.trim(raw)
  case clean == "" || string.starts_with(clean, "-") {
    True -> Error("Invalid PR reference")
    False -> {
      let without_hash = case string.starts_with(clean, "#") {
        True -> string.drop_start(clean, 1)
        False -> clean
      }
      case int.parse(without_hash) {
        Ok(num) if num > 0 -> Ok(PrNumber(num))
        _ -> parse_github_pr_url(clean)
      }
    }
  }
}

pub fn parse_post_merge_target(raw: String) -> Result(PostMergeTarget, String) {
  let clean = string.trim(raw)
  case clean == "" || string.starts_with(clean, "-") {
    True ->
      Error(
        "Invalid post-merge target (expected PR number, GitHub PR URL, or commit SHA)",
      )
    False ->
      case
        string.starts_with(clean, "#") || string.starts_with(clean, "https://")
      {
        True ->
          case parse_pr_ref(clean) {
            Ok(pr) -> Ok(PostMergePr(pr))
            Error(err) -> Error(err)
          }
        False ->
          case is_valid_commit_sha(clean) {
            True -> Ok(PostMergeSha(string.lowercase(clean)))
            False ->
              case parse_pr_ref(clean) {
                Ok(pr) -> Ok(PostMergePr(pr))
                Error(_) ->
                  Error(
                    "Invalid post-merge target (expected PR number, https://github.com/<owner>/<repo>/pull/<n>, or 7-40 char hex SHA)",
                  )
              }
          }
      }
  }
}

pub fn format_pr_target(target: PrTarget) -> String {
  case target {
    PrNumber(num) -> "#" <> int.to_string(num)
    PrUrl(owner, repo, num) -> owner <> "/" <> repo <> "#" <> int.to_string(num)
  }
}

pub fn load_pr(
  repo_dir: String,
  target: PrTarget,
) -> Result(PrContext, String) {
  case fetch_pr_metadata(repo_dir, target) {
    Error(err) -> Error(err)
    Ok(meta) -> {
      let diff_args =
        list.append(
          ["pr", "diff", int.to_string(pr_number(target)), "--color=never"],
          repo_flag_args(target),
        )
      case
        proc.run_stdout(
          "gh",
          diff_args,
          repo_dir,
          gh_timeout_ms,
          max_gh_diff_bytes,
        )
      {
        Error(err) -> Error("Failed to run gh pr diff: " <> err)
        Ok(res) ->
          case res.exit_code == 0 {
            True -> Ok(PrContext(meta: meta, raw_diff: res.output))
            False ->
              Error(format_gh_failure("gh pr diff", res.exit_code, res.output))
          }
      }
    }
  }
}

pub fn build_comment_args(target: PrTarget, body: String) -> List(String) {
  let bounded = truncate_utf8(string.trim(body), max_comment_bytes)
  list.append(
    [
      "pr",
      "comment",
      int.to_string(pr_number(target)),
      "--body=" <> bounded,
    ],
    repo_flag_args(target),
  )
}

pub fn post_pr_comment(
  repo_dir: String,
  target: PrTarget,
  body: String,
) -> Result(String, String) {
  let clean_body = string.trim(body)
  case clean_body == "" {
    True -> Error("Comment body cannot be empty")
    False -> {
      let args = build_comment_args(target, clean_body)
      case
        proc.run_stdout("gh", args, repo_dir, gh_timeout_ms, max_gh_meta_bytes)
      {
        Error(err) -> Error("Failed to run gh pr comment: " <> err)
        Ok(res) ->
          case res.exit_code == 0 {
            True -> Ok(string.trim(res.output))
            False ->
              Error(format_gh_failure(
                "gh pr comment",
                res.exit_code,
                res.output,
              ))
          }
      }
    }
  }
}

pub fn check_post_merge(
  repo_dir: String,
  target: PostMergeTarget,
) -> Result(PostMergeReport, String) {
  case target {
    PostMergePr(pr) ->
      case fetch_pr_metadata(repo_dir, pr) {
        Error(err) -> Error(err)
        Ok(meta) ->
          case string.uppercase(meta.state) == "MERGED", meta.merge_commit_sha {
            True, Some(sha) ->
              check_commit_runs(
                repo_dir,
                format_pr_target(pr),
                sha,
                repo_flag_args(pr),
              )
            _, _ ->
              Ok(
                PostMergeReport(
                  target: format_pr_target(pr),
                  commit_sha: meta.merge_commit_sha,
                  status: PostMergeNotMerged,
                  summary: "Pull request is not merged yet (state: "
                    <> meta.state
                    <> ")",
                  failing_run_name: None,
                  failing_run_url: None,
                  error_excerpt: None,
                  runs: [],
                ),
              )
          }
      }
    PostMergeSha(sha) ->
      case resolve_full_commit_sha(repo_dir, sha) {
        Error(err) -> Error(err)
        Ok(full_sha) -> check_commit_runs(repo_dir, sha, full_sha, [])
      }
  }
}

pub fn format_finding_comment(
  finding: Finding,
  snippet: Option(CodeSnippet),
) -> String {
  let loc =
    finding.location.path
    <> ":"
    <> int.to_string(finding.location.start_line)
    <> "-"
    <> int.to_string(finding.location.end_line)
  let header =
    "<!-- buenzli-finding-id: "
    <> sanitize_comment_marker(finding.id)
    <> " -->\n"
    <> "**buenzli ["
    <> string.uppercase(review.severity_label(finding.severity))
    <> " / "
    <> review.facet_label(finding.facet)
    <> "]** "
    <> finding.title
    <> "\n\n- **Location:** `"
    <> loc
    <> "` | **Impact:** "
    <> review.risk_label(finding.impact)
    <> " | **Likelihood:** "
    <> review.risk_label(finding.likelihood)
  let rationale_part = case string.trim(finding.rationale) {
    "" -> None
    text -> Some(text)
  }
  let snippet_part = case snippet {
    None -> None
    Some(s) -> Some(diff.format_snippet(s))
  }
  let suggestion_part = case finding.suggestion {
    None -> None
    Some(code) -> {
      let fence = render.safe_code_fence(code)
      Some("**Suggested Fix:**\n" <> fence <> "\n" <> code <> "\n" <> fence)
    }
  }
  [Some(header), rationale_part, snippet_part, suggestion_part]
  |> list.filter_map(fn(maybe) {
    case maybe {
      Some(t) -> Ok(t)
      None -> Error(Nil)
    }
  })
  |> string.join("\n\n")
}

pub fn decode_pr_metadata(raw: String) -> Result(PrMetadata, String) {
  let merge_commit_decoder = {
    use oid <- decode.optional_field("oid", "", decode.string)
    decode.success(oid)
  }
  let decoder = {
    use number <- decode.field("number", decode.int)
    use title <- decode.optional_field("title", "", decode.string)
    use body <- decode.optional_field("body", "", decode.string)
    use base_ref <- decode.optional_field("baseRefName", "main", decode.string)
    use head_ref <- decode.optional_field("headRefName", "", decode.string)
    use url <- decode.optional_field("url", "", decode.string)
    use state <- decode.optional_field("state", "OPEN", decode.string)
    use merge_commit <- decode.optional_field(
      "mergeCommit",
      None,
      decode.optional(merge_commit_decoder),
    )
    decode.success(#(
      number,
      title,
      body,
      base_ref,
      head_ref,
      url,
      state,
      merge_commit,
    ))
  }
  case json.parse(raw, decoder) {
    Error(err) -> Error("Invalid gh pr view JSON: " <> string.inspect(err))
    Ok(#(number, title, body, base_ref, head_ref, url, state, merge_commit)) ->
      case validate_optional_merge_sha(merge_commit) {
        Error(err) -> Error(err)
        Ok(valid_sha) ->
          Ok(PrMetadata(
            number: number,
            title: title,
            body: body,
            base_ref: base_ref,
            head_ref: head_ref,
            url: url,
            state: state,
            merge_commit_sha: valid_sha,
          ))
      }
  }
}

pub fn decode_workflow_runs(raw: String) -> Result(List(WorkflowRun), String) {
  let run_decoder = {
    use id <- decode.field("databaseId", decode.int)
    use name <- decode.optional_field("name", "workflow", decode.string)
    use status <- decode.optional_field("status", "", decode.string)
    use conclusion <- decode.optional_field(
      "conclusion",
      None,
      decode.optional(decode.string),
    )
    use url <- decode.optional_field("url", "", decode.string)
    decode.success(WorkflowRun(
      id: id,
      name: name,
      status: string.lowercase(string.trim(status)),
      conclusion: conclusion
        |> option.unwrap("")
        |> string.trim
        |> string.lowercase,
      url: url,
    ))
  }
  case json.parse(raw, decode.list(run_decoder)) {
    Error(err) -> Error("Invalid gh run list JSON: " <> string.inspect(err))
    Ok(runs) ->
      case list.all(runs, fn(r) { r.id > 0 }) {
        True -> Ok(runs)
        False ->
          Error(
            "Invalid gh run list JSON: workflow run databaseId must be positive",
          )
      }
  }
}

pub fn classify_post_merge_runs(
  runs: List(WorkflowRun),
) -> #(PostMergeStatus, Option(WorkflowRun), String) {
  case runs {
    [] -> #(
      PostMergeNoRuns,
      None,
      "No GitHub Actions workflow runs found for merge commit",
    )
    _ -> {
      let failing = list.find(runs, is_failing_run)
      case failing {
        Ok(run) -> #(
          PostMergeFailed,
          Some(run),
          "Post-merge check FAILED in workflow '" <> run.name <> "'",
        )
        Error(Nil) ->
          case list.any(runs, is_pending_run) {
            True -> #(
              PostMergePending,
              None,
              "Post-merge checks still running ("
                <> int.to_string(list.length(runs))
                <> " workflow run(s))",
            )
            False -> #(
              PostMergePassed,
              None,
              "Post-merge checks PASSED ("
                <> int.to_string(list.length(runs))
                <> " workflow run(s))",
            )
          }
      }
    }
  }
}

pub fn extract_first_error_excerpt(raw_log: String) -> Option(String) {
  let lines =
    raw_log
    |> string.replace("\r\n", "\n")
    |> string.split("\n")
    |> list.map(string.trim_end)
    |> list.filter(fn(l) { string.trim(l) != "" })
  case lines {
    [] -> None
    _ -> {
      let tail_from_error = drop_until_error_line(lines)
      let chosen = case tail_from_error {
        [] -> list.take(lines, max_excerpt_lines)
        matched -> list.take(matched, max_excerpt_lines)
      }
      let joined =
        chosen
        |> string.join("\n")
        |> truncate_utf8(max_excerpt_bytes)
      case string.trim(joined) {
        "" -> None
        text -> Some(text)
      }
    }
  }
}

pub fn post_merge_status_label(status: PostMergeStatus) -> String {
  case status {
    PostMergePassed -> "passed"
    PostMergePending -> "pending"
    PostMergeFailed -> "failed"
    PostMergeNotMerged -> "not_merged"
    PostMergeNoRuns -> "no_runs"
  }
}

pub fn encode_post_merge_report(report: PostMergeReport) -> json.Json {
  let runs_json =
    json.array(report.runs, fn(r) {
      json.object([
        #("id", json.int(r.id)),
        #("name", json.string(r.name)),
        #("status", json.string(r.status)),
        #("conclusion", json.string(r.conclusion)),
        #("url", json.string(r.url)),
      ])
    })
  json.object([
    #("target", json.string(report.target)),
    #("commit_sha", json.nullable(report.commit_sha, json.string)),
    #("status", json.string(post_merge_status_label(report.status))),
    #("summary", json.string(report.summary)),
    #("failing_run_name", json.nullable(report.failing_run_name, json.string)),
    #("failing_run_url", json.nullable(report.failing_run_url, json.string)),
    #("error_excerpt", json.nullable(report.error_excerpt, json.string)),
    #("runs", runs_json),
  ])
}

pub fn render_post_merge_markdown(report: PostMergeReport) -> String {
  let header =
    "# buenzli Post-Merge Check — "
    <> string.uppercase(post_merge_status_label(report.status))
  let sha_line = case report.commit_sha {
    Some(sha) -> "\n- Commit: `" <> sha <> "`"
    None -> ""
  }
  let fail_line = case report.failing_run_name, report.failing_run_url {
    Some(name), Some(url) if url != "" ->
      "\n- Failing workflow: **" <> name <> "** (" <> url <> ")"
    Some(name), _ -> "\n- Failing workflow: **" <> name <> "**"
    _, _ -> ""
  }
  let excerpt_section = case report.error_excerpt {
    None -> ""
    Some(excerpt) -> {
      let fence = render.safe_code_fence(excerpt)
      "\n\n## First Error Excerpt\n"
      <> fence
      <> "\n"
      <> excerpt
      <> "\n"
      <> fence
    }
  }
  header
  <> "\n- Target: `"
  <> report.target
  <> "`"
  <> sha_line
  <> "\n- Summary: "
  <> report.summary
  <> fail_line
  <> excerpt_section
}

fn fetch_pr_metadata(
  repo_dir: String,
  target: PrTarget,
) -> Result(PrMetadata, String) {
  let args =
    list.append(
      [
        "pr",
        "view",
        int.to_string(pr_number(target)),
        "--json",
        "number,title,body,baseRefName,headRefName,url,state,mergeCommit",
      ],
      repo_flag_args(target),
    )
  case proc.run_stdout("gh", args, repo_dir, gh_timeout_ms, max_gh_meta_bytes) {
    Error(err) -> Error("Failed to run gh pr view: " <> err)
    Ok(res) ->
      case res.exit_code == 0 {
        True -> decode_pr_metadata(res.output)
        False ->
          Error(format_gh_failure("gh pr view", res.exit_code, res.output))
      }
  }
}

fn resolve_full_commit_sha(
  repo_dir: String,
  sha: String,
) -> Result(String, String) {
  case is_valid_commit_sha(sha) {
    False -> Error("Invalid commit SHA")
    True ->
      case string.length(sha) == 40 {
        True -> Ok(string.lowercase(sha))
        False ->
          case
            proc.run_stdout(
              "git",
              ["rev-parse", "--verify", sha <> "^{commit}"],
              repo_dir,
              gh_timeout_ms,
              128,
            )
          {
            Ok(res) if res.exit_code == 0 -> {
              let expanded = string.lowercase(string.trim(res.output))
              case
                string.length(expanded) == 40 && is_valid_commit_sha(expanded)
              {
                True -> Ok(expanded)
                False -> resolve_sha_via_gh_api(repo_dir, sha)
              }
            }
            _ -> resolve_sha_via_gh_api(repo_dir, sha)
          }
      }
  }
}

fn resolve_sha_via_gh_api(
  repo_dir: String,
  sha: String,
) -> Result(String, String) {
  case
    proc.run_stdout(
      "gh",
      ["api", "repos/{owner}/{repo}/commits/" <> sha, "--jq", ".sha"],
      repo_dir,
      gh_timeout_ms,
      256,
    )
  {
    Ok(res) if res.exit_code == 0 -> {
      let expanded = string.lowercase(string.trim(res.output))
      case string.length(expanded) == 40 && is_valid_commit_sha(expanded) {
        True -> Ok(expanded)
        False ->
          Error(
            "Could not expand abbreviated commit SHA '"
            <> sha
            <> "' to a full 40-char SHA",
          )
      }
    }
    _ ->
      Error(
        "Could not expand abbreviated commit SHA '"
        <> sha
        <> "' (pass a full 40-char SHA or run inside the repository)",
      )
  }
}

fn check_commit_runs(
  repo_dir: String,
  target_label: String,
  sha: String,
  repo_args: List(String),
) -> Result(PostMergeReport, String) {
  case is_valid_commit_sha(sha) {
    False -> Error("Invalid merge commit SHA")
    True -> {
      let clean_sha = string.lowercase(string.trim(sha))
      let args =
        list.append(
          [
            "run",
            "list",
            "--commit",
            clean_sha,
            "--limit",
            "10",
            "--json",
            "databaseId,name,status,conclusion,url",
          ],
          repo_args,
        )
      case
        proc.run_stdout("gh", args, repo_dir, gh_timeout_ms, max_gh_meta_bytes)
      {
        Error(err) -> Error("Failed to run gh run list: " <> err)
        Ok(res) ->
          case res.exit_code == 0 {
            False ->
              Error(format_gh_failure("gh run list", res.exit_code, res.output))
            True ->
              case decode_workflow_runs(res.output) {
                Error(err) -> Error(err)
                Ok(runs) -> {
                  let #(status, failing_opt, summary) =
                    classify_post_merge_runs(runs)
                  let #(fail_name, fail_url, excerpt) = case failing_opt {
                    None -> #(None, None, None)
                    Some(run) -> #(
                      Some(run.name),
                      case run.url {
                        "" -> None
                        u -> Some(u)
                      },
                      fetch_first_failed_excerpt(repo_dir, run.id, repo_args),
                    )
                  }
                  Ok(PostMergeReport(
                    target: target_label,
                    commit_sha: Some(clean_sha),
                    status: status,
                    summary: summary,
                    failing_run_name: fail_name,
                    failing_run_url: fail_url,
                    error_excerpt: excerpt,
                    runs: runs,
                  ))
                }
              }
          }
      }
    }
  }
}

fn fetch_first_failed_excerpt(
  repo_dir: String,
  run_id: Int,
  repo_args: List(String),
) -> Option(String) {
  case run_id <= 0 {
    True -> None
    False -> {
      let args =
        list.append(
          ["run", "view", int.to_string(run_id), "--log-failed"],
          repo_args,
        )
      // Use run_prefix so logs exceeding 2 MB still yield a bounded error excerpt instead of dropping all output.
      case
        proc.run_prefix("gh", args, repo_dir, gh_timeout_ms, max_gh_log_bytes)
      {
        Ok(res) if res.exit_code == 0 -> extract_first_error_excerpt(res.output)
        _ -> None
      }
    }
  }
}

fn validate_optional_merge_sha(
  maybe_sha: Option(String),
) -> Result(Option(String), String) {
  case maybe_sha {
    None -> Ok(None)
    Some(raw) -> {
      let clean = string.trim(raw)
      case clean {
        "" -> Ok(None)
        _ ->
          case is_valid_commit_sha(clean) {
            True -> Ok(Some(string.lowercase(clean)))
            False -> Error("Invalid mergeCommit.oid in gh pr view JSON")
          }
      }
    }
  }
}

fn parse_github_pr_url(raw: String) -> Result(PrTarget, String) {
  case uri.parse(raw) {
    Error(Nil) -> Error("Invalid PR reference: " <> raw)
    Ok(parsed) ->
      case
        parsed.scheme,
        parsed.host,
        parsed.port,
        parsed.userinfo,
        parsed.query,
        parsed.fragment
      {
        Some("https"), Some(host), None, None, None, None
        | Some("https"), Some(host), Some(443), None, None, None
        ->
          case string.lowercase(host) == "github.com" {
            False ->
              Error(
                "PR URL must be on https://github.com/<owner>/<repo>/pull/<n>",
              )
            True -> {
              let segments =
                parsed.path
                |> string.split("/")
                |> list.filter(fn(s) { s != "" })
              case segments {
                [owner, repo, "pull", num_str] ->
                  case
                    is_valid_slug(owner) && is_valid_slug(repo),
                    int.parse(num_str)
                  {
                    True, Ok(num) if num > 0 ->
                      Ok(PrUrl(owner: owner, repo: repo, number: num))
                    _, _ -> Error("Invalid GitHub PR URL: " <> raw)
                  }
                _ -> Error("Invalid GitHub PR URL: " <> raw)
              }
            }
          }
        _, _, _, _, _, _ ->
          Error("PR URL must be https://github.com/<owner>/<repo>/pull/<n>")
      }
  }
}

fn is_valid_slug(s: String) -> Bool {
  s != ""
  && s != "."
  && s != ".."
  && !string.starts_with(s, "-")
  && string.to_utf_codepoints(s)
  |> list.all(fn(cp) {
    let code = string.utf_codepoint_to_int(cp)
    { code >= 48 && code <= 57 }
    || { code >= 65 && code <= 90 }
    || { code >= 97 && code <= 122 }
    || code == 45
    || code == 46
    || code == 95
  })
}

fn is_valid_commit_sha(s: String) -> Bool {
  let len = string.length(s)
  len >= 7
  && len <= 40
  && string.to_utf_codepoints(s)
  |> list.all(fn(cp) {
    let code = string.utf_codepoint_to_int(cp)
    { code >= 48 && code <= 57 }
    || { code >= 65 && code <= 70 }
    || { code >= 97 && code <= 102 }
  })
}

fn pr_number(target: PrTarget) -> Int {
  case target {
    PrNumber(n) -> n
    PrUrl(_, _, n) -> n
  }
}

fn repo_flag_args(target: PrTarget) -> List(String) {
  case target {
    PrNumber(_) -> []
    PrUrl(owner, repo, _) -> ["--repo", owner <> "/" <> repo]
  }
}

fn is_failing_run(run: WorkflowRun) -> Bool {
  case run.conclusion {
    "failure"
    | "timed_out"
    | "cancelled"
    | "action_required"
    | "startup_failure" -> True
    _ -> False
  }
}

fn is_pending_run(run: WorkflowRun) -> Bool {
  case run.status {
    "completed" -> False
    _ -> True
  }
}

fn drop_until_error_line(lines: List(String)) -> List(String) {
  case lines {
    [] -> []
    [line, ..rest] -> {
      let lower = string.lowercase(line)
      case
        string.contains(lower, "##[error]")
        || string.contains(lower, "error:")
        || string.contains(lower, "error[")
        || string.contains(lower, "panic")
        || string.contains(lower, "failed")
      {
        True -> lines
        False -> drop_until_error_line(rest)
      }
    }
  }
}

/// Strictly filters HTML comment marker IDs to `[A-Za-z0-9._:/-]` and collapses
/// consecutive `-` runs into a single `-` so `-->` / `--!>` can never be formed.
pub fn sanitize_comment_marker(id: String) -> String {
  id
  |> string.to_utf_codepoints
  |> sanitize_marker_loop(False, [])
  |> list.reverse
  |> string.concat
}

fn sanitize_marker_loop(
  cps: List(UtfCodepoint),
  prev_dash: Bool,
  acc: List(String),
) -> List(String) {
  case cps {
    [] -> acc
    [cp, ..rest] -> {
      let code = string.utf_codepoint_to_int(cp)
      let allowed =
        { code >= 48 && code <= 57 }
        || { code >= 65 && code <= 90 }
        || { code >= 97 && code <= 122 }
        || code == 45
        || code == 46
        || code == 47
        || code == 58
        || code == 95
      case allowed, code == 45, prev_dash {
        False, _, _ -> sanitize_marker_loop(rest, prev_dash, acc)
        True, True, True -> sanitize_marker_loop(rest, True, acc)
        True, True, False -> sanitize_marker_loop(rest, True, ["-", ..acc])
        True, False, _ ->
          sanitize_marker_loop(rest, False, [
            string.from_utf_codepoints([cp]),
            ..acc
          ])
      }
    }
  }
}

fn format_gh_failure(cmd: String, exit_code: Int, output: String) -> String {
  let detail = truncate_error(output)
  let prefix = cmd <> " failed (exit " <> int.to_string(exit_code) <> ")"
  case detail {
    "" -> prefix
    text -> prefix <> ": " <> text
  }
}

fn truncate_error(text: String) -> String {
  let clipped = string.slice(string.trim(text), 0, 241)
  case string.length(clipped) > 240 {
    True -> string.slice(clipped, 0, 240) <> "..."
    False -> clipped
  }
}

fn truncate_utf8(text: String, max_bytes: Int) -> String {
  case max_bytes <= 0 {
    True -> ""
    False -> {
      let size = text |> bit_array.from_string |> bit_array.byte_size
      case size <= max_bytes {
        True -> text
        False ->
          take_within_bytes(text, max_bytes, 0, [])
          |> list.reverse
          |> string.concat
      }
    }
  }
}

fn take_within_bytes(
  rest: String,
  max_bytes: Int,
  used: Int,
  acc: List(String),
) -> List(String) {
  case string.pop_grapheme(rest) {
    Error(Nil) -> acc
    Ok(#(g, tail)) -> {
      let size = g |> bit_array.from_string |> bit_array.byte_size
      case used + size <= max_bytes {
        True -> take_within_bytes(tail, max_bytes, used + size, [g, ..acc])
        False -> acc
      }
    }
  }
}
