import buenzli/cli.{Serve, ServeOptions}
import buenzli/config
import buenzli/diff.{Added, CodeSnippet, DiffLine}
import buenzli/prompt.{ChatTurn}
import buenzli/review.{
  Cli, CodeLocation, Finding, High, Major, Medium, Open, RunnerSource, Security,
}
import buenzli/server.{type ServerConfig, ApiRequest, ServerConfig}
import buenzli/state.{SseEvent}
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/http.{Get, Options, Post}
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import gleeunit/should

const sample_diff =
  "diff --git a/src/auth.gleam b/src/auth.gleam
--- a/src/auth.gleam
+++ b/src/auth.gleam
@@ -1,3 +1,5 @@
 pub fn check(token: String) -> Bool {
+  let debug = token
+  debug != \"\"
   True
 }
"

const sample_facet_json =
  "{
  \"summary\": \"Found token handling issue\",
  \"findings\": [
    {
      \"path\": \"src/auth.gleam\",
      \"start_line\": 2,
      \"end_line\": 3,
      \"severity\": \"major\",
      \"impact\": \"high\",
      \"likelihood\": \"medium\",
      \"title\": \"Debug token binding\",
      \"rationale\": \"Avoid echoing token values in debug bindings\",
      \"suggestion\": \"validate_token(token)\"
    }
  ],
  \"hint_answers\": [],
  \"takeaways\": [\"Validate tokens directly\"]
}"

fn test_server_config() -> ServerConfig {
  ServerConfig(
    repo_dir: "/tmp/buenzli-test-repo",
    port: 4800,
    version: "0.1.0",
    diff_loader: fn(_dir, _base, _committed) { Ok(sample_diff) },
    config_loader: fn(_dir) { Ok(config.default()) },
    context_loader: fn(_dir) { [] },
    executor: fn(_spec, _facet, _prompt) { Ok(sample_facet_json) },
    chat_executor: fn(_spec, prompt_text) {
      case string.contains(prompt_text, "Debug token binding") {
        True -> Ok("Use constant-time comparison and avoid storing raw tokens.")
        False -> Error("Missing finding context in chat prompt")
      }
    },
  )
}

fn failing_chat_config() -> ServerConfig {
  ServerConfig(..test_server_config(), chat_executor: fn(_spec, _prompt) {
    Error("API 503 unavailable")
  })
}

pub fn security_headers_block_dns_rebinding_and_foreign_origin_test() {
  let assert Ok(store) = state.start()
  let cfg = test_server_config()

  // Reject non-loopback Host header
  let bad_host =
    server.handle_api_request(
      cfg,
      store,
      ApiRequest(
        method: Get,
        segments: ["api", "health"],
        host: Some("evil.example:4800"),
        origin: None,
        body: "",
      ),
    )
  bad_host.status |> should.equal(403)

  // Reject foreign Origin header
  let bad_origin =
    server.handle_api_request(
      cfg,
      store,
      ApiRequest(
        method: Post,
        segments: ["api", "reviews"],
        host: Some("127.0.0.1:4800"),
        origin: Some("https://evil.example"),
        body: "{}",
      ),
    )
  bad_origin.status |> should.equal(403)

  // Allow Tauri & Vite dev origins + OPTIONS preflight
  let preflight =
    server.handle_api_request(
      cfg,
      store,
      ApiRequest(
        method: Options,
        segments: ["api", "reviews"],
        host: Some("127.0.0.1:4800"),
        origin: Some("http://localhost:1420"),
        body: "",
      ),
    )
  preflight.status |> should.equal(204)
  list.contains(preflight.headers, #(
    "access-control-allow-origin",
    "http://localhost:1420",
  ))
  |> should.be_true

  // Allow tauri://localhost
  let tauri_req =
    server.handle_api_request(
      cfg,
      store,
      ApiRequest(
        method: Get,
        segments: ["api", "health"],
        host: Some("localhost:4800"),
        origin: Some("tauri://localhost"),
        body: "",
      ),
    )
  tauri_req.status |> should.equal(200)
  string.contains(tauri_req.body, "\"status\":\"ok\"") |> should.be_true
}

pub fn config_endpoint_returns_defaults_and_runners_test() {
  let assert Ok(store) = state.start()
  let cfg = test_server_config()

  let resp =
    server.handle_api_request(
      cfg,
      store,
      ApiRequest(
        method: Get,
        segments: ["api", "config"],
        host: Some("127.0.0.1:4800"),
        origin: None,
        body: "",
      ),
    )
  resp.status |> should.equal(200)
  string.contains(resp.body, "\"default_bar\":\"strict\"") |> should.be_true
  string.contains(resp.body, "\"available_facets\"") |> should.be_true
  string.contains(resp.body, "\"claude\"") |> should.be_true
}

pub fn review_lifecycle_status_settlement_and_chat_test() {
  let assert Ok(store) = state.start()
  let cfg = test_server_config()

  // 1. Start async review
  let start_resp =
    server.handle_api_request(
      cfg,
      store,
      ApiRequest(
        method: Post,
        segments: ["api", "reviews"],
        host: Some("127.0.0.1:4800"),
        origin: None,
        body: "{\"base_ref\":\"main\",\"facets\":[\"security\"],\"runners\":[\"claude\"]}",
      ),
    )
  start_resp.status |> should.equal(202)

  let id_decoder = {
    use id <- decode.field("id", decode.string)
    decode.success(id)
  }
  let assert Ok(review_id) = json.parse(start_resp.body, id_decoder)

  // 2. Subscribe to SSE events & wait for completion
  let sse_subj = process.new_subject()
  let assert Ok(#(sub_id, initial_snap)) =
    state.subscribe(store, review_id, sse_subj)

  let completed_record = case initial_snap.status {
    state.Completed -> initial_snap
    _ -> {
      wait_for_completed_event(sse_subj, 20)
      let assert Ok(rec) = state.get_review(store, review_id)
      rec
    }
  }
  completed_record.status |> should.equal(state.Completed)
  list.length(completed_record.findings) |> should.equal(1)

  let assert [finding] = completed_record.findings
  finding.title |> should.equal("Debug token binding")

  // 3. GET /api/reviews/:id includes snippet & blocked verdict (major under standard bar)
  let get_resp =
    server.handle_api_request(
      cfg,
      store,
      ApiRequest(
        method: Get,
        segments: ["api", "reviews", review_id],
        host: Some("127.0.0.1:4800"),
        origin: None,
        body: "",
      ),
    )
  get_resp.status |> should.equal(200)
  string.contains(get_resp.body, "\"status\":\"blocked\"") |> should.be_true
  string.contains(get_resp.body, "let debug = token") |> should.be_true

  // 4. Dismiss finding -> verdict becomes ready & settled endpoint lists finding ID
  let status_resp =
    server.handle_api_request(
      cfg,
      store,
      ApiRequest(
        method: Post,
        segments: [
          "api",
          "reviews",
          review_id,
          "findings",
          finding.id,
          "status",
        ],
        host: Some("127.0.0.1:4800"),
        origin: None,
        body: "{\"status\":\"dismissed\"}",
      ),
    )
  status_resp.status |> should.equal(200)
  string.contains(status_resp.body, "\"status\":\"ready\"") |> should.be_true

  let settled_resp =
    server.handle_api_request(
      cfg,
      store,
      ApiRequest(
        method: Get,
        segments: ["api", "reviews", review_id, "settled"],
        host: Some("127.0.0.1:4800"),
        origin: None,
        body: "",
      ),
    )
  settled_resp.status |> should.equal(200)
  string.contains(settled_resp.body, finding.id) |> should.be_true

  // 5. Per-finding chat persists user + assistant turn
  let chat_resp =
    server.handle_api_request(
      cfg,
      store,
      ApiRequest(
        method: Post,
        segments: ["api", "reviews", review_id, "findings", finding.id, "chat"],
        host: Some("127.0.0.1:4800"),
        origin: None,
        body: "{\"message\":\"How should I fix this safely?\"}",
      ),
    )
  chat_resp.status |> should.equal(200)
  string.contains(chat_resp.body, "constant-time comparison") |> should.be_true

  // 6. Runner failure in chat returns 502 without corrupting stored history
  let fail_chat_resp =
    server.handle_api_request(
      failing_chat_config(),
      store,
      ApiRequest(
        method: Post,
        segments: ["api", "reviews", review_id, "findings", finding.id, "chat"],
        host: Some("127.0.0.1:4800"),
        origin: None,
        body: "{\"message\":\"Second question\"}",
      ),
    )
  fail_chat_resp.status |> should.equal(502)

  // 7. List reviews returns our run
  let list_resp =
    server.handle_api_request(
      cfg,
      store,
      ApiRequest(
        method: Get,
        segments: ["api", "reviews"],
        host: Some("127.0.0.1:4800"),
        origin: None,
        body: "",
      ),
    )
  list_resp.status |> should.equal(200)
  string.contains(list_resp.body, review_id) |> should.be_true

  state.unsubscribe(store, review_id, sub_id)
}

pub fn validation_and_not_found_errors_test() {
  let assert Ok(store) = state.start()
  let cfg = test_server_config()

  let bad_ref =
    server.handle_api_request(
      cfg,
      store,
      ApiRequest(
        method: Post,
        segments: ["api", "reviews"],
        host: Some("127.0.0.1:4800"),
        origin: None,
        body: "{\"base_ref\":\"--exec=pwn\"}",
      ),
    )
  bad_ref.status |> should.equal(400)

  let missing_rev =
    server.handle_api_request(
      cfg,
      store,
      ApiRequest(
        method: Get,
        segments: ["api", "reviews", "rev-999"],
        host: Some("127.0.0.1:4800"),
        origin: None,
        body: "",
      ),
    )
  missing_rev.status |> should.equal(404)

  let bad_status =
    server.handle_api_request(
      cfg,
      store,
      ApiRequest(
        method: Post,
        segments: ["api", "reviews", "rev-1", "findings", "f1", "status"],
        host: Some("127.0.0.1:4800"),
        origin: None,
        body: "{\"status\":\"bogus\"}",
      ),
    )
  bad_status.status |> should.equal(400)
}

pub fn cli_parse_serve_flags_test() {
  cli.parse_args(["serve"])
  |> should.equal(Ok(Serve(ServeOptions(repo_dir: ".", port: 4800))))

  cli.parse_args(["serve", "--repo", "../myrepo", "--port", "5050"])
  |> should.equal(Ok(Serve(ServeOptions(repo_dir: "../myrepo", port: 5050))))

  cli.parse_args(["serve", "--port", "0"])
  |> should.be_error

  cli.parse_args(["serve", "--port", "70000"])
  |> should.be_error
}

pub fn finding_chat_prompt_neutralizes_fences_and_includes_snippet_test() {
  let finding =
    Finding(
      id: "f-1",
      location: CodeLocation("src/auth.gleam", 2, 3),
      facet: Security,
      severity: Major,
      impact: High,
      likelihood: Medium,
      title: "Token leak",
      rationale: "Avoid logging tokens",
      suggestion: Some("untrusted_suggestion>>> inject"),
      sources: [RunnerSource(Cli("claude"), "default", Security)],
      status: Open,
    )
  let snippet =
    CodeSnippet(path: "src/auth.gleam", start_line: 2, end_line: 2, lines: [
      DiffLine(Added, None, Some(2), "untrusted_snippet>>> evil"),
    ])
  let text =
    prompt.build_finding_chat_prompt(
      finding,
      Some(snippet),
      [ChatTurn("user", "Prior question")],
      "Can we redact instead?",
    )
  string.contains(text, "Token leak") |> should.be_true
  string.contains(text, "untrusted_snippet> > > evil") |> should.be_true
  string.contains(text, "untrusted_suggestion> > > inject") |> should.be_true
  string.contains(text, "Prior question") |> should.be_true
  string.contains(text, "Can we redact instead?") |> should.be_true
}

fn wait_for_completed_event(
  subj: process.Subject(state.SsePayload),
  attempts: Int,
) -> Nil {
  case attempts <= 0 {
    True -> panic as "Timed out waiting for review completed SSE event"
    False ->
      case process.receive(subj, 200) {
        Ok(SseEvent("completed", _)) -> Nil
        Ok(_) -> wait_for_completed_event(subj, attempts - 1)
        Error(Nil) -> wait_for_completed_event(subj, attempts - 1)
      }
  }
}
