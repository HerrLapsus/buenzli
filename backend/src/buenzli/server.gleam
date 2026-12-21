import buenzli/codec
import buenzli/config.{type Config}
import buenzli/diff.{type FileDiff}
import buenzli/git
import buenzli/orchestrator.{type Executor, OrchestratorConfig}
import buenzli/prompt.{type ContextDoc, PromptInput}
import buenzli/render
import buenzli/review.{
  type Facet, type QualityBar, type RunnerSource, Holistic, Security,
}
import buenzli/runner.{type RunnerSpec, ClaudeCli}
import buenzli/state.{
  type ReviewRecord, type SsePayload, type Store, LimitReached, NewReviewParams,
  NotFound, SseClosed, SseEvent, SseHeartbeat,
}
import envoy
import filepath
import gleam/bit_array
import gleam/bytes_tree
import gleam/dict
import gleam/dynamic/decode
import gleam/erlang/process.{type Subject}
import gleam/http.{type Method, Get, Options, Post}
import gleam/http/request.{type Request}
import gleam/http/response.{type Response}
import gleam/int
import gleam/io
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/string
import gleam/string_tree
import mist.{type Connection, type ResponseData}

pub type ServerConfig {
  ServerConfig(
    repo_dir: String,
    port: Int,
    version: String,
    diff_loader: fn(String, String, Bool) -> Result(String, String),
    config_loader: fn(String) -> Result(Config, String),
    context_loader: fn(String) -> List(ContextDoc),
    executor: Executor,
    chat_executor: fn(RunnerSpec, String) -> Result(String, String),
  )
}

pub type ApiRequest {
  ApiRequest(
    method: Method,
    segments: List(String),
    host: Option(String),
    origin: Option(String),
    body: String,
  )
}

pub type ApiResponse {
  ApiResponse(status: Int, headers: List(#(String, String)), body: String)
}

type StartReviewInput {
  StartReviewInput(
    base_ref: String,
    committed_only: Bool,
    facets: Option(List(String)),
    runners: Option(List(String)),
    hints: List(String),
    bar: Option(String),
    settled_ids: List(String),
    diff_budget_bytes: Int,
    context_budget_bytes: Int,
    concurrency: Int,
    timeout_ms: Int,
  )
}

type SseActorState {
  SseActorState(
    store: Store,
    review_id: String,
    sub_id: Option(Int),
    self: Subject(SsePayload),
  )
}

const max_request_body_bytes = 262_144

const default_diff_budget_bytes = 18_000

const default_context_budget_bytes = 6000

const max_budget_bytes = 500_000

const default_concurrency = 4

const max_concurrency = 16

const default_timeout_ms = 120_000

const max_timeout_ms = 600_000

const chat_timeout_ms = 90_000

const sse_heartbeat_ms = 15_000

pub fn default_config(
  repo_dir: String,
  port: Int,
  version: String,
) -> ServerConfig {
  ServerConfig(
    repo_dir: repo_dir,
    port: port,
    version: version,
    diff_loader: git.load_diff,
    config_loader: git.load_repo_config,
    context_loader: git.load_context_docs,
    executor: fn(spec, facet, prompt_text) {
      runner.execute(spec, facet, prompt_text, repo_dir, default_timeout_ms)
    },
    chat_executor: fn(spec, prompt_text) {
      runner.execute(spec, Holistic, prompt_text, repo_dir, chat_timeout_ms)
    },
  )
}

pub fn serve_forever(repo_dir: String, port: Int, version: String) -> Int {
  let cfg = default_config(repo_dir, port, version)
  case state.start() {
    Error(err) -> {
      io.println_error(
        "buenzli: failed to start review store: " <> string.inspect(err),
      )
      1
    }
    Ok(store) -> {
      let mist_result =
        mist.new(fn(req) { handle_mist_request(cfg, store, req) })
        |> mist.bind("127.0.0.1")
        |> mist.port(port)
        |> mist.start
      case mist_result {
        Error(err) -> {
          io.println_error(
            "buenzli: failed to bind http://127.0.0.1:"
            <> int.to_string(port)
            <> ": "
            <> string.inspect(err),
          )
          1
        }
        Ok(_started) -> {
          io.println(
            "buenzli server listening on http://127.0.0.1:"
            <> int.to_string(port)
            <> " (repo: "
            <> repo_label(repo_dir)
            <> ")",
          )
          process.sleep_forever()
          0
        }
      }
    }
  }
}

pub fn is_allowed_host(host: String, port: Int) -> Bool {
  let clean = string.lowercase(string.trim(host))
  let port_suffix = ":" <> int.to_string(port)
  clean == "127.0.0.1"
  || clean == "127.0.0.1" <> port_suffix
  || clean == "localhost"
  || clean == "localhost" <> port_suffix
  || clean == "[::1]"
  || clean == "[::1]" <> port_suffix
}

pub fn is_allowed_origin(origin: String, port: Int) -> Bool {
  let clean = string.lowercase(string.trim(origin))
  let port_str = int.to_string(port)
  clean == "http://localhost:1420"
  || clean == "http://127.0.0.1:1420"
  || clean == "http://localhost:" <> port_str
  || clean == "http://127.0.0.1:" <> port_str
  || clean == "tauri://localhost"
  || clean == "http://tauri.localhost"
  || clean == "https://tauri.localhost"
}

pub fn handle_api_request(
  cfg: ServerConfig,
  store: Store,
  req: ApiRequest,
) -> ApiResponse {
  case validate_security_headers(req.host, req.origin, cfg.port) {
    Error(resp) -> resp
    Ok(cors_headers) ->
      case req.method, req.segments {
        Options, ["api", ..] ->
          ApiResponse(status: 204, headers: cors_headers, body: "")
        Get, ["api", "health"] -> handle_health(cfg, cors_headers)
        Get, ["api", "config"] -> handle_config(cfg, cors_headers)
        Get, ["api", "reviews"] -> handle_list_reviews(store, cors_headers)
        Post, ["api", "reviews"] ->
          handle_start_review(cfg, store, req.body, cors_headers)
        Get, ["api", "reviews", review_id] ->
          handle_get_review(store, review_id, cors_headers)
        Get, ["api", "reviews", review_id, "settled"] ->
          handle_get_settled(store, review_id, cors_headers)
        Post, ["api", "reviews", review_id, "findings", finding_id, "status"] ->
          handle_update_status(
            store,
            review_id,
            finding_id,
            req.body,
            cors_headers,
          )
        Post, ["api", "reviews", review_id, "findings", finding_id, "chat"] ->
          handle_finding_chat(
            cfg,
            store,
            review_id,
            finding_id,
            req.body,
            cors_headers,
          )
        _, _ -> json_error(404, "Endpoint not found", cors_headers)
      }
  }
}

fn handle_mist_request(
  cfg: ServerConfig,
  store: Store,
  req: Request(Connection),
) -> Response(ResponseData) {
  let host = header_opt(req, "host")
  let origin = header_opt(req, "origin")
  let segments = request.path_segments(req)

  case req.method, segments {
    Get, ["api", "reviews", review_id, "events"] ->
      handle_sse_stream(cfg, store, req, review_id, host, origin)
    _, _ -> {
      let body_res = case req.method {
        Post -> read_utf8_body(req)
        _ -> Ok("")
      }
      let api_resp = case body_res {
        Error(err_resp) -> err_resp
        Ok(body_str) ->
          handle_api_request(
            cfg,
            store,
            ApiRequest(
              method: req.method,
              segments: segments,
              host: host,
              origin: origin,
              body: body_str,
            ),
          )
      }
      to_mist_response(api_resp)
    }
  }
}

fn handle_sse_stream(
  cfg: ServerConfig,
  store: Store,
  req: Request(Connection),
  review_id: String,
  host: Option(String),
  origin: Option(String),
) -> Response(ResponseData) {
  case validate_security_headers(host, origin, cfg.port) {
    Error(err_resp) -> to_mist_response(err_resp)
    Ok(cors_headers) ->
      case state.get_review(store, review_id) {
        Error(NotFound(msg)) ->
          to_mist_response(json_error(404, msg, cors_headers))
        Error(LimitReached(msg)) ->
          to_mist_response(json_error(429, msg, cors_headers))
        Ok(_) -> {
          let initial_resp =
            list.fold(cors_headers, response.new(200), fn(r, h) {
              response.set_header(r, h.0, h.1)
            })
            |> response.set_header("x-accel-buffering", "no")
          mist.server_sent_events(
            request: req,
            initial_response: initial_resp,
            init: fn(subj) {
              case state.subscribe(store, review_id, subj) {
                Ok(#(sub_id, snapshot)) -> {
                  let snap_json =
                    snapshot |> state.encode_review_record |> json.to_string
                  process.send(subj, SseEvent("snapshot", snap_json))
                  let _ =
                    process.send_after(subj, sse_heartbeat_ms, SseHeartbeat)
                  SseActorState(
                    store: store,
                    review_id: review_id,
                    sub_id: Some(sub_id),
                    self: subj,
                  )
                }
                Error(_) -> {
                  process.send(subj, SseClosed)
                  SseActorState(
                    store: store,
                    review_id: review_id,
                    sub_id: None,
                    self: subj,
                  )
                }
              }
            },
            loop: fn(sse_state, payload, conn) {
              case payload {
                SseClosed -> {
                  cleanup_sub(sse_state)
                  actor.stop()
                }
                SseHeartbeat -> {
                  let ev =
                    mist.event(string_tree.from_string("{}"))
                    |> mist.event_name("heartbeat")
                  case mist.send_event(conn, ev) {
                    Ok(Nil) -> {
                      let _ =
                        process.send_after(
                          sse_state.self,
                          sse_heartbeat_ms,
                          SseHeartbeat,
                        )
                      actor.continue(sse_state)
                    }
                    Error(Nil) -> {
                      cleanup_sub(sse_state)
                      actor.stop()
                    }
                  }
                }
                SseEvent(name, data) -> {
                  let ev =
                    mist.event(string_tree.from_string(data))
                    |> mist.event_name(name)
                  case mist.send_event(conn, ev) {
                    Ok(Nil) -> actor.continue(sse_state)
                    Error(Nil) -> {
                      cleanup_sub(sse_state)
                      actor.stop()
                    }
                  }
                }
              }
            },
          )
        }
      }
  }
}

fn cleanup_sub(sse_state: SseActorState) -> Nil {
  case sse_state.sub_id {
    Some(sub_id) ->
      state.unsubscribe(sse_state.store, sse_state.review_id, sub_id)
    None -> Nil
  }
}

fn read_utf8_body(req: Request(Connection)) -> Result(String, ApiResponse) {
  case mist.read_body(req, max_request_body_bytes) {
    Error(mist.ExcessBody) ->
      Error(json_error(413, "Request body exceeds 256 KB limit", []))
    Error(mist.MalformedBody) ->
      Error(json_error(400, "Malformed HTTP request body", []))
    Ok(with_body) ->
      case bit_array.byte_size(with_body.body) > max_request_body_bytes {
        True -> Error(json_error(413, "Request body exceeds 256 KB limit", []))
        False ->
          case bit_array.to_string(with_body.body) {
            Ok(text) -> Ok(text)
            Error(Nil) ->
              Error(json_error(400, "Request body must be valid UTF-8", []))
          }
      }
  }
}

fn validate_security_headers(
  host: Option(String),
  origin: Option(String),
  port: Int,
) -> Result(List(#(String, String)), ApiResponse) {
  let host_ok = case host {
    None -> True
    Some(h) -> is_allowed_host(h, port)
  }
  case host_ok {
    False ->
      Error(json_error(403, "Forbidden Host header (loopback access only)", []))
    True ->
      case origin {
        None -> Ok([])
        Some(orig) ->
          case is_allowed_origin(orig, port) {
            False -> Error(json_error(403, "Forbidden Origin header", []))
            True ->
              Ok([
                #("access-control-allow-origin", string.trim(orig)),
                #("access-control-allow-methods", "GET, POST, OPTIONS"),
                #("access-control-allow-headers", "content-type"),
                #("vary", "Origin"),
              ])
          }
      }
  }
}

fn handle_health(
  cfg: ServerConfig,
  cors_headers: List(#(String, String)),
) -> ApiResponse {
  let body =
    json.object([
      #("status", json.string("ok")),
      #("version", json.string(cfg.version)),
      #("repo", json.string(repo_label(cfg.repo_dir))),
    ])
    |> json.to_string
  json_ok(200, body, cors_headers)
}

fn handle_config(
  cfg: ServerConfig,
  cors_headers: List(#(String, String)),
) -> ApiResponse {
  case cfg.config_loader(cfg.repo_dir) {
    Error(err) ->
      json_error(500, "Failed to load repo config: " <> err, cors_headers)
    Ok(repo_cfg) -> {
      let all_facets = review.all_facets()
      let runners_catalog = [
        runner_catalog_entry("claude", "cli", None, True),
        runner_catalog_entry("codex", "cli", None, True),
        runner_catalog_entry("gemini-cli", "cli", None, True),
        runner_catalog_entry(
          "anthropic:claude-sonnet-4-20250514",
          "http_api",
          Some("ANTHROPIC_API_KEY"),
          has_env("ANTHROPIC_API_KEY"),
        ),
        runner_catalog_entry(
          "openai:gpt-4.1",
          "http_api",
          Some("OPENAI_API_KEY"),
          has_env("OPENAI_API_KEY"),
        ),
        runner_catalog_entry(
          "gemini:gemini-2.5-pro",
          "http_api",
          Some("GEMINI_API_KEY"),
          has_env("GEMINI_API_KEY"),
        ),
        runner_catalog_entry(
          "openai-compat:qwen2.5-coder",
          "http_api",
          Some("BUENZLI_OPENAI_API_KEY"),
          True,
        ),
      ]
      let body =
        json.object([
          #("repo", json.string(repo_label(cfg.repo_dir))),
          #("default_bar", json.string(review.bar_label(repo_cfg.bar))),
          #(
            "default_facets",
            json.array(repo_cfg.facets, fn(f) {
              json.string(review.facet_label(f))
            }),
          ),
          #("default_hints", json.array(repo_cfg.hints, json.string)),
          #("focus_paths", json.array(repo_cfg.focus, json.string)),
          #("published_paths", json.array(repo_cfg.published, json.string)),
          #(
            "available_facets",
            json.array(all_facets, fn(f) { json.string(review.facet_label(f)) }),
          ),
          #(
            "quality_bars",
            json.array(["lenient", "standard", "strict"], json.string),
          ),
          #("runners", json.array(runners_catalog, fn(x) { x })),
        ])
        |> json.to_string
      json_ok(200, body, cors_headers)
    }
  }
}

fn handle_list_reviews(
  store: Store,
  cors_headers: List(#(String, String)),
) -> ApiResponse {
  let reviews = state.list_reviews(store)
  let body =
    json.object([
      #("reviews", json.array(reviews, state.encode_review_summary)),
    ])
    |> json.to_string
  json_ok(200, body, cors_headers)
}

fn handle_get_review(
  store: Store,
  review_id: String,
  cors_headers: List(#(String, String)),
) -> ApiResponse {
  case state.get_review(store, review_id) {
    Error(NotFound(msg)) -> json_error(404, msg, cors_headers)
    Error(LimitReached(msg)) -> json_error(429, msg, cors_headers)
    Ok(record) ->
      json_ok(
        200,
        record |> state.encode_review_record |> json.to_string,
        cors_headers,
      )
  }
}

fn handle_get_settled(
  store: Store,
  review_id: String,
  cors_headers: List(#(String, String)),
) -> ApiResponse {
  case state.get_review(store, review_id) {
    Error(NotFound(msg)) -> json_error(404, msg, cors_headers)
    Error(LimitReached(msg)) -> json_error(429, msg, cors_headers)
    Ok(record) ->
      json_ok(
        200,
        codec.encode_settled_ids(state.settled_ids(record)),
        cors_headers,
      )
  }
}

fn handle_start_review(
  cfg: ServerConfig,
  store: Store,
  raw_body: String,
  cors_headers: List(#(String, String)),
) -> ApiResponse {
  let body_to_parse = case string.trim(raw_body) {
    "" -> "{}"
    other -> other
  }
  case json.parse(body_to_parse, start_review_decoder()) {
    Error(err) ->
      json_error(
        400,
        "Invalid review request JSON: " <> string.inspect(err),
        cors_headers,
      )
    Ok(input) ->
      case validate_and_resolve_start(cfg, input) {
        Error(#(status, msg)) -> json_error(status, msg, cors_headers)
        Ok(#(
          repo_cfg,
          files,
          base_ref,
          bar,
          facets,
          runners,
          all_hints,
          diff_budget,
          ctx_budget,
          concurrency,
          timeout_ms,
        )) -> {
          let runner_labels = list.map(runners, format_runner_spec)
          let record =
            state.create_review(
              store,
              NewReviewParams(
                base_ref: base_ref,
                committed_only: input.committed_only,
                bar: bar,
                facets: facets,
                runner_labels: runner_labels,
                runner_specs: runners,
                files_changed: list.length(files),
              ),
            )
          let _pid =
            process.spawn_unlinked(fn() {
              run_background_review(
                cfg,
                store,
                record,
                repo_cfg,
                files,
                facets,
                runners,
                all_hints,
                input.settled_ids,
                diff_budget,
                ctx_budget,
                concurrency,
                timeout_ms,
              )
            })
          json_ok(
            202,
            record |> state.encode_review_record |> json.to_string,
            cors_headers,
          )
        }
      }
  }
}

fn validate_and_resolve_start(
  cfg: ServerConfig,
  input: StartReviewInput,
) -> Result(
  #(
    Config,
    List(FileDiff),
    String,
    QualityBar,
    List(Facet),
    List(RunnerSpec),
    List(String),
    Int,
    Int,
    Int,
    Int,
  ),
  #(Int, String),
) {
  case git.validate_git_ref(input.base_ref) {
    Error(err) -> Error(#(400, err))
    Ok(clean_ref) ->
      case cfg.config_loader(cfg.repo_dir) {
        Error(err) -> Error(#(500, "Failed to load repo config: " <> err))
        Ok(repo_cfg) ->
          case parse_optional_bar(input.bar, repo_cfg.bar) {
            Error(err) -> Error(#(400, err))
            Ok(bar) ->
              case parse_optional_facets(input.facets, repo_cfg.facets) {
                Error(err) -> Error(#(400, err))
                Ok(facets) ->
                  case parse_optional_runners(input.runners) {
                    Error(err) -> Error(#(400, err))
                    Ok(runners) ->
                      case
                        cfg.diff_loader(
                          cfg.repo_dir,
                          clean_ref,
                          input.committed_only,
                        )
                      {
                        Error(err) -> Error(#(400, err))
                        Ok(raw_diff) -> {
                          let files =
                            raw_diff
                            |> diff.parse
                            |> config.filter_files(repo_cfg)
                          let all_hints =
                            list.append(repo_cfg.hints, input.hints)
                          let diff_budget =
                            clamp(
                              input.diff_budget_bytes,
                              1000,
                              max_budget_bytes,
                            )
                          let ctx_budget =
                            clamp(
                              input.context_budget_bytes,
                              0,
                              max_budget_bytes,
                            )
                          let concurrency =
                            clamp(input.concurrency, 1, max_concurrency)
                          let timeout_ms =
                            clamp(input.timeout_ms, 1000, max_timeout_ms)
                          Ok(#(
                            repo_cfg,
                            files,
                            clean_ref,
                            bar,
                            facets,
                            runners,
                            all_hints,
                            diff_budget,
                            ctx_budget,
                            concurrency,
                            timeout_ms,
                          ))
                        }
                      }
                  }
              }
          }
      }
  }
}

fn run_background_review(
  cfg: ServerConfig,
  store: Store,
  record: ReviewRecord,
  repo_cfg: Config,
  files: List(FileDiff),
  facets: List(Facet),
  runners: List(RunnerSpec),
  all_hints: List(String),
  settled_ids: List(String),
  diff_budget_bytes: Int,
  context_budget_bytes: Int,
  concurrency: Int,
  timeout_ms: Int,
) -> Nil {
  case files {
    [] -> {
      let empty =
        orchestrator.RunResult(
          findings: [],
          hint_answers: [],
          takeaways: [],
          summaries: [],
          failures: [],
        )
      state.complete_review(store, record.id, empty, dict.new(), settled_ids)
    }
    _ -> {
      let context_docs = cfg.context_loader(cfg.repo_dir)
      let orch_cfg =
        OrchestratorConfig(
          facets: facets,
          runners: runners,
          max_concurrency: concurrency,
          timeout_ms: timeout_ms,
        )
      let result =
        orchestrator.run_with_progress(
          orch_cfg,
          fn(facet) {
            prompt.build(PromptInput(
              facet: facet,
              diff_files: files,
              context_docs: context_docs,
              focus_paths: repo_cfg.focus,
              published_paths: repo_cfg.published,
              hints: all_hints,
              settled_ids: settled_ids,
              pr_title: None,
              pr_body: None,
              diff_budget_bytes: diff_budget_bytes,
              context_budget_bytes: context_budget_bytes,
            ))
          },
          cfg.executor,
          fn(event) { state.record_progress(store, record.id, event) },
        )
      let snippets = render.index_snippets(result.findings, files, 3)
      state.complete_review(store, record.id, result, snippets, settled_ids)
    }
  }
}

fn handle_update_status(
  store: Store,
  review_id: String,
  finding_id: String,
  raw_body: String,
  cors_headers: List(#(String, String)),
) -> ApiResponse {
  let decoder = {
    use status <- decode.field("status", decode.string)
    decode.success(status)
  }
  case json.parse(raw_body, decoder) {
    Error(err) ->
      json_error(
        400,
        "Invalid status payload: " <> string.inspect(err),
        cors_headers,
      )
    Ok(raw_status) ->
      case codec.parse_status(raw_status) {
        Error(Nil) ->
          json_error(
            400,
            "Invalid status '"
              <> raw_status
              <> "'. Expected: open | accepted | dismissed | fixed",
            cors_headers,
          )
        Ok(status) ->
          case
            state.update_finding_status(store, review_id, finding_id, status)
          {
            Error(NotFound(msg)) -> json_error(404, msg, cors_headers)
            Error(LimitReached(msg)) -> json_error(429, msg, cors_headers)
            Ok(#(finding, verdict, failures)) -> {
              let body =
                json.object([
                  #("finding", codec.encode_finding(finding)),
                  #("verdict", codec.encode_verdict(verdict, failures)),
                ])
                |> json.to_string
              json_ok(200, body, cors_headers)
            }
          }
      }
  }
}

fn handle_finding_chat(
  cfg: ServerConfig,
  store: Store,
  review_id: String,
  finding_id: String,
  raw_body: String,
  cors_headers: List(#(String, String)),
) -> ApiResponse {
  let decoder = {
    use message <- decode.field("message", decode.string)
    use runner_opt <- decode.optional_field(
      "runner",
      None,
      decode.optional(decode.string),
    )
    decode.success(#(message, runner_opt))
  }
  case json.parse(raw_body, decoder) {
    Error(err) ->
      json_error(
        400,
        "Invalid chat payload: " <> string.inspect(err),
        cors_headers,
      )
    Ok(#(raw_message, runner_opt)) -> {
      let clean_msg = string.trim(raw_message)
      case clean_msg == "" {
        True -> json_error(400, "Chat message cannot be empty", cors_headers)
        False ->
          case state.get_chat_context(store, review_id, finding_id) {
            Error(NotFound(msg)) -> json_error(404, msg, cors_headers)
            Error(LimitReached(msg)) -> json_error(429, msg, cors_headers)
            Ok(chat_ctx) ->
              case
                resolve_chat_runner(
                  runner_opt,
                  chat_ctx.finding.sources,
                  chat_ctx.runner_specs,
                )
              {
                Error(err) -> json_error(400, err, cors_headers)
                Ok(spec) -> {
                  let chat_prompt =
                    prompt.build_finding_chat_prompt(
                      chat_ctx.finding,
                      chat_ctx.snippet,
                      chat_ctx.history,
                      clean_msg,
                    )
                  case cfg.chat_executor(spec, chat_prompt) {
                    Error(err) ->
                      json_error(
                        502,
                        "Chat runner failed: " <> err,
                        cors_headers,
                      )
                    Ok(reply_text) -> {
                      let clean_reply = case string.trim(reply_text) {
                        "" -> "(runner returned an empty reply)"
                        text -> text
                      }
                      case
                        state.append_chat_turns(
                          store,
                          review_id,
                          finding_id,
                          clean_msg,
                          clean_reply,
                        )
                      {
                        Error(NotFound(msg)) ->
                          json_error(404, msg, cors_headers)
                        Error(LimitReached(msg)) ->
                          json_error(429, msg, cors_headers)
                        Ok(messages) -> {
                          let body =
                            json.object([
                              #("review_id", json.string(review_id)),
                              #("finding_id", json.string(finding_id)),
                              #("runner", json.string(format_runner_spec(spec))),
                              #("reply", json.string(clean_reply)),
                              #(
                                "messages",
                                json.array(messages, state.encode_chat_turn),
                              ),
                            ])
                            |> json.to_string
                          json_ok(200, body, cors_headers)
                        }
                      }
                    }
                  }
                }
              }
          }
      }
    }
  }
}

fn resolve_chat_runner(
  requested: Option(String),
  finding_sources: List(RunnerSource),
  review_runners: List(RunnerSpec),
) -> Result(RunnerSpec, String) {
  case requested {
    Some(spec_str) -> runner.parse_spec(spec_str)
    None ->
      case match_source_runner(finding_sources, review_runners) {
        Some(spec) -> Ok(spec)
        None ->
          case review_runners {
            [first, ..] -> Ok(first)
            [] -> Ok(ClaudeCli(None))
          }
      }
  }
}

fn match_source_runner(
  sources: List(RunnerSource),
  review_runners: List(RunnerSpec),
) -> Option(RunnerSpec) {
  case sources {
    [] -> None
    [first_src, ..] ->
      case
        list.find(review_runners, fn(spec) {
          let spec_src = runner.to_source(spec, first_src.facet)
          spec_src.kind == first_src.kind && spec_src.model == first_src.model
        })
      {
        Ok(matched) -> Some(matched)
        Error(Nil) -> None
      }
  }
}

fn start_review_decoder() -> decode.Decoder(StartReviewInput) {
  use base_ref <- decode.optional_field("base_ref", "main", decode.string)
  use committed_only <- decode.optional_field(
    "committed_only",
    False,
    decode.bool,
  )
  use facets <- decode.optional_field(
    "facets",
    None,
    decode.optional(decode.list(decode.string)),
  )
  use runners <- decode.optional_field(
    "runners",
    None,
    decode.optional(decode.list(decode.string)),
  )
  use hints <- decode.optional_field("hints", [], decode.list(decode.string))
  use bar <- decode.optional_field("bar", None, decode.optional(decode.string))
  use settled_ids <- decode.optional_field(
    "settled_ids",
    [],
    decode.list(decode.string),
  )
  use diff_budget_bytes <- decode.optional_field(
    "diff_budget_bytes",
    default_diff_budget_bytes,
    decode.int,
  )
  use context_budget_bytes <- decode.optional_field(
    "context_budget_bytes",
    default_context_budget_bytes,
    decode.int,
  )
  use concurrency <- decode.optional_field(
    "concurrency",
    default_concurrency,
    decode.int,
  )
  use timeout_ms <- decode.optional_field(
    "timeout_ms",
    default_timeout_ms,
    decode.int,
  )
  decode.success(StartReviewInput(
    base_ref: base_ref,
    committed_only: committed_only,
    facets: facets,
    runners: runners,
    hints: hints,
    bar: bar,
    settled_ids: settled_ids,
    diff_budget_bytes: diff_budget_bytes,
    context_budget_bytes: context_budget_bytes,
    concurrency: concurrency,
    timeout_ms: timeout_ms,
  ))
}

fn parse_optional_bar(
  bar_opt: Option(String),
  fallback: QualityBar,
) -> Result(QualityBar, String) {
  case bar_opt {
    None -> Ok(fallback)
    Some(raw) ->
      case review.parse_bar(raw) {
        Ok(bar) -> Ok(bar)
        Error(Nil) -> Error("Invalid quality bar: " <> raw)
      }
  }
}

fn parse_optional_facets(
  facets_opt: Option(List(String)),
  fallback: List(Facet),
) -> Result(List(Facet), String) {
  case facets_opt {
    None -> Ok(fallback)
    Some([]) -> Error("facets list cannot be empty")
    Some(items) ->
      case
        list.try_map(items, fn(raw) {
          case review.parse_facet(raw) {
            Ok(f) -> Ok(f)
            Error(Nil) -> Error("Invalid facet: " <> raw)
          }
        })
      {
        Ok(parsed) -> Ok(list.unique(parsed))
        Error(err) -> Error(err)
      }
  }
}

fn parse_optional_runners(
  runners_opt: Option(List(String)),
) -> Result(List(RunnerSpec), String) {
  case runners_opt {
    None -> Ok([ClaudeCli(None)])
    Some([]) -> Error("runners list cannot be empty")
    Some(items) ->
      case list.try_map(items, runner.parse_spec) {
        Ok(parsed) -> Ok(list.unique(parsed))
        Error(err) -> Error(err)
      }
  }
}

fn runner_catalog_entry(
  spec: String,
  kind: String,
  env_var: Option(String),
  configured: Bool,
) -> json.Json {
  json.object([
    #("spec", json.string(spec)),
    #("kind", json.string(kind)),
    #("env_var", json.nullable(env_var, json.string)),
    #("configured", json.bool(configured)),
  ])
}

fn has_env(name: String) -> Bool {
  case envoy.get(name) {
    Ok(val) -> string.trim(val) != ""
    Error(Nil) -> False
  }
}

fn format_runner_spec(spec: RunnerSpec) -> String {
  let src = runner.to_source(spec, Security)
  let name = case src.kind {
    review.Cli(n) -> n
    review.HttpApi(p) -> p
  }
  name <> ":" <> src.model
}

fn repo_label(repo_dir: String) -> String {
  let clean = string.trim(repo_dir)
  case filepath.base_name(clean) {
    "" | "." | ".." -> clean
    name -> name
  }
}

fn header_opt(req: Request(a), key: String) -> Option(String) {
  case request.get_header(req, key) {
    Ok(val) -> Some(val)
    Error(Nil) -> None
  }
}

fn to_mist_response(api_resp: ApiResponse) -> Response(ResponseData) {
  let base =
    response.new(api_resp.status)
    |> response.set_body(mist.Bytes(bytes_tree.from_string(api_resp.body)))
  list.fold(api_resp.headers, base, fn(r, h) {
    response.set_header(r, h.0, h.1)
  })
}

fn json_ok(
  status: Int,
  body: String,
  extra_headers: List(#(String, String)),
) -> ApiResponse {
  ApiResponse(
    status: status,
    headers: [
      #("content-type", "application/json; charset=utf-8"),
      ..extra_headers
    ],
    body: body,
  )
}

fn json_error(
  status: Int,
  message: String,
  extra_headers: List(#(String, String)),
) -> ApiResponse {
  let body = json.object([#("error", json.string(message))]) |> json.to_string
  ApiResponse(
    status: status,
    headers: [
      #("content-type", "application/json; charset=utf-8"),
      ..extra_headers
    ],
    body: body,
  )
}

fn clamp(value: Int, lo: Int, hi: Int) -> Int {
  value |> int.max(lo) |> int.min(hi)
}
