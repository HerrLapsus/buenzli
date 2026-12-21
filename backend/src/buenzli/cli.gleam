import buenzli/codec
import buenzli/config
import buenzli/diff
import buenzli/git
import buenzli/github.{type PostMergeTarget, type PrTarget}
import buenzli/orchestrator.{OrchestratorConfig}
import buenzli/prompt.{PromptInput}
import buenzli/render
import buenzli/review.{
  type BarVerdict, type Facet, type QualityBar, Blocked, Ready,
}
import buenzli/runner.{type RunnerSpec, ClaudeCli}
import buenzli/server
import gleam/int
import gleam/io
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/set
import gleam/string

pub type ReviewOptions {
  ReviewOptions(
    repo_dir: String,
    base_ref: String,
    pr_target: Option(PrTarget),
    committed_only: Bool,
    facets: Option(List(Facet)),
    runners: List(RunnerSpec),
    hints: List(String),
    bar: Option(QualityBar),
    settle_file: Option(String),
    diff_budget_bytes: Int,
    context_budget_bytes: Int,
    concurrency: Int,
    timeout_ms: Int,
    json_output: Bool,
    require_ready: Bool,
    dry_run: Bool,
  )
}

pub type ServeOptions {
  ServeOptions(repo_dir: String, port: Int)
}

pub type PostMergeOptions {
  PostMergeOptions(
    repo_dir: String,
    target: PostMergeTarget,
    json_output: Bool,
    require_pass: Bool,
  )
}

pub type CommentOptions {
  CommentOptions(
    repo_dir: String,
    pr_target: PrTarget,
    body: String,
    confirmed: Bool,
  )
}

pub type Command {
  Help
  Version
  Review(ReviewOptions)
  Serve(ServeOptions)
  PostMerge(PostMergeOptions)
  Comment(CommentOptions)
}

pub const app_version = "0.1.0"

pub const default_port = 4800

const max_settle_file_bytes = 524_288

pub fn default_serve_options() -> ServeOptions {
  ServeOptions(repo_dir: ".", port: default_port)
}

pub fn default_review_options() -> ReviewOptions {
  ReviewOptions(
    repo_dir: ".",
    base_ref: "main",
    pr_target: None,
    committed_only: False,
    facets: None,
    runners: [ClaudeCli(None)],
    hints: [],
    bar: None,
    settle_file: None,
    diff_budget_bytes: 18_000,
    context_budget_bytes: 6000,
    concurrency: 4,
    timeout_ms: 120_000,
    json_output: False,
    require_ready: False,
    dry_run: False,
  )
}

pub fn parse_args(args: List(String)) -> Result(Command, String) {
  case args {
    [] | ["help"] | ["--help"] | ["-h"] -> Ok(Help)
    ["version"] | ["--version"] | ["-V"] -> Ok(Version)
    ["review", ..rest] ->
      case list.any(rest, fn(a) { a == "--help" || a == "-h" }) {
        True -> Ok(Help)
        False ->
          case parse_review_flags(rest, default_review_options()) {
            Ok(opts) ->
              Ok(Review(ReviewOptions(..opts, hints: list.reverse(opts.hints))))
            Error(err) -> Error(err)
          }
      }
    ["serve", ..rest] ->
      case list.any(rest, fn(a) { a == "--help" || a == "-h" }) {
        True -> Ok(Help)
        False ->
          case parse_serve_flags(rest, default_serve_options()) {
            Ok(opts) -> Ok(Serve(opts))
            Error(err) -> Error(err)
          }
      }
    ["post-merge", ..rest] ->
      case rest == [] || list.any(rest, fn(a) { a == "--help" || a == "-h" }) {
        True -> Ok(Help)
        False -> parse_post_merge_flags(rest)
      }
    ["comment", ..rest] ->
      case rest == [] {
        True -> Ok(Help)
        False -> parse_comment_flags(rest)
      }
    [other, ..] ->
      Error("Unknown command '" <> other <> "'. Run `buenzli help` for usage.")
  }
}

pub fn exit_code_for(
  require_ready: Bool,
  verdict: BarVerdict,
  failure_count: Int,
) -> Int {
  case require_ready, verdict, failure_count > 0 {
    True, Blocked(_), _ -> 3
    True, Ready, True -> 2
    _, _, _ -> 0
  }
}

pub fn post_merge_exit_code(
  require_pass: Bool,
  status: github.PostMergeStatus,
) -> Int {
  case require_pass, status {
    False, _ -> 0
    True, github.PostMergePassed -> 0
    True, github.PostMergeFailed -> 3
    True, _ -> 2
  }
}

pub fn help_text() -> String {
  "buenzli "
  <> app_version
  <> " — Lean, cross-platform, agent-first code review CLI\n\n"
  <> "Usage:\n"
  <> "  buenzli review [options]\n"
  <> "  buenzli serve [--repo <dir>] [--port <port>]\n"
  <> "  buenzli post-merge <pr-number|pr-url|sha> [--repo <dir>] [--json] [--require-pass]\n"
  <> "  buenzli comment --pr <number|url> --body <text> --confirm [--repo <dir>]\n"
  <> "  buenzli help\n"
  <> "  buenzli version\n\n"
  <> "Serve options (loopback HTTP + SSE API for Desktop GUI & TUI):\n"
  <> "  --repo <dir>             Repository path (default: .)\n"
  <> "  --port <port>            Loopback TCP port 1-65535 (default: 4800)\n\n"
  <> "Review options (default diffs tracked/staged working-tree changes from merge-base):\n"
  <> "  --repo <dir>             Repository path (default: .)\n"
  <> "  --base <ref>             Git base ref to diff against (default: main)\n"
  <> "  --pr <number|url>        Review a GitHub PR via official `gh` CLI (read-only)\n"
  <> "  --committed              Diff base...HEAD only (ignore working tree)\n"
  <> "  --facets <csv>           Comma-separated facets (security,performance,sloppiness,architecture,correctness,contracts,tests,holistic)\n"
  <> "  --runners <csv>          Comma-separated runners (claude[:model], codex[:model], gemini-cli[:model], anthropic[:model], openai[:model], openai-compat:<model>, gemini[:model])\n"
  <> "  --hint <text>            Extra focus question for reviewers (repeatable)\n"
  <> "  --bar <level>            Quality bar: lenient | standard | strict\n"
  <> "  --settle <file>          JSON file of previously settled finding IDs\n"
  <> "  --diff-budget <bytes>    Max UTF-8 bytes of diff excerpt per facet (default: 18000)\n"
  <> "  --context-budget <bytes> Max UTF-8 bytes of repo context docs (default: 6000)\n"
  <> "  --concurrency <n>        Max parallel BEAM facet workers (default: 4)\n"
  <> "  --timeout <ms>           Per-facet timeout in milliseconds (default: 120000)\n"
  <> "  --json                   Emit structured JSON instead of Markdown\n"
  <> "  --require-ready          Exit 3 if blocked by quality bar, or 2 if any runner/facet fails\n"
  <> "  --dry-run                Parse diff/config and print review plan without calling runners\n\n"
  <> "Post-merge options (basic CI status check after merge via `gh` CLI):\n"
  <> "  --repo <dir>             Repository path (default: .)\n"
  <> "  --json                   Emit structured JSON report\n"
  <> "  --require-pass           Exit 3 on failed CI, 2 on pending/no-runs/not-merged, 0 on pass\n\n"
  <> "Comment options (explicitly publish a PR comment via `gh` CLI):\n"
  <> "  --pr <number|url>        Target GitHub PR number or URL (required)\n"
  <> "  --body <text>            Comment markdown body (required)\n"
  <> "  --confirm                Explicit confirmation required to publish\n"
  <> "  --repo <dir>             Repository path (default: .)"
}

pub fn run(args: List(String)) -> Int {
  case parse_args(args) {
    Error(err) -> {
      io.println_error("buenzli: " <> err)
      1
    }
    Ok(Help) -> {
      io.println(help_text())
      0
    }
    Ok(Version) -> {
      io.println("buenzli " <> app_version)
      0
    }
    Ok(Review(opts)) -> execute_review(opts)
    Ok(Serve(opts)) ->
      server.serve_forever(opts.repo_dir, opts.port, app_version)
    Ok(PostMerge(opts)) -> execute_post_merge(opts)
    Ok(Comment(opts)) -> execute_comment(opts)
  }
}

fn execute_post_merge(opts: PostMergeOptions) -> Int {
  case github.check_post_merge(opts.repo_dir, opts.target) {
    Error(err) -> {
      io.println_error("buenzli: " <> err)
      1
    }
    Ok(report) -> {
      let rendered = case opts.json_output {
        True -> report |> github.encode_post_merge_report |> json.to_string
        False -> github.render_post_merge_markdown(report)
      }
      io.println(rendered)
      post_merge_exit_code(opts.require_pass, report.status)
    }
  }
}

fn execute_comment(opts: CommentOptions) -> Int {
  case opts.confirmed {
    False -> {
      io.println_error(
        "buenzli: refusing to post PR comment without explicit --confirm flag",
      )
      1
    }
    True ->
      case github.post_pr_comment(opts.repo_dir, opts.pr_target, opts.body) {
        Error(err) -> {
          io.println_error("buenzli: " <> err)
          1
        }
        Ok(url) -> {
          io.println(url)
          0
        }
      }
  }
}

fn execute_review(opts: ReviewOptions) -> Int {
  case prepare_review(opts) {
    Error(err) -> {
      io.println_error("buenzli: " <> err)
      1
    }
    Ok(#(repo_cfg, files, settled_ids, pr_title, pr_body, display_base)) -> {
      let active_facets = option.unwrap(opts.facets, repo_cfg.facets)
      let active_bar = option.unwrap(opts.bar, repo_cfg.bar)
      let all_hints = list.append(repo_cfg.hints, opts.hints)

      case opts.dry_run {
        True -> {
          let context_docs = git.load_context_docs(opts.repo_dir)
          let runner_labels = list.map(opts.runners, runner.format_spec)
          let ctx_paths = list.map(context_docs, fn(d) { d.path })
          io.println(render.render_dry_run(
            display_base,
            active_bar,
            files,
            active_facets,
            runner_labels,
            ctx_paths,
          ))
          0
        }
        False ->
          case files {
            [] -> {
              let empty_result =
                orchestrator.RunResult(
                  findings: [],
                  hint_answers: [],
                  takeaways: [],
                  summaries: [],
                  failures: [],
                )
              let rendered = case opts.json_output {
                True ->
                  codec.encode_review_json(
                    [],
                    Ready,
                    active_bar,
                    [],
                    [],
                    [],
                    [],
                  )
                False ->
                  render.render_markdown(empty_result, Ready, active_bar, [])
              }
              io.println(rendered)
              0
            }
            _ -> {
              let context_docs = git.load_context_docs(opts.repo_dir)
              run_live_review(
                opts,
                repo_cfg,
                files,
                context_docs,
                settled_ids,
                active_facets,
                active_bar,
                all_hints,
                pr_title,
                pr_body,
              )
            }
          }
      }
    }
  }
}

fn run_live_review(
  opts: ReviewOptions,
  repo_cfg: config.Config,
  files: List(diff.FileDiff),
  context_docs: List(prompt.ContextDoc),
  settled_ids: List(String),
  active_facets: List(Facet),
  active_bar: QualityBar,
  all_hints: List(String),
  pr_title: Option(String),
  pr_body: Option(String),
) -> Int {
  let orch_cfg =
    OrchestratorConfig(
      facets: active_facets,
      runners: opts.runners,
      max_concurrency: opts.concurrency,
      timeout_ms: opts.timeout_ms,
    )
  let inner_timeout = case opts.timeout_ms > 1500 {
    True -> opts.timeout_ms - 500
    False -> opts.timeout_ms
  }
  let raw_result =
    orchestrator.run(
      orch_cfg,
      fn(facet) {
        prompt.build(PromptInput(
          facet: facet,
          diff_files: files,
          context_docs: context_docs,
          focus_paths: repo_cfg.focus,
          published_paths: repo_cfg.published,
          hints: all_hints,
          settled_ids: settled_ids,
          pr_title: pr_title,
          pr_body: pr_body,
          diff_budget_bytes: opts.diff_budget_bytes,
          context_budget_bytes: opts.context_budget_bytes,
        ))
      },
      fn(spec, facet, prompt_text) {
        runner.execute(spec, facet, prompt_text, opts.repo_dir, inner_timeout)
      },
    )
  let findings =
    review.apply_settled(raw_result.findings, set.from_list(settled_ids))
  let final_result = orchestrator.RunResult(..raw_result, findings: findings)
  let verdict = review.evaluate_bar(findings, active_bar)

  let rendered = case opts.json_output {
    True -> {
      let snippets = render.collect_snippets(findings, files, 3)
      list.each(final_result.failures, fn(entry) {
        let #(src, reason) = entry
        io.println_error(
          "buenzli: facet failed ("
          <> review.facet_label(src.facet)
          <> "/"
          <> src.model
          <> "): "
          <> reason,
        )
      })
      codec.encode_review_json(
        findings,
        verdict,
        active_bar,
        snippets,
        final_result.hint_answers,
        final_result.takeaways,
        final_result.failures,
      )
    }
    False -> render.render_markdown(final_result, verdict, active_bar, files)
  }
  io.println(rendered)

  exit_code_for(opts.require_ready, verdict, list.length(final_result.failures))
}

fn prepare_review(
  opts: ReviewOptions,
) -> Result(
  #(
    config.Config,
    List(diff.FileDiff),
    List(String),
    Option(String),
    Option(String),
    String,
  ),
  String,
) {
  case git.load_repo_config(opts.repo_dir) {
    Error(err) -> Error(err)
    Ok(repo_cfg) -> {
      let diff_and_meta = case opts.pr_target {
        Some(pr) ->
          case github.load_pr(opts.repo_dir, pr) {
            Error(err) -> Error(err)
            Ok(pr_ctx) ->
              Ok(#(
                pr_ctx.raw_diff,
                Some(pr_ctx.meta.title),
                Some(pr_ctx.meta.body),
                "PR " <> github.format_pr_target(pr),
              ))
          }
        None ->
          case
            git.load_diff(opts.repo_dir, opts.base_ref, opts.committed_only)
          {
            Error(err) -> Error(err)
            Ok(raw_diff) -> Ok(#(raw_diff, None, None, opts.base_ref))
          }
      }
      case diff_and_meta {
        Error(err) -> Error(err)
        Ok(#(raw_diff, pr_title, pr_body, display_base)) ->
          case load_settled(opts.settle_file) {
            Error(err) -> Error(err)
            Ok(settled_ids) -> {
              let files =
                raw_diff
                |> diff.parse
                |> config.filter_files(repo_cfg)
              Ok(#(
                repo_cfg,
                files,
                settled_ids,
                pr_title,
                pr_body,
                display_base,
              ))
            }
          }
      }
    }
  }
}

fn load_settled(path_opt: Option(String)) -> Result(List(String), String) {
  case path_opt {
    None -> Ok([])
    Some(path) ->
      case git.read_bounded_regular_file(path, max_settle_file_bytes) {
        Ok(raw) -> codec.decode_settled_ids(raw)
        Error(err) -> Error(err)
      }
  }
}

fn parse_review_flags(
  args: List(String),
  opts: ReviewOptions,
) -> Result(ReviewOptions, String) {
  case args {
    [] -> Ok(opts)
    ["--committed", ..rest] ->
      parse_review_flags(rest, ReviewOptions(..opts, committed_only: True))
    ["--json", ..rest] ->
      parse_review_flags(rest, ReviewOptions(..opts, json_output: True))
    ["--require-ready", ..rest] ->
      parse_review_flags(rest, ReviewOptions(..opts, require_ready: True))
    ["--dry-run", ..rest] ->
      parse_review_flags(rest, ReviewOptions(..opts, dry_run: True))
    ["--repo", val, ..rest] ->
      parse_review_flags(rest, ReviewOptions(..opts, repo_dir: val))
    ["--base", val, ..rest] ->
      case git.validate_git_ref(val) {
        Ok(clean) ->
          parse_review_flags(rest, ReviewOptions(..opts, base_ref: clean))
        Error(err) -> Error(err)
      }
    ["--pr", val, ..rest] ->
      case github.parse_pr_ref(val) {
        Ok(pr) ->
          parse_review_flags(rest, ReviewOptions(..opts, pr_target: Some(pr)))
        Error(err) -> Error(err)
      }
    ["--hint", val, ..rest] ->
      parse_review_flags(
        rest,
        ReviewOptions(..opts, hints: [val, ..opts.hints]),
      )
    ["--settle", val, ..rest] ->
      parse_review_flags(rest, ReviewOptions(..opts, settle_file: Some(val)))
    ["--bar", val, ..rest] ->
      case review.parse_bar(val) {
        Ok(bar) ->
          parse_review_flags(rest, ReviewOptions(..opts, bar: Some(bar)))
        Error(Nil) -> Error("Invalid --bar value: " <> val)
      }
    ["--facets", val, ..rest] ->
      case parse_facets_csv(val) {
        Ok(facets) ->
          parse_review_flags(rest, ReviewOptions(..opts, facets: Some(facets)))
        Error(err) -> Error(err)
      }
    ["--runners", val, ..rest] ->
      case parse_runners_csv(val) {
        Ok(runners) ->
          parse_review_flags(rest, ReviewOptions(..opts, runners: runners))
        Error(err) -> Error(err)
      }
    ["--diff-budget", val, ..rest] ->
      case parse_positive_int("--diff-budget", val) {
        Ok(n) ->
          parse_review_flags(rest, ReviewOptions(..opts, diff_budget_bytes: n))
        Error(err) -> Error(err)
      }
    ["--context-budget", val, ..rest] ->
      case parse_positive_int("--context-budget", val) {
        Ok(n) ->
          parse_review_flags(
            rest,
            ReviewOptions(..opts, context_budget_bytes: n),
          )
        Error(err) -> Error(err)
      }
    ["--concurrency", val, ..rest] ->
      case parse_positive_int("--concurrency", val) {
        Ok(n) -> parse_review_flags(rest, ReviewOptions(..opts, concurrency: n))
        Error(err) -> Error(err)
      }
    ["--timeout", val, ..rest] ->
      case parse_positive_int("--timeout", val) {
        Ok(n) -> parse_review_flags(rest, ReviewOptions(..opts, timeout_ms: n))
        Error(err) -> Error(err)
      }
    [flag] ->
      case
        list.contains(
          [
            "--repo",
            "--base",
            "--pr",
            "--hint",
            "--settle",
            "--bar",
            "--facets",
            "--runners",
            "--diff-budget",
            "--context-budget",
            "--concurrency",
            "--timeout",
          ],
          flag,
        )
      {
        True -> Error("Missing value for " <> flag)
        False -> Error("Unknown option: " <> flag)
      }
    [unknown, ..] -> Error("Unknown option: " <> unknown)
  }
}

fn parse_facets_csv(csv: String) -> Result(List(Facet), String) {
  let parts =
    csv
    |> string.split(",")
    |> list.map(string.trim)
    |> list.filter(fn(s) { s != "" })
  case parts {
    [] -> Error("--facets must specify at least one facet")
    _ ->
      case
        list.try_map(parts, fn(part) {
          case review.parse_facet(part) {
            Ok(f) -> Ok(f)
            Error(Nil) -> Error("Invalid facet in --facets: " <> part)
          }
        })
      {
        Ok(facets) -> Ok(list.unique(facets))
        Error(err) -> Error(err)
      }
  }
}

fn parse_runners_csv(csv: String) -> Result(List(RunnerSpec), String) {
  let parts =
    csv
    |> string.split(",")
    |> list.map(string.trim)
    |> list.filter(fn(s) { s != "" })
  case parts {
    [] -> Error("--runners must specify at least one runner")
    _ ->
      case list.try_map(parts, runner.parse_spec) {
        Ok(runners) -> Ok(list.unique(runners))
        Error(err) -> Error(err)
      }
  }
}

fn parse_post_merge_flags(args: List(String)) -> Result(Command, String) {
  parse_post_merge_loop(args, ".", None, False, False)
}

fn parse_post_merge_loop(
  args: List(String),
  repo_dir: String,
  target: Option(PostMergeTarget),
  json_output: Bool,
  require_pass: Bool,
) -> Result(Command, String) {
  case args {
    [] ->
      case target {
        Some(t) ->
          Ok(
            PostMerge(PostMergeOptions(
              repo_dir: repo_dir,
              target: t,
              json_output: json_output,
              require_pass: require_pass,
            )),
          )
        None ->
          Error(
            "Missing post-merge target (expected PR number, PR URL, or commit SHA)",
          )
      }
    ["--json", ..rest] ->
      parse_post_merge_loop(rest, repo_dir, target, True, require_pass)
    ["--require-pass", ..rest] ->
      parse_post_merge_loop(rest, repo_dir, target, json_output, True)
    ["--repo", val, ..rest] ->
      parse_post_merge_loop(rest, val, target, json_output, require_pass)
    ["--repo"] -> Error("Missing value for --repo")
    [arg, ..rest] ->
      case string.starts_with(arg, "-") {
        True -> Error("Unknown post-merge option: " <> arg)
        False ->
          case target {
            Some(_) -> Error("Unexpected extra positional argument: " <> arg)
            None ->
              case github.parse_post_merge_target(arg) {
                Ok(parsed) ->
                  parse_post_merge_loop(
                    rest,
                    repo_dir,
                    Some(parsed),
                    json_output,
                    require_pass,
                  )
                Error(err) -> Error(err)
              }
          }
      }
  }
}

fn parse_comment_flags(args: List(String)) -> Result(Command, String) {
  parse_comment_loop(args, ".", None, None, False)
}

fn parse_comment_loop(
  args: List(String),
  repo_dir: String,
  pr: Option(PrTarget),
  body: Option(String),
  confirmed: Bool,
) -> Result(Command, String) {
  case args {
    [] ->
      case pr, body {
        None, _ -> Error("comment requires --pr <number|url>")
        _, None -> Error("comment requires --body <text>")
        Some(pr_t), Some(text) ->
          case string.trim(text) == "" {
            True -> Error("comment --body cannot be empty")
            False ->
              Ok(
                Comment(CommentOptions(
                  repo_dir: repo_dir,
                  pr_target: pr_t,
                  body: text,
                  confirmed: confirmed,
                )),
              )
          }
      }
    ["--help", ..] | ["-h", ..] -> Ok(Help)
    ["--confirm", ..rest] -> parse_comment_loop(rest, repo_dir, pr, body, True)
    ["--repo", val, ..rest] ->
      parse_comment_loop(rest, val, pr, body, confirmed)
    ["--pr", val, ..rest] ->
      case github.parse_pr_ref(val) {
        Ok(parsed) ->
          parse_comment_loop(rest, repo_dir, Some(parsed), body, confirmed)
        Error(err) -> Error(err)
      }
    ["--body", val, ..rest] ->
      parse_comment_loop(rest, repo_dir, pr, Some(val), confirmed)
    ["--repo"] -> Error("Missing value for --repo")
    ["--pr"] -> Error("Missing value for --pr")
    ["--body"] -> Error("Missing value for --body")
    [unknown, ..] -> Error("Unknown comment option: " <> unknown)
  }
}

fn parse_serve_flags(
  args: List(String),
  opts: ServeOptions,
) -> Result(ServeOptions, String) {
  case args {
    [] -> Ok(opts)
    ["--repo", val, ..rest] ->
      parse_serve_flags(rest, ServeOptions(..opts, repo_dir: val))
    ["--port", val, ..rest] ->
      case int.parse(string.trim(val)) {
        Ok(p) if p >= 1 && p <= 65_535 ->
          parse_serve_flags(rest, ServeOptions(..opts, port: p))
        _ ->
          Error("--port must be an integer between 1 and 65535, got: " <> val)
      }
    ["--repo"] -> Error("Missing value for --repo")
    ["--port"] -> Error("Missing value for --port")
    [unknown, ..] -> Error("Unknown serve option: " <> unknown)
  }
}

fn parse_positive_int(flag: String, raw: String) -> Result(Int, String) {
  case int.parse(string.trim(raw)) {
    Ok(n) if n > 0 -> Ok(n)
    _ -> Error(flag <> " must be a positive integer, got: " <> raw)
  }
}
