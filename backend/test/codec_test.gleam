import buenzli/codec.{HintAnswer}
import buenzli/diff.{Added, CodeSnippet, DiffLine}
import buenzli/review.{
  Blocked, Cli, CodeLocation, Critical, High, Medium, RunnerSource, Security,
  Strict,
}
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{None, Some}

pub fn decode_facet_output_handles_prose_braces_unmatched_brace_and_nulls_test() {
  let raw =
    "Note: passing `{role: admin}` or unmatched `{` in prose before block.\n"
    <> "Example snippet: {\"role\":\"admin\"}\n"
    <> "```json\n"
    <> "{\"summary\":\"Found 1 issue\",\"findings\":[{\"path\":\"src\\\\auth.gleam\",\"start_line\":12,\"end_line\":null,\"severity\":\"critical\",\"impact\":\"high\",\"likelihood\":null,\"title\":\"Missing auth {check}\",\"rationale\":null,\"suggestion\":\"verify(req)\"}],\"hint_answers\":[{\"hint\":\"Thread safe?\",\"answer\":\"Yes.\"}],\"takeaways\":[\"Auth now mandatory\"]}\n"
    <> "```\nDone."
  let source = RunnerSource(Cli("claude"), "sonnet", Security)

  let assert Ok(out) = codec.decode_facet_output(raw, source)
  assert out.summary == "Found 1 issue"
  assert out.hint_answers == [HintAnswer("Thread safe?", "Yes.")]
  assert out.takeaways == ["Auth now mandatory"]
  assert list.length(out.findings) == 1

  let assert [f] = out.findings
  assert f.location == CodeLocation("src/auth.gleam", 12, 12)
  assert f.severity == Critical
  assert f.impact == High
  assert f.likelihood == Medium
  assert f.rationale == ""
  assert f.title == "Missing auth {check}"
  assert f.suggestion == Some("verify(req)")
  assert f.sources == [source]
}

pub fn decode_facet_output_rejects_error_payloads_and_invalid_findings_test() {
  let source = RunnerSource(Cli("codex"), "o3", Security)
  assert codec.decode_facet_output("no json here", source)
    == Error("No JSON object found in runner output")

  assert case
    codec.decode_facet_output("{\"error\":\"rate_limited\"}", source)
  {
    Error(_) -> True
    Ok(_) -> False
  }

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
      [],
    )

  let summary_decoder = {
    use bar <- decode.field("bar", decode.string)
    use status <- decode.subfield(["verdict", "status"], decode.string)
    use reasons <- decode.subfield(
      ["verdict", "reasons"],
      decode.list(decode.string),
    )
    use finding_titles <- decode.field(
      "findings",
      decode.list(decode.at(["title"], decode.string)),
    )
    use snippet_paths <- decode.field(
      "snippets",
      decode.list(decode.at(["path"], decode.string)),
    )
    use takeaways <- decode.field("takeaways", decode.list(decode.string))
    use failures <- decode.field(
      "failures",
      decode.list(decode.at(["reason"], decode.string)),
    )
    decode.success(#(
      bar,
      status,
      reasons,
      finding_titles,
      snippet_paths,
      takeaways,
      failures,
    ))
  }

  let assert Ok(parsed) = json.parse(encoded, summary_decoder)
  assert parsed
    == #(
      "strict",
      "blocked",
      ["[critical/security] src/a.gleam:5 - Leak"],
      ["Leak"],
      ["src/a.gleam"],
      ["Secrets must not log"],
      [],
    )

  let incomplete_json =
    codec.encode_review_json([], review.Ready, Strict, [], [], [], [
      #(source, "Facet timed out"),
    ])
  let assert Ok(incomplete_parsed) =
    json.parse(incomplete_json, summary_decoder)
  assert incomplete_parsed.1 == "incomplete"
  assert incomplete_parsed.6 == ["Facet timed out"]

  let ids = ["src/a.gleam:5:security:leak", "src/b.gleam:2:sloppiness:dead"]
  let assert Ok(decoded_ids) =
    ids
    |> codec.encode_settled_ids
    |> codec.decode_settled_ids
  assert decoded_ids == ids
}
