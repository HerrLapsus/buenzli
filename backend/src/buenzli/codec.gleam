import buenzli/diff.{type CodeSnippet, type DiffLine, Added, Context, Removed}
import buenzli/review.{
  type BarVerdict, type Finding, type FindingStatus, type QualityBar,
  type RunnerKind, type RunnerSource, Accepted, Blocked, Cli, Dismissed, Finding,
  Fixed, HttpApi, Medium, Open, Ready,
}
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string

pub type HintAnswer {
  HintAnswer(hint: String, answer: String)
}

pub type FacetOutput {
  FacetOutput(
    summary: String,
    findings: List(Finding),
    hint_answers: List(HintAnswer),
    takeaways: List(String),
  )
}

type RawFinding {
  RawFinding(
    path: String,
    start_line: Int,
    end_line: Option(Int),
    severity: String,
    impact: Option(String),
    likelihood: Option(String),
    title: String,
    rationale: Option(String),
    suggestion: Option(String),
  )
}

type RawFacetOutput {
  RawFacetOutput(
    summary: String,
    findings: List(RawFinding),
    hint_answers: List(HintAnswer),
    takeaways: List(String),
  )
}

pub fn decode_facet_output(
  raw_response: String,
  source: RunnerSource,
) -> Result(FacetOutput, String) {
  let fenced = extract_fenced_blocks(raw_response)
  case try_decode_candidates(fenced, source, None) {
    Ok(out) -> Ok(out)
    Error(fenced_err) ->
      case extract_candidate_objects(raw_response) {
        [] ->
          case fenced {
            [] -> Error("No JSON object found in runner output")
            _ -> Error(fenced_err)
          }
        candidates -> try_decode_candidates(candidates, source, None)
      }
  }
}

pub fn encode_verdict(
  verdict: BarVerdict,
  failures: List(#(RunnerSource, String)),
) -> json.Json {
  case verdict, failures {
    Blocked(reasons), _ ->
      json.object([
        #("status", json.string("blocked")),
        #("reasons", json.array(reasons, json.string)),
      ])
    Ready, [_, ..] ->
      json.object([
        #("status", json.string("incomplete")),
        #(
          "reasons",
          json.array(["One or more review facets failed"], json.string),
        ),
      ])
    Ready, [] ->
      json.object([
        #("status", json.string("ready")),
        #("reasons", json.array([], json.string)),
      ])
  }
}

pub fn encode_review_json(
  findings: List(Finding),
  verdict: BarVerdict,
  bar: QualityBar,
  snippets: List(CodeSnippet),
  hint_answers: List(HintAnswer),
  takeaways: List(String),
  failures: List(#(RunnerSource, String)),
) -> String {
  let verdict_json = encode_verdict(verdict, failures)

  json.object([
    #("bar", json.string(review.bar_label(bar))),
    #("verdict", verdict_json),
    #("findings", json.array(findings, encode_finding)),
    #("snippets", json.array(snippets, encode_snippet)),
    #("hint_answers", json.array(hint_answers, encode_hint_answer)),
    #("takeaways", json.array(takeaways, json.string)),
    #("failures", json.array(failures, encode_failure)),
  ])
  |> json.to_string
}

pub fn encode_settled_ids(ids: List(String)) -> String {
  json.object([#("settled_ids", json.array(ids, json.string))])
  |> json.to_string
}

pub fn decode_settled_ids(raw: String) -> Result(List(String), String) {
  let decoder = {
    use ids <- decode.field("settled_ids", decode.list(decode.string))
    decode.success(ids)
  }
  case json.parse(raw, decoder) {
    Ok(ids) -> Ok(ids)
    Error(err) -> Error("Invalid settled file JSON: " <> string.inspect(err))
  }
}

fn try_decode_candidates(
  candidates: List(String),
  source: RunnerSource,
  first_error: Option(String),
) -> Result(FacetOutput, String) {
  case candidates {
    [] ->
      case first_error {
        Some(err) -> Error(err)
        None -> Error("No valid facet JSON found in runner output")
      }
    [candidate, ..rest] ->
      case decode_single_json(candidate, source) {
        Ok(out) -> Ok(out)
        Error(err) -> {
          let recorded = case first_error {
            Some(_) -> first_error
            None -> Some(err)
          }
          try_decode_candidates(rest, source, recorded)
        }
      }
  }
}

fn decode_single_json(
  json_text: String,
  source: RunnerSource,
) -> Result(FacetOutput, String) {
  case json.parse(json_text, raw_facet_output_decoder()) {
    Error(err) -> Error("Invalid runner JSON: " <> string.inspect(err))
    Ok(decoded) ->
      case
        list.try_map(decoded.findings, fn(raw) { convert_finding(raw, source) })
      {
        Error(err) -> Error(err)
        Ok(findings) ->
          Ok(FacetOutput(
            summary: string.trim(decoded.summary),
            findings: findings,
            hint_answers: decoded.hint_answers,
            takeaways: decoded.takeaways,
          ))
      }
  }
}

fn extract_fenced_blocks(raw: String) -> List(String) {
  let normalized = string.replace(raw, "\r\n", "\n")
  let lines = string.split(normalized, "\n")
  collect_fences(lines, False, [], [])
  |> list.reverse
}

fn collect_fences(
  lines: List(String),
  in_fence: Bool,
  current: List(String),
  acc: List(String),
) -> List(String) {
  case lines, in_fence {
    [], _ -> acc
    [line, ..rest], False -> {
      let trimmed = string.trim(line)
      case string.starts_with(trimmed, "```") {
        True -> collect_fences(rest, True, [], acc)
        False -> collect_fences(rest, False, [], acc)
      }
    }
    [line, ..rest], True -> {
      let trimmed = string.trim(line)
      case string.starts_with(trimmed, "```") {
        True -> {
          let block =
            current
            |> list.reverse
            |> string.join("\n")
            |> string.trim
          let next_acc = case string.starts_with(block, "{") {
            True -> [block, ..acc]
            False -> acc
          }
          collect_fences(rest, False, [], next_acc)
        }
        False -> collect_fences(rest, True, [line, ..current], acc)
      }
    }
  }
}

fn extract_candidate_objects(raw: String) -> List(String) {
  collect_objects(raw, [])
  |> list.reverse
}

fn collect_objects(rest: String, acc: List(String)) -> List(String) {
  case find_object_start(rest) {
    Error(Nil) -> acc
    Ok(#(from_brace, after_open)) ->
      case scan_balanced_object(from_brace, 0, False, False, []) {
        Ok(#(obj, remainder)) -> collect_objects(remainder, [obj, ..acc])
        Error(Nil) -> collect_objects(after_open, acc)
      }
  }
}

fn find_object_start(rest: String) -> Result(#(String, String), Nil) {
  case string.pop_grapheme(rest) {
    Error(Nil) -> Error(Nil)
    Ok(#("{", tail)) -> Ok(#(rest, tail))
    Ok(#(_, tail)) -> find_object_start(tail)
  }
}

fn scan_balanced_object(
  rest: String,
  depth: Int,
  in_string: Bool,
  escaped: Bool,
  acc: List(String),
) -> Result(#(String, String), Nil) {
  case string.pop_grapheme(rest) {
    Error(Nil) -> Error(Nil)
    Ok(#(ch, tail)) ->
      case in_string, escaped, ch {
        True, True, _ ->
          scan_balanced_object(tail, depth, True, False, [ch, ..acc])
        True, False, "\\" ->
          scan_balanced_object(tail, depth, True, True, [ch, ..acc])
        True, False, "\"" ->
          scan_balanced_object(tail, depth, False, False, [ch, ..acc])
        True, _, _ ->
          scan_balanced_object(tail, depth, True, False, [ch, ..acc])
        False, _, "\"" ->
          scan_balanced_object(tail, depth, True, False, [ch, ..acc])
        False, _, "{" ->
          scan_balanced_object(tail, depth + 1, False, False, [ch, ..acc])
        False, _, "}" -> {
          let next_depth = depth - 1
          let next_acc = [ch, ..acc]
          case next_depth == 0 {
            True -> Ok(#(next_acc |> list.reverse |> string.concat, tail))
            False ->
              scan_balanced_object(tail, next_depth, False, False, next_acc)
          }
        }
        False, _, _ ->
          scan_balanced_object(tail, depth, False, False, [ch, ..acc])
      }
  }
}

fn raw_facet_output_decoder() -> decode.Decoder(RawFacetOutput) {
  use summary <- decode.optional_field("summary", "", decode.string)
  use findings <- decode.field("findings", decode.list(raw_finding_decoder()))
  use hint_answers <- decode.optional_field(
    "hint_answers",
    [],
    decode.list(hint_answer_decoder()),
  )
  use takeaways <- decode.optional_field(
    "takeaways",
    [],
    decode.list(decode.string),
  )
  decode.success(RawFacetOutput(
    summary: summary,
    findings: findings,
    hint_answers: hint_answers,
    takeaways: takeaways,
  ))
}

fn raw_finding_decoder() -> decode.Decoder(RawFinding) {
  use path <- decode.field("path", decode.string)
  use start_line <- decode.field("start_line", decode.int)
  use end_line <- decode.optional_field(
    "end_line",
    None,
    decode.optional(decode.int),
  )
  use severity <- decode.field("severity", decode.string)
  use impact <- decode.optional_field(
    "impact",
    None,
    decode.optional(decode.string),
  )
  use likelihood <- decode.optional_field(
    "likelihood",
    None,
    decode.optional(decode.string),
  )
  use title <- decode.field("title", decode.string)
  use rationale <- decode.optional_field(
    "rationale",
    None,
    decode.optional(decode.string),
  )
  use suggestion <- decode.optional_field(
    "suggestion",
    None,
    decode.optional(decode.string),
  )
  decode.success(RawFinding(
    path: path,
    start_line: start_line,
    end_line: end_line,
    severity: severity,
    impact: impact,
    likelihood: likelihood,
    title: title,
    rationale: rationale,
    suggestion: suggestion,
  ))
}

fn hint_answer_decoder() -> decode.Decoder(HintAnswer) {
  use hint <- decode.field("hint", decode.string)
  use answer <- decode.field("answer", decode.string)
  decode.success(HintAnswer(hint: hint, answer: answer))
}

fn convert_finding(
  raw: RawFinding,
  source: RunnerSource,
) -> Result(Finding, String) {
  let clean_title = string.trim(raw.title)
  let resolved_end = option.unwrap(raw.end_line, raw.start_line)
  let loc = review.normalize_location(raw.path, raw.start_line, resolved_end)
  case loc.path == "" || clean_title == "" {
    True -> Error("Finding requires non-empty path and title")
    False ->
      case review.parse_severity(raw.severity) {
        Error(Nil) -> Error("Invalid finding severity: " <> raw.severity)
        Ok(severity) -> {
          let impact = case raw.impact {
            Some(val) ->
              case review.parse_risk(val) {
                Ok(risk) -> risk
                Error(Nil) -> Medium
              }
            None -> Medium
          }
          let likelihood = case raw.likelihood {
            Some(val) ->
              case review.parse_risk(val) {
                Ok(risk) -> risk
                Error(Nil) -> Medium
              }
            None -> Medium
          }
          let clean_suggestion = case raw.suggestion {
            Some(text) ->
              case string.trim(text) {
                "" -> None
                _ -> Some(text)
              }
            None -> None
          }
          Ok(Finding(
            id: review.fingerprint(loc, source.facet, clean_title),
            location: loc,
            facet: source.facet,
            severity: severity,
            impact: impact,
            likelihood: likelihood,
            title: clean_title,
            rationale: raw.rationale |> option.unwrap("") |> string.trim,
            suggestion: clean_suggestion,
            sources: [source],
            status: Open,
          ))
        }
      }
  }
}

pub fn encode_finding(finding: Finding) -> json.Json {
  json.object([
    #("id", json.string(finding.id)),
    #("path", json.string(finding.location.path)),
    #("start_line", json.int(finding.location.start_line)),
    #("end_line", json.int(finding.location.end_line)),
    #("facet", json.string(review.facet_label(finding.facet))),
    #("severity", json.string(review.severity_label(finding.severity))),
    #("impact", json.string(review.risk_label(finding.impact))),
    #("likelihood", json.string(review.risk_label(finding.likelihood))),
    #("title", json.string(finding.title)),
    #("rationale", json.string(finding.rationale)),
    #("suggestion", json.nullable(finding.suggestion, json.string)),
    #("status", json.string(status_label(finding.status))),
    #("sources", json.array(finding.sources, encode_source)),
  ])
}

pub fn encode_source(source: RunnerSource) -> json.Json {
  let #(kind, name) = runner_kind_fields(source.kind)
  json.object([
    #("kind", json.string(kind)),
    #("runner", json.string(name)),
    #("model", json.string(source.model)),
    #("facet", json.string(review.facet_label(source.facet))),
  ])
}

fn runner_kind_fields(kind: RunnerKind) -> #(String, String) {
  case kind {
    Cli(name) -> #("cli", name)
    HttpApi(provider) -> #("http_api", provider)
  }
}

pub fn status_label(status: FindingStatus) -> String {
  case status {
    Open -> "open"
    Accepted -> "accepted"
    Dismissed -> "dismissed"
    Fixed -> "fixed"
  }
}

pub fn parse_status(raw: String) -> Result(FindingStatus, Nil) {
  case string.lowercase(string.trim(raw)) {
    "open" -> Ok(Open)
    "accepted" -> Ok(Accepted)
    "dismissed" -> Ok(Dismissed)
    "fixed" -> Ok(Fixed)
    _ -> Error(Nil)
  }
}

pub fn encode_snippet(snippet: CodeSnippet) -> json.Json {
  json.object([
    #("path", json.string(snippet.path)),
    #("start_line", json.int(snippet.start_line)),
    #("end_line", json.int(snippet.end_line)),
    #("lines", json.array(snippet.lines, encode_diff_line)),
  ])
}

fn encode_diff_line(line: DiffLine) -> json.Json {
  let kind = case line.kind {
    Added -> "added"
    Removed -> "removed"
    Context -> "context"
  }
  json.object([
    #("kind", json.string(kind)),
    #("old_line", json.nullable(line.old_line, json.int)),
    #("new_line", json.nullable(line.new_line, json.int)),
    #("content", json.string(line.content)),
  ])
}

pub fn encode_hint_answer(item: HintAnswer) -> json.Json {
  json.object([
    #("hint", json.string(item.hint)),
    #("answer", json.string(item.answer)),
  ])
}

pub fn encode_failure(entry: #(RunnerSource, String)) -> json.Json {
  let #(source, reason) = entry
  json.object([
    #("source", encode_source(source)),
    #("reason", json.string(reason)),
  ])
}
