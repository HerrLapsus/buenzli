import buenzli/review.{
  type Finding, Accepted, Architecture, Blocked, Cli, CodeLocation, Critical,
  Dismissed, Finding, Fixed, High, HttpApi, Lenient, Low, Major, Medium, Minor,
  Nit, Open, Performance, Ready, RunnerSource, Security, Sloppiness, Standard,
  Strict,
}
import gleam/list
import gleam/option.{None, Some}
import gleam/set

fn sample_finding(
  id: String,
  path: String,
  start: Int,
  end: Int,
  facet: review.Facet,
  severity: review.Severity,
  impact: review.RiskLevel,
) -> Finding {
  Finding(
    id: id,
    location: review.normalize_location(path, start, end),
    facet: facet,
    severity: severity,
    impact: impact,
    likelihood: Medium,
    title: "Sample " <> id,
    rationale: "Detailed explanation for " <> id,
    suggestion: None,
    sources: [RunnerSource(Cli("claude"), "sonnet", facet)],
    status: Open,
  )
}

pub fn parse_facet_and_aliases_test() {
  assert review.parse_facet("Security") == Ok(Security)
  assert review.parse_facet("perf") == Ok(Performance)
  assert review.parse_facet("slop") == Ok(Sloppiness)
  assert review.parse_facet("arch") == Ok(Architecture)
  assert review.parse_facet("unknown") == Error(Nil)
  assert list.length(review.all_facets()) == 8
}

pub fn normalize_location_clamps_invalid_bounds_test() {
  assert review.normalize_location(" src/a.gleam ", 0, -5)
    == CodeLocation("src/a.gleam", 1, 1)
  assert review.normalize_location("src/a.gleam", 20, 10)
    == CodeLocation("src/a.gleam", 20, 20)
}

pub fn quality_bar_evaluation_test() {
  let crit =
    sample_finding("c1", "src/auth.gleam", 10, 12, Security, Critical, High)
  let major =
    sample_finding("m1", "src/db.gleam", 40, 44, Performance, Major, Medium)
  let minor_hi =
    sample_finding("mi1", "src/api.gleam", 8, 9, Architecture, Minor, High)
  let nit = sample_finding("n1", "src/util.gleam", 3, 3, Sloppiness, Nit, Low)

  assert review.evaluate_bar([nit], Strict) == Ready
  assert review.evaluate_bar([minor_hi], Standard) == Ready
  assert review.is_blocking(minor_hi, Strict) == True
  assert review.is_blocking(major, Lenient) == False
  assert review.is_blocking(major, Standard) == True
  assert review.is_blocking(crit, Lenient) == True

  let assert Blocked(reasons) =
    review.evaluate_bar([crit, major, nit], Standard)
  assert list.length(reasons) == 2
}

pub fn settled_findings_do_not_block_test() {
  let f1 =
    sample_finding("f1", "src/auth.gleam", 10, 12, Security, Critical, High)
  let f2 = Finding(..f1, id: "f2", status: Fixed)
  let f3 = Finding(..f1, id: "f3", status: Accepted)

  let updated = review.apply_settled([f1, f2, f3], set.from_list(["f1"]))
  let assert [settled_f1, kept_f2, kept_f3] = updated
  assert settled_f1.status == Dismissed
  assert review.is_blocking(settled_f1, Strict) == False
  assert review.is_blocking(kept_f2, Strict) == False
  assert review.is_blocking(kept_f3, Strict) == True
}

pub fn merge_findings_combines_overlapping_multi_model_sources_test() {
  let from_claude =
    Finding(
      ..sample_finding("a", "src/auth.gleam", 10, 12, Security, Major, Medium),
      sources: [RunnerSource(Cli("claude"), "opus", Security)],
    )
  let from_codex =
    Finding(
      ..sample_finding("b", "src/auth.gleam", 13, 15, Security, Critical, High),
      suggestion: Some("verify_token(req)"),
      sources: [RunnerSource(HttpApi("openai"), "o3", Security)],
    )
  let different_facet =
    sample_finding("c", "src/auth.gleam", 11, 12, Performance, Minor, Low)

  let merged = review.merge_findings([different_facet, from_claude, from_codex])
  assert list.length(merged) == 2

  let assert [top, second] = merged
  assert top.facet == Security
  assert top.severity == Critical
  assert top.impact == High
  assert top.location == CodeLocation("src/auth.gleam", 10, 15)
  assert top.suggestion == Some("verify_token(req)")
  assert list.length(top.sources) == 2
  assert second.facet == Performance
}

pub fn fingerprint_is_deterministic_test() {
  let loc = review.normalize_location("src/auth.gleam", 42, 45)
  assert review.fingerprint(loc, Security, " Missing Token Check ")
    == "src/auth.gleam:42:security:missing-token-check"
}
