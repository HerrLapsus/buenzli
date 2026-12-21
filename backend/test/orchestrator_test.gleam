import buenzli/orchestrator.{OrchestratorConfig}
import buenzli/review.{Architecture, Critical, Performance, Security}
import buenzli/runner.{ClaudeCli, OpenAiApi}
import gleam/erlang/process
import gleam/list
import gleam/option.{Some}
import gleam/string

pub fn orchestrator_runs_facets_across_models_and_merges_findings_test() {
  let config =
    OrchestratorConfig(
      facets: [Security, Performance],
      runners: [
        ClaudeCli(Some("opus")),
        OpenAiApi("gpt-4.1", "OPENAI_API_KEY", "https://api.openai.com"),
      ],
      max_concurrency: 2,
      timeout_ms: 2000,
    )

  let result =
    orchestrator.run(
      config,
      fn(facet) { "prompt-" <> review.facet_label(facet) },
      fn(spec, facet, _prompt) {
        case spec, facet {
          ClaudeCli(_), Security ->
            Ok(
              "{\"summary\":\"Claude sec\",\"findings\":[{\"path\":\"src/auth.gleam\",\"start_line\":10,\"end_line\":12,\"severity\":\"major\",\"title\":\"Missing auth check\"}]}",
            )
          OpenAiApi(_, _, _), Security ->
            Ok(
              "{\"summary\":\"OpenAI sec\",\"findings\":[{\"path\":\"src/auth.gleam\",\"start_line\":11,\"end_line\":13,\"severity\":\"critical\",\"title\":\"Auth bypass\"}],\"takeaways\":[\"First rule\",\"Second rule\"]}",
            )
          _, Performance -> Ok("{\"summary\":\"Perf clean\",\"findings\":[]}")
          _, _ -> Ok("{\"findings\":[]}")
        }
      },
    )

  assert result.failures == []
  assert list.length(result.findings) == 1
  let assert [finding] = result.findings
  assert finding.severity == Critical
  assert list.length(finding.sources) == 2
  assert result.takeaways == ["First rule", "Second rule"]
}

pub fn orchestrator_isolates_timeouts_and_worker_crashes_without_secret_leaks_test() {
  let config =
    OrchestratorConfig(
      facets: [Security, Performance, Architecture],
      runners: [ClaudeCli(Some("sonnet"))],
      max_concurrency: 3,
      timeout_ms: 100,
    )

  let result =
    orchestrator.run(config, fn(_) { "p" }, fn(_spec, facet, _prompt) {
      case facet {
        Security -> {
          process.sleep(400)
          Ok("{\"findings\":[]}")
        }
        Architecture -> panic as "SUPER_SECRET_KEY_12345"
        Performance ->
          Ok(
            "{\"summary\":\"Fast\",\"findings\":[{\"path\":\"src/db.gleam\",\"start_line\":4,\"severity\":\"minor\",\"title\":\"Extra query\"}]}",
          )
        _ -> Ok("{\"findings\":[]}")
      }
    })

  assert list.length(result.findings) == 1
  assert list.length(result.failures) == 2
  assert list.all(result.failures, fn(entry) {
    let #(_, msg) = entry
    !string.contains(msg, "SUPER_SECRET_KEY_12345")
  })
  assert list.any(result.failures, fn(entry) {
    let #(src, msg) = entry
    src.facet == Security && msg == "Facet timed out"
  })
  assert list.any(result.failures, fn(entry) {
    let #(src, msg) = entry
    src.facet == Architecture && msg == "Worker process crashed unexpectedly"
  })
}
