import buenzli/codec.{HintAnswer}
import buenzli/diff.{Added, CodeSnippet, DiffLine}
import buenzli/review.{
  Blocked, Cli, CodeLocation, Critical, High, Medium, RunnerSource, Security,
  Strict,
}
import gleam/list
import gleam/option.{None, Some}
import gleam/string

pub fn decode_facet_output_handles_fenced_json_and_braces_in_strings_test() {
  let raw =
    "Here is the review:\n```json\n"
    <> "{\"summary\":\"Found 1 issue\",\"findings\":[{\"path\":\"src\\\\auth.gleam\",\"start_line\":12,\"end_line\":14,\"severity\":\"critical\",\"impact\":\"high\",\"title\":\"Missing auth {check}\",\"rationale\":\"Endpoint skips JWT verification\",\"suggestion\":\"verify(req)\"}],\"hint_answers\":[{\"hint\":\"Thread safe?\",\"answer\":\"Yes.\"}],\"takeaways\":[\"Auth now mandatory\"]}\n"
    <> "```\nDone."
  let source = RunnerSource(Cli("claude"), "sonnet", Security)

  let assert Ok(out) = codec.decode_facet_output(raw, source)
  assert out.summary == "Found 1 issue"
  assert out.hint_answers == [HintAnswer("Thread safe?", "Yes.")]
  assert out.takeaways == ["Auth now mandatory"]
  assert list.length(out.findings) == 1

  let assert [f] = out.findings
  assert f.location == CodeLocation("src/auth.gleam", 12, 14)
  assert f.severity == Critical
  assert f.impact == High
  assert f.likelihood == Medium
  assert f.title == "Missing auth {check}"
  assert f.suggestion == Some("verify(req)")
  assert f.sources == [source]
}

pub fn decode_facet_output_rejects_malformed_or_invalid_findings_test() {
  let source = RunnerSource(Cli("codex"), "o3", Security)
  assert codec.decode_facet_output("no json here", source)
    == Error("No JSON object found in runner output")

  let bad_sev =
    "{\"findings\":[{\"path\":\"a.gleam\",\"start_line\":1,\"severity\":\"bogus\",\"title\":\"x\"}]}"
  assert codec.decode_facet_output(bad_sev, source)
    == Error("Invalid finding severity: bogus")
}

pub fn encode_review_json_and_settled_roundtrip_test() {
  let source = RunnerSource(Cli("claude"), "sonnet", Security)
  let raw =
    "{\"findings\":[{\"path\":\"src/a.gleam\",\"start_line\":5,\"severity\":\"critical\",\"title\":\"Leak\"}]}"
  let assert Ok(out) = codec.decode_facet_output(raw, source)
  let snippet =
    CodeSnippet("src/a.gleam", 5, 5, [DiffLine(Added, None, Some(5), "secret")])

  let encoded =
    codec.encode_review_json(
      out.findings,
      Blocked(["[critical/security] src/a.gleam:5 - Leak"]),
      Strict,
      [snippet],
      [HintAnswer("Any leaks?", "Yes on line 5.")],
      ["Secrets must not log"],
    )
  assert string.contains(encoded, "\"status\":\"blocked\"")
  assert string.contains(encoded, "\"facet\":\"security\"")
  assert string.contains(encoded, "\"snippets\"")

  let ids = ["src/a.gleam:5:security:leak", "src/b.gleam:2:sloppiness:dead"]
  let assert Ok(decoded_ids) =
    ids
    |> codec.encode_settled_ids
    |> codec.decode_settled_ids
  assert decoded_ids == ids
}
