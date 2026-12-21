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

pub fn parse_and_label_roundtrips_test() {
  assert review.parse_facet("Security") == Ok(Security)
  assert review.parse_facet("perf") == Ok(Performance)
  assert review.parse_facet("slop") == Ok(Sloppiness)
  assert review.parse_facet("arch") == Ok(Architecture)
  assert review.parse_facet("unknown") == Error(Nil)
  assert list.length(review.all_facets()) == 8
  assert list.all(review.all_facets(), fn(f) {
    review.parse_facet(review.facet_label(f)) == Ok(f)
  })

  assert review.parse_severity("blocker") == Ok(Critical)
  assert review.parse_severity("warning") == Ok(Major)
  assert review.parse_severity("info") == Ok(Nit)
  assert review.parse_severity("bogus") == Error(Nil)
  assert review.severity_label(Critical) == "critical"
  assert review.severity_label(Nit) == "nit"

  assert review.parse_risk("med") == Ok(Medium)
  assert review.parse_risk("HIGH") == Ok(High)
  assert review.parse_risk("nope") == Error(Nil)
  assert review.risk_label(Low) == "low"

  assert review.parse_bar("strict") == Ok(Strict)
  assert review.parse_bar("nope") == Error(Nil)
  assert review.bar_label(Standard) == "standard"
}

pub fn normalize_location_and_windows_paths_test() {
  assert review.normalize_location(" src/a.gleam ", 0, -5)
    == CodeLocation("src/a.gleam", 1, 1)
  assert review.normalize_location("src/a.gleam", 20, 10)
    == CodeLocation("src/a.gleam", 20, 20)
  assert review.normalize_location(".\\src\\auth.gleam", 5, 8)
    == CodeLocation("src/auth.gleam", 5, 8)
}

pub fn quality_bar_evaluation_test() {
  let crit =
    sample_finding("c1", "src/auth.gleam", 10, 12, Security, Critical, High)
  let major =
    sample_finding("m1", "src/db.gleam", 40, 44, Performance, Major, Medium)
  let minor_hi =
    sample_finding("mi1", "src/api.gleam", 8, 9, Architecture, Minor, High)
  let minor_med =
    sample_finding("mi2", "src/api.gleam", 15, 16, Architecture, Minor, Medium)
  let nit = sample_finding("n1", "src/util.gleam", 3, 3, Sloppiness, Nit, Low)

  assert review.evaluate_bar([], Strict) == Ready
  assert review.evaluate_bar([nit, minor_med], Strict) == Ready
  assert review.evaluate_bar([minor_hi], Standard) == Ready
  assert review.is_blocking(minor_hi, Strict) == True
  assert review.is_blocking(minor_med, Strict) == False
  assert review.is_blocking(major, Lenient) == False
  assert review.is_blocking(major, Standard) == True
  assert review.is_blocking(crit, Lenient) == True

  assert review.evaluate_bar([crit, major, nit], Standard)
    == Blocked([
      "[critical/security] src/auth.gleam:10 - Sample c1",
      "[major/performance] src/db.gleam:40 - Sample m1",
    ])
}

pub fn settled_findings_preserve_fixed_and_do_not_block_test() {
  let f1 =
    sample_finding("f1", "src/auth.gleam", 10, 12, Security, Critical, High)
  let f2 = Finding(..f1, id: "f2", status: Fixed)
  let f3 = Finding(..f1, id: "f3", status: Accepted)

  let updated = review.apply_settled([f1, f2, f3], set.from_list(["f1", "f2"]))
  let assert [settled_f1, kept_f2, kept_f3] = updated
  assert settled_f1.status == Dismissed
  assert kept_f2.status == Fixed
  assert review.is_blocking(settled_f1, Strict) == False
  assert review.is_blocking(kept_f2, Strict) == False
  assert review.is_blocking(kept_f3, Strict) == True
}

pub fn merge_findings_is_commutative_and_picks_highest_severity_primary_test() {
  let from_claude =
    Finding(
      ..sample_finding("a", "src\\auth.gleam", 10, 12, Security, Major, Medium),
      suggestion: Some("claude_fix()"),
      sources: [RunnerSource(Cli("claude"), "opus", Security)],
    )
  let from_codex =
    Finding(
      ..sample_finding("b", "src/auth.gleam", 13, 15, Security, Critical, High),
      suggestion: Some("codex_critical_fix()"),
      sources: [
        RunnerSource(HttpApi("openai"), "o3", Security),
        RunnerSource(Cli("claude"), "opus", Security),
      ],
    )
  let different_facet =
    sample_finding("c", "src/auth.gleam", 11, 12, Performance, Minor, Low)

  let merged_ab =
    review.merge_findings([different_facet, from_claude, from_codex])
  let merged_ba =
    review.merge_findings([from_codex, different_facet, from_claude])
  assert merged_ab == merged_ba

  let assert [top, second] = merged_ab
  assert top.id == "b"
  assert top.title == "Sample b"
  assert top.severity == Critical
  assert top.impact == High
  assert top.location == CodeLocation("src/auth.gleam", 10, 15)
  assert top.suggestion == Some("codex_critical_fix()")
  assert list.length(top.sources) == 2
  assert second.facet == Performance
}

pub fn merge_findings_handles_transitive_overlaps_and_boundaries_test() {
  let first =
    sample_finding("f1", "src/a.gleam", 10, 12, Security, Major, Medium)
  let third =
    sample_finding("f3", "src/a.gleam", 18, 20, Security, Major, Medium)
  let bridge =
    sample_finding("f2", "src/a.gleam", 13, 17, Security, Critical, High)
  let separate =
    sample_finding("f4", "src/a.gleam", 23, 25, Security, Major, Medium)

  let merged = review.merge_findings([first, third, bridge, separate])
  assert list.length(merged) == 2

  let assert [clustered, alone] = merged
  assert clustered.id == "f2"
  assert clustered.location == CodeLocation("src/a.gleam", 10, 20)
  assert alone.id == "f4"
  assert alone.location == CodeLocation("src/a.gleam", 23, 25)
}

pub fn merge_findings_deterministic_tie_breaking_and_status_precedence_test() {
  let sec =
    Finding(
      ..sample_finding("id2", "src/a.gleam", 10, 10, Security, Major, High),
      status: Dismissed,
    )
  let sec_fixed =
    Finding(
      ..sample_finding("id1", "src/a.gleam", 11, 11, Security, Major, High),
      status: Fixed,
    )
  let perf =
    sample_finding("id3", "src/a.gleam", 10, 10, Performance, Major, High)

  let merged = review.merge_findings([sec, perf, sec_fixed])
  let assert [first, second] = merged
  assert first.facet == Performance
  assert second.facet == Security
  assert second.status == Fixed
}

pub fn fingerprint_normalizes_whitespace_and_colons_test() {
  let loc = review.normalize_location(".\\src\\auth.gleam", 42, 45)
  assert review.fingerprint(loc, Security, "  Auth:  Missing   Token\tCheck ")
    == "src/auth.gleam:42:security:auth-missing-token-check"
}
