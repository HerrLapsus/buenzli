import buenzli/codec.{type HintAnswer}
import buenzli/diff.{type CodeSnippet, type FileDiff}
import buenzli/orchestrator.{type RunResult}
import buenzli/review.{
  type BarVerdict, type Finding, type FindingStatus, type QualityBar,
  type RunnerSource, Accepted, Blocked, Cli, Dismissed, Fixed, HttpApi, Open,
  Ready,
}
import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string

pub fn index_snippets(
  findings: List(Finding),
  files: List(FileDiff),
  context_lines: Int,
) -> Dict(String, CodeSnippet) {
  let file_index = index_files(files)
  list.fold(findings, dict.new(), fn(acc, f) {
    case extract_from_index(file_index, f.location, context_lines) {
      Some(snippet) -> dict.insert(acc, f.id, snippet)
      None -> acc
    }
  })
}

pub fn collect_snippets(
  findings: List(Finding),
  files: List(FileDiff),
  context_lines: Int,
) -> List(CodeSnippet) {
  let file_index = index_files(files)
  findings
  |> list.filter_map(fn(f) {
    case extract_from_index(file_index, f.location, context_lines) {
      Some(snippet) -> Ok(snippet)
      None -> Error(Nil)
    }
  })
  |> list.unique
}

pub fn render_markdown(
  result: RunResult,
  verdict: BarVerdict,
  bar: QualityBar,
  files: List(FileDiff),
) -> String {
  let file_index = index_files(files)
  let verdict_header = case verdict, result.failures {
    Blocked(reasons), _ ->
      "# buenzli Review — BLOCKED (bar: "
      <> review.bar_label(bar)
      <> ", "
      <> int.to_string(list.length(reasons))
      <> " blocking)"
    Ready, [_, ..] ->
      "# buenzli Review — INCOMPLETE (bar: "
      <> review.bar_label(bar)
      <> ", "
      <> int.to_string(list.length(result.failures))
      <> " facet failures)"
    Ready, [] ->
      "# buenzli Review — READY (bar: " <> review.bar_label(bar) <> ")"
  }

  let sections =
    [
      Some(verdict_header),
      render_summaries(result.summaries),
      Some(render_findings(result.findings, file_index)),
      render_hint_answers(result.hint_answers),
      render_takeaways(result.takeaways),
      render_failures(result.failures),
    ]
    |> list.filter_map(fn(maybe) {
      case maybe {
        Some(text) -> Ok(text)
        None -> Error(Nil)
      }
    })

  string.join(sections, "\n\n")
}

pub fn render_dry_run(
  base_ref: String,
  bar: QualityBar,
  files: List(FileDiff),
  facets: List(review.Facet),
  runner_labels: List(String),
  context_paths: List(String),
) -> String {
  let file_lines = case files {
    [] -> "  (no reviewable files after filtering)"
    _ ->
      files
      |> list.map(fn(f) {
        "  - "
        <> f.path
        <> " ("
        <> int.to_string(list.length(f.hunks))
        <> " hunks)"
      })
      |> string.join("\n")
  }
  let facet_list =
    facets
    |> list.map(review.facet_label)
    |> string.join(", ")
  let runners_text = string.join(runner_labels, ", ")
  let ctx_text = case context_paths {
    [] -> "(none)"
    _ -> string.join(context_paths, ", ")
  }

  "# buenzli Review — Dry Run\n"
  <> "- Base ref: `"
  <> base_ref
  <> "`\n"
  <> "- Quality bar: `"
  <> review.bar_label(bar)
  <> "`\n"
  <> "- Facets ("
  <> int.to_string(list.length(facets))
  <> "): "
  <> facet_list
  <> "\n"
  <> "- Runners ("
  <> int.to_string(list.length(runner_labels))
  <> "): "
  <> runners_text
  <> "\n"
  <> "- Context docs: "
  <> ctx_text
  <> "\n"
  <> "- Reviewable files ("
  <> int.to_string(list.length(files))
  <> "):\n"
  <> file_lines
}

fn index_files(files: List(FileDiff)) -> Dict(String, FileDiff) {
  list.fold(files, dict.new(), fn(acc, file) {
    dict.insert(acc, normalize_key(file.path), file)
  })
}

fn extract_from_index(
  index: Dict(String, FileDiff),
  location: review.CodeLocation,
  context_lines: Int,
) -> Option(CodeSnippet) {
  case dict.get(index, normalize_key(location.path)) {
    Ok(file) -> diff.extract_snippet([file], location, context_lines)
    Error(Nil) -> None
  }
}

fn normalize_key(path: String) -> String {
  let loc = review.normalize_location(path, 1, 1)
  loc.path
}

fn render_summaries(
  summaries: List(#(RunnerSource, String)),
) -> Option(String) {
  case summaries {
    [] -> None
    _ -> {
      let rows =
        summaries
        |> list.map(fn(entry) {
          let #(source, text) = entry
          "- **" <> format_source(source) <> ":** " <> text
        })
        |> string.join("\n")
      Some("## Facet Summaries\n" <> rows)
    }
  }
}

fn render_findings(
  findings: List(Finding),
  file_index: Dict(String, FileDiff),
) -> String {
  case findings {
    [] -> "## Findings\nNo findings reported."
    _ -> {
      let cards =
        findings
        |> list.map(fn(finding) { render_finding_card(finding, file_index) })
        |> string.join("\n\n---\n\n")
      "## Findings ("
      <> int.to_string(list.length(findings))
      <> ")\n\n"
      <> cards
    }
  }
}

fn render_finding_card(
  finding: Finding,
  file_index: Dict(String, FileDiff),
) -> String {
  let sources_text =
    finding.sources
    |> list.map(format_source)
    |> string.join(", ")
  let loc_str =
    finding.location.path
    <> ":"
    <> int.to_string(finding.location.start_line)
    <> "-"
    <> int.to_string(finding.location.end_line)
  let status_tag = format_status_tag(finding.status)
  let header =
    "### ["
    <> string.uppercase(review.severity_label(finding.severity))
    <> " / "
    <> review.facet_label(finding.facet)
    <> "]"
    <> status_tag
    <> " "
    <> finding.title
  let meta =
    "- **Location:** `"
    <> loc_str
    <> "` | **Impact:** "
    <> review.risk_label(finding.impact)
    <> " | **Likelihood:** "
    <> review.risk_label(finding.likelihood)
    <> " | **Sources:** "
    <> sources_text
    <> "\n- **ID:** `"
    <> finding.id
    <> "`"
  let rationale = case finding.rationale {
    "" -> None
    text -> Some(text)
  }
  let snippet = case extract_from_index(file_index, finding.location, 3) {
    Some(s) -> Some(diff.format_snippet(s))
    None -> None
  }
  let suggestion = case finding.suggestion {
    Some(code) -> {
      let fence = safe_code_fence(code)
      Some("**Suggested Fix:**\n" <> fence <> "\n" <> code <> "\n" <> fence)
    }
    None -> None
  }

  [Some(header), Some(meta), rationale, snippet, suggestion]
  |> list.filter_map(fn(maybe) {
    case maybe {
      Some(text) -> Ok(text)
      None -> Error(Nil)
    }
  })
  |> string.join("\n\n")
}

fn format_status_tag(status: FindingStatus) -> String {
  case status {
    Open -> ""
    Accepted -> " [ACCEPTED]"
    Dismissed -> " [SETTLED/DISMISSED]"
    Fixed -> " [FIXED]"
  }
}

pub fn safe_code_fence(code: String) -> String {
  let max_ticks = max_backtick_run(code, 0, 0)
  string.repeat("`", int.max(3, max_ticks + 1))
}

fn max_backtick_run(rest: String, current: Int, best: Int) -> Int {
  case string.pop_grapheme(rest) {
    Error(Nil) -> int.max(current, best)
    Ok(#("`", tail)) -> max_backtick_run(tail, current + 1, best)
    Ok(#(_, tail)) -> max_backtick_run(tail, 0, int.max(current, best))
  }
}

fn render_hint_answers(answers: List(HintAnswer)) -> Option(String) {
  case answers {
    [] -> None
    _ -> {
      let rows =
        answers
        |> list.map(fn(item) { "- **" <> item.hint <> "**: " <> item.answer })
        |> string.join("\n")
      Some("## Reviewer Hint Answers\n" <> rows)
    }
  }
}

fn render_takeaways(takeaways: List(String)) -> Option(String) {
  case takeaways {
    [] -> None
    _ -> {
      let rows =
        takeaways
        |> list.map(fn(t) { "- " <> t })
        |> string.join("\n")
      Some("## Worth Remembering\n" <> rows)
    }
  }
}

fn render_failures(failures: List(#(RunnerSource, String))) -> Option(String) {
  case failures {
    [] -> None
    _ -> {
      let rows =
        failures
        |> list.map(fn(entry) {
          let #(source, reason) = entry
          "- **" <> format_source(source) <> ":** " <> reason
        })
        |> string.join("\n")
      Some("## Runner / Facet Failures\n" <> rows)
    }
  }
}

fn format_source(source: RunnerSource) -> String {
  let runner_name = case source.kind {
    Cli(name) -> name
    HttpApi(provider) -> provider
  }
  runner_name
  <> "/"
  <> source.model
  <> " ("
  <> review.facet_label(source.facet)
  <> ")"
}
