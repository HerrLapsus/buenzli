import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order.{type Order, Eq}
import gleam/set.{type Set}
import gleam/string

pub type Facet {
  Security
  Performance
  Sloppiness
  Architecture
  Correctness
  Contracts
  Tests
  Holistic
}

pub type Severity {
  Critical
  Major
  Minor
  Nit
}

pub type RiskLevel {
  Low
  Medium
  High
}

pub type RunnerKind {
  Cli(name: String)
  HttpApi(provider: String)
}

pub type RunnerSource {
  RunnerSource(kind: RunnerKind, model: String, facet: Facet)
}

pub type CodeLocation {
  CodeLocation(path: String, start_line: Int, end_line: Int)
}

pub type FindingStatus {
  Open
  Accepted
  Dismissed
  Fixed
}

pub type Finding {
  Finding(
    id: String,
    location: CodeLocation,
    facet: Facet,
    severity: Severity,
    impact: RiskLevel,
    likelihood: RiskLevel,
    title: String,
    rationale: String,
    suggestion: Option(String),
    sources: List(RunnerSource),
    status: FindingStatus,
  )
}

pub type QualityBar {
  Lenient
  Standard
  Strict
}

pub type BarVerdict {
  Ready
  Blocked(reasons: List(String))
}

pub fn all_facets() -> List(Facet) {
  [
    Security,
    Performance,
    Sloppiness,
    Architecture,
    Correctness,
    Contracts,
    Tests,
    Holistic,
  ]
}

pub fn facet_label(facet: Facet) -> String {
  case facet {
    Security -> "security"
    Performance -> "performance"
    Sloppiness -> "sloppiness"
    Architecture -> "architecture"
    Correctness -> "correctness"
    Contracts -> "contracts"
    Tests -> "tests"
    Holistic -> "holistic"
  }
}

pub fn parse_facet(raw: String) -> Result(Facet, Nil) {
  case string.lowercase(string.trim(raw)) {
    "security" -> Ok(Security)
    "performance" | "perf" -> Ok(Performance)
    "sloppiness" | "slop" -> Ok(Sloppiness)
    "architecture" | "arch" -> Ok(Architecture)
    "correctness" -> Ok(Correctness)
    "contracts" -> Ok(Contracts)
    "tests" | "test" -> Ok(Tests)
    "holistic" | "overall" -> Ok(Holistic)
    _ -> Error(Nil)
  }
}

pub fn severity_label(severity: Severity) -> String {
  case severity {
    Critical -> "critical"
    Major -> "major"
    Minor -> "minor"
    Nit -> "nit"
  }
}

pub fn parse_severity(raw: String) -> Result(Severity, Nil) {
  case string.lowercase(string.trim(raw)) {
    "critical" | "blocker" -> Ok(Critical)
    "major" | "warning" -> Ok(Major)
    "minor" -> Ok(Minor)
    "nit" | "info" -> Ok(Nit)
    _ -> Error(Nil)
  }
}

pub fn risk_label(risk: RiskLevel) -> String {
  case risk {
    Low -> "low"
    Medium -> "medium"
    High -> "high"
  }
}

pub fn parse_risk(raw: String) -> Result(RiskLevel, Nil) {
  case string.lowercase(string.trim(raw)) {
    "low" -> Ok(Low)
    "medium" | "med" -> Ok(Medium)
    "high" -> Ok(High)
    _ -> Error(Nil)
  }
}

pub fn bar_label(bar: QualityBar) -> String {
  case bar {
    Lenient -> "lenient"
    Standard -> "standard"
    Strict -> "strict"
  }
}

pub fn parse_bar(raw: String) -> Result(QualityBar, Nil) {
  case string.lowercase(string.trim(raw)) {
    "lenient" -> Ok(Lenient)
    "standard" -> Ok(Standard)
    "strict" -> Ok(Strict)
    _ -> Error(Nil)
  }
}

pub fn normalize_location(
  path: String,
  start_line: Int,
  end_line: Int,
) -> CodeLocation {
  let clean_path = normalize_path(path)
  let clean_start = int.max(start_line, 1)
  let clean_end = int.max(end_line, clean_start)
  CodeLocation(path: clean_path, start_line: clean_start, end_line: clean_end)
}

pub fn fingerprint(
  location: CodeLocation,
  facet: Facet,
  title: String,
) -> String {
  let slug = slugify(title)
  normalize_path(location.path)
  <> ":"
  <> int.to_string(location.start_line)
  <> ":"
  <> facet_label(facet)
  <> ":"
  <> slug
}

pub fn is_blocking(finding: Finding, bar: QualityBar) -> Bool {
  case finding.status {
    Dismissed | Fixed -> False
    Open | Accepted ->
      case bar, finding.severity, finding.impact {
        Lenient, Critical, _ -> True
        Lenient, _, _ -> False
        Standard, Critical, _ | Standard, Major, _ -> True
        Standard, _, _ -> False
        Strict, Critical, _ | Strict, Major, _ -> True
        Strict, Minor, High -> True
        Strict, _, _ -> False
      }
  }
}

pub fn evaluate_bar(findings: List(Finding), bar: QualityBar) -> BarVerdict {
  let reasons =
    list.filter_map(findings, fn(f) {
      case is_blocking(f, bar) {
        True ->
          Ok(
            "["
            <> severity_label(f.severity)
            <> "/"
            <> facet_label(f.facet)
            <> "] "
            <> f.location.path
            <> ":"
            <> int.to_string(f.location.start_line)
            <> " - "
            <> f.title,
          )
        False -> Error(Nil)
      }
    })
  case reasons {
    [] -> Ready
    _ -> Blocked(reasons)
  }
}

pub fn apply_settled(
  findings: List(Finding),
  settled_ids: Set(String),
) -> List(Finding) {
  list.map(findings, fn(finding) {
    case finding.status, set.contains(settled_ids, finding.id) {
      Fixed, _ -> finding
      _, True -> Finding(..finding, status: Dismissed)
      _, False -> finding
    }
  })
}

pub fn merge_findings(findings: List(Finding)) -> List(Finding) {
  let grouped: Dict(#(String, Facet), List(Finding)) =
    list.fold(findings, dict.new(), fn(acc, finding) {
      let normalized =
        Finding(
          ..finding,
          location: normalize_location(
            finding.location.path,
            finding.location.start_line,
            finding.location.end_line,
          ),
        )
      let key = #(normalized.location.path, normalized.facet)
      let bucket = case dict.get(acc, key) {
        Ok(existing) -> [normalized, ..existing]
        Error(Nil) -> [normalized]
      }
      dict.insert(acc, key, bucket)
    })

  grouped
  |> dict.values
  |> list.flat_map(merge_bucket)
  |> sort_findings
}

pub fn sort_findings(findings: List(Finding)) -> List(Finding) {
  list.sort(findings, compare_findings)
}

fn merge_bucket(bucket: List(Finding)) -> List(Finding) {
  case list.sort(bucket, compare_by_span) {
    [] -> []
    [first, ..rest] ->
      sweep_clusters(rest, first, [], first.location.end_line, [])
  }
}

fn sweep_clusters(
  remaining: List(Finding),
  cluster_head: Finding,
  cluster_tail: List(Finding),
  cluster_end: Int,
  acc: List(Finding),
) -> List(Finding) {
  case remaining {
    [] -> [finalize_cluster(cluster_head, cluster_tail), ..acc]
    [next, ..rest] ->
      case next.location.start_line <= cluster_end + 2 {
        True ->
          sweep_clusters(
            rest,
            cluster_head,
            [next, ..cluster_tail],
            int.max(cluster_end, next.location.end_line),
            acc,
          )
        False ->
          sweep_clusters(rest, next, [], next.location.end_line, [
            finalize_cluster(cluster_head, cluster_tail),
            ..acc
          ])
      }
  }
}

fn finalize_cluster(head: Finding, tail: List(Finding)) -> Finding {
  let ranked = list.sort([head, ..tail], compare_primary_priority)
  let primary = case ranked {
    [top, ..] -> top
    [] -> head
  }
  let min_start =
    list.fold(ranked, primary.location.start_line, fn(acc, f) {
      int.min(acc, f.location.start_line)
    })
  let max_end =
    list.fold(ranked, primary.location.end_line, fn(acc, f) {
      int.max(acc, f.location.end_line)
    })
  let suggestion =
    list.find_map(ranked, fn(f) {
      case f.suggestion {
        Some(text) -> Ok(text)
        None -> Error(Nil)
      }
    })
    |> option.from_result
  let sources =
    ranked
    |> list.flat_map(fn(f) { f.sources })
    |> list.unique
  let status =
    list.fold(ranked, primary.status, fn(acc, f) { merge_status(acc, f.status) })
  let severity =
    list.fold(ranked, primary.severity, fn(acc, f) {
      max_severity(acc, f.severity)
    })
  let impact =
    list.fold(ranked, primary.impact, fn(acc, f) { max_risk(acc, f.impact) })
  let likelihood =
    list.fold(ranked, primary.likelihood, fn(acc, f) {
      max_risk(acc, f.likelihood)
    })

  Finding(
    ..primary,
    location: CodeLocation(
      path: primary.location.path,
      start_line: min_start,
      end_line: max_end,
    ),
    severity: severity,
    impact: impact,
    likelihood: likelihood,
    suggestion: suggestion,
    sources: sources,
    status: status,
  )
}

fn merge_status(a: FindingStatus, b: FindingStatus) -> FindingStatus {
  case a, b {
    Open, _ | _, Open -> Open
    Accepted, _ | _, Accepted -> Accepted
    Fixed, _ | _, Fixed -> Fixed
    Dismissed, Dismissed -> Dismissed
  }
}

fn severity_rank(severity: Severity) -> Int {
  case severity {
    Critical -> 4
    Major -> 3
    Minor -> 2
    Nit -> 1
  }
}

fn risk_rank(risk: RiskLevel) -> Int {
  case risk {
    High -> 3
    Medium -> 2
    Low -> 1
  }
}

fn max_severity(a: Severity, b: Severity) -> Severity {
  case severity_rank(a) >= severity_rank(b) {
    True -> a
    False -> b
  }
}

fn max_risk(a: RiskLevel, b: RiskLevel) -> RiskLevel {
  case risk_rank(a) >= risk_rank(b) {
    True -> a
    False -> b
  }
}

fn normalize_path(path: String) -> String {
  let unix_path =
    path
    |> string.trim
    |> string.replace("\\", "/")
  strip_leading_dot_slash(unix_path)
}

fn strip_leading_dot_slash(path: String) -> String {
  case string.starts_with(path, "./") {
    True -> strip_leading_dot_slash(string.drop_start(path, 2))
    False -> path
  }
}

fn slugify(title: String) -> String {
  title
  |> string.lowercase
  |> string.replace(":", " ")
  |> string.replace("\t", " ")
  |> string.replace("\n", " ")
  |> string.replace("\r", " ")
  |> string.split(" ")
  |> list.filter(fn(part) { part != "" })
  |> string.join("-")
}

fn compare_by_span(a: Finding, b: Finding) -> Order {
  case int.compare(a.location.start_line, b.location.start_line) {
    Eq ->
      case int.compare(a.location.end_line, b.location.end_line) {
        Eq -> string.compare(a.id, b.id)
        ord -> ord
      }
    ord -> ord
  }
}

fn compare_primary_priority(a: Finding, b: Finding) -> Order {
  case int.compare(severity_rank(b.severity), severity_rank(a.severity)) {
    Eq ->
      case int.compare(risk_rank(b.impact), risk_rank(a.impact)) {
        Eq ->
          case int.compare(risk_rank(b.likelihood), risk_rank(a.likelihood)) {
            Eq ->
              case string.compare(a.id, b.id) {
                Eq -> string.compare(a.title, b.title)
                ord -> ord
              }
            ord -> ord
          }
        ord -> ord
      }
    ord -> ord
  }
}

fn compare_findings(a: Finding, b: Finding) -> Order {
  case int.compare(severity_rank(b.severity), severity_rank(a.severity)) {
    Eq ->
      case int.compare(risk_rank(b.impact), risk_rank(a.impact)) {
        Eq ->
          case int.compare(risk_rank(b.likelihood), risk_rank(a.likelihood)) {
            Eq ->
              case string.compare(a.location.path, b.location.path) {
                Eq ->
                  case
                    int.compare(a.location.start_line, b.location.start_line)
                  {
                    Eq ->
                      case
                        int.compare(a.location.end_line, b.location.end_line)
                      {
                        Eq ->
                          case
                            string.compare(
                              facet_label(a.facet),
                              facet_label(b.facet),
                            )
                          {
                            Eq -> string.compare(a.id, b.id)
                            ord -> ord
                          }
                        ord -> ord
                      }
                    ord -> ord
                  }
                ord -> ord
              }
            ord -> ord
          }
        ord -> ord
      }
    ord -> ord
  }
}
