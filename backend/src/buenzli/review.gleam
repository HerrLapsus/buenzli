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

pub fn severity_rank(severity: Severity) -> Int {
  case severity {
    Critical -> 4
    Major -> 3
    Minor -> 2
    Nit -> 1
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

pub fn risk_rank(risk: RiskLevel) -> Int {
  case risk {
    High -> 3
    Medium -> 2
    Low -> 1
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
  let clean_start = int.max(start_line, 1)
  let clean_end = int.max(end_line, clean_start)
  CodeLocation(
    path: string.trim(path),
    start_line: clean_start,
    end_line: clean_end,
  )
}

pub fn fingerprint(
  location: CodeLocation,
  facet: Facet,
  title: String,
) -> String {
  let slug =
    title
    |> string.lowercase
    |> string.trim
    |> string.replace(" ", "-")
  location.path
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
  let blockers = list.filter(findings, fn(f) { is_blocking(f, bar) })
  case blockers {
    [] -> Ready
    _ -> {
      let reasons =
        list.map(blockers, fn(f) {
          "["
          <> severity_label(f.severity)
          <> "/"
          <> facet_label(f.facet)
          <> "] "
          <> f.location.path
          <> ":"
          <> int.to_string(f.location.start_line)
          <> " - "
          <> f.title
        })
      Blocked(reasons)
    }
  }
}

pub fn apply_settled(
  findings: List(Finding),
  settled_ids: Set(String),
) -> List(Finding) {
  list.map(findings, fn(finding) {
    case set.contains(settled_ids, finding.id) {
      True -> Finding(..finding, status: Dismissed)
      False -> finding
    }
  })
}

pub fn merge_findings(findings: List(Finding)) -> List(Finding) {
  let grouped: Dict(#(String, Facet), List(Finding)) =
    list.fold(findings, dict.new(), fn(acc, finding) {
      let key = #(finding.location.path, finding.facet)
      let bucket = case dict.get(acc, key) {
        Ok(existing) -> merge_into_bucket(existing, finding)
        Error(Nil) -> [finding]
      }
      dict.insert(acc, key, bucket)
    })

  grouped
  |> dict.values
  |> list.flatten
  |> sort_findings
}

pub fn sort_findings(findings: List(Finding)) -> List(Finding) {
  list.sort(findings, compare_findings)
}

fn merge_into_bucket(
  bucket: List(Finding),
  incoming: Finding,
) -> List(Finding) {
  case bucket {
    [] -> [incoming]
    [head, ..tail] ->
      case locations_overlap(head.location, incoming.location) {
        True -> [combine_findings(head, incoming), ..tail]
        False -> [head, ..merge_into_bucket(tail, incoming)]
      }
  }
}

fn locations_overlap(a: CodeLocation, b: CodeLocation) -> Bool {
  a.start_line <= b.end_line + 2 && b.start_line <= a.end_line + 2
}

fn combine_findings(primary: Finding, secondary: Finding) -> Finding {
  let merged_location =
    CodeLocation(
      path: primary.location.path,
      start_line: int.min(
        primary.location.start_line,
        secondary.location.start_line,
      ),
      end_line: int.max(primary.location.end_line, secondary.location.end_line),
    )
  let severity = max_severity(primary.severity, secondary.severity)
  let impact = max_risk(primary.impact, secondary.impact)
  let likelihood = max_risk(primary.likelihood, secondary.likelihood)
  let suggestion = case primary.suggestion {
    Some(_) as existing -> existing
    None -> secondary.suggestion
  }
  let sources =
    list.append(primary.sources, secondary.sources)
    |> list.unique
  let status = case primary.status, secondary.status {
    Open, _ | _, Open -> Open
    Accepted, _ | _, Accepted -> Accepted
    Fixed, _ | _, Fixed -> Fixed
    Dismissed, Dismissed -> Dismissed
  }
  Finding(
    ..primary,
    location: merged_location,
    severity: severity,
    impact: impact,
    likelihood: likelihood,
    suggestion: suggestion,
    sources: sources,
    status: status,
  )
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

fn compare_findings(a: Finding, b: Finding) -> Order {
  case int.compare(severity_rank(b.severity), severity_rank(a.severity)) {
    Eq ->
      case int.compare(risk_rank(b.impact), risk_rank(a.impact)) {
        Eq ->
          case string.compare(a.location.path, b.location.path) {
            Eq -> int.compare(a.location.start_line, b.location.start_line)
            ord -> ord
          }
        ord -> ord
      }
    ord -> ord
  }
}
