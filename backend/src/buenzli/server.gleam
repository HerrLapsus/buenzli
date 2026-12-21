import buenzli/codec
import buenzli/config.{type Config}
import buenzli/diff.{type FileDiff}
import buenzli/git
import buenzli/github.{
  type PostMergeReport, type PostMergeTarget, type PrContext, type PrTarget,
}
import buenzli/orchestrator.{OrchestratorConfig}
import buenzli/prompt.{type ContextDoc, PromptInput}
import buenzli/render
import buenzli/review.{type Facet, type QualityBar, type RunnerSource, Holistic}
import buenzli/runner.{type RunnerCatalogEntry, type RunnerSpec, ClaudeCli}
import buenzli/state.{
  type ReviewRecord, type SsePayload, type Store, NewReviewParams, NotFound,
  SseClosed, SseEvent, SseHeartbeat, SseSnapshot, SubscribeNotFound,
  TooManyConcurrentReviews, TooManySubscribers,
}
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
import gleam/uri
import mist.{type Connection, type ResponseData}
import simplifile

pub type ServerConfig {
  ServerConfig(
    repo_dir: String,
    port: Int,
    version: String,
    repo_validator: fn(String) -> Result(String, String),
    diff_loader: fn(String, String, Bool) -> Result(String, String),
    pr_loader: fn(String, PrTarget) -> Result(PrContext, String),
    pr_commenter: fn(String, PrTarget, String) -> Result(String, String),
    post_merge_checker: fn(String, PostMergeTarget) ->
      Result(PostMergeReport, String),
    config_loader: fn(String) -> Result(Config, String),
    context_loader: fn(String) -> List(ContextDoc),
    catalog_loader: fn() -> List(RunnerCatalogEntry),
    executor: fn(String, RunnerSpec, Facet, String, Int) ->
      Result(String, String),
    chat_executor: fn(String, RunnerSpec, String) -> Result(String, String),
  )
}

pub type ApiRequest {
  ApiRequest(
    method: Method,
    segments: List(String),
    hosts: List(String),
    origins: List(String),
    body: String,
  )
}

pub type ApiResponse {
  ApiResponse(status: Int, headers: List(#(String, String)), body: String)
}

type StartReviewInput {
  StartReviewInput(
    base_ref: String,
    pr: Option(String),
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

const body_stream_chunk_bytes = 16_384

const default_diff_budget_bytes = 18_000

const default_context_budget_bytes = 6000

const max_budget_bytes = 500_000

const default_concurrency = 4

const max_concurrency = 16

const default_timeout_ms = 120_000

const max_timeout_ms = 600_000

const chat_timeout_ms = 90_000

const sse_heartbeat_ms = 15_000

fn has_control_char(text: String) -> Bool {
  text
  |> string.to_utf_codepoints
  |> list.any(fn(cp) {
    let code = string.utf_codepoint_to_int(cp)
    code < 32 || code == 127
  })
}

fn is_ascii_letter(cp: UtfCodepoint) -> Bool {
  let code = string.utf_codepoint_to_int(cp)
  { code >= 65 && code <= 90 } || { code >= 97 && code <= 122 }
}

/// Cross-platform absolute path check supporting POSIX (`/path`),
/// Windows drive-rooted (`C:\path`, `C:/path`), and Windows UNC (`\\server\share`) paths.
pub fn is_absolute_path(path: String) -> Bool {
  case filepath.is_absolute(path) || string.starts_with(path, "\\\\") {
    True -> True
    False ->
      case string.to_utf_codepoints(path) {
        [drive, colon, sep, ..] -> {
          let colon_code = string.utf_codepoint_to_int(colon)
          let sep_code = string.utf_codepoint_to_int(sep)
          is_ascii_letter(drive)
          && colon_code == 58
          && { sep_code == 47 || sep_code == 92 }
        }
        _ -> False
      }
  }
}

pub fn validate_repo_dir(raw_path: String) -> Result(String, String) {
  let clean = string.trim(raw_path)
  case clean == "" || has_control_char(clean) {
    True ->
      Error("Repository path cannot be empty or contain control characters")
    False ->
      case is_absolute_path(clean) {
        False -> Error("Repository path must be an absolute directory path")
        True ->
          case simplifile.is_directory(clean) {
            Ok(True) -> Ok(clean)
            _ ->
              Error(
                "Repository path does not exist or is not a directory: "
                <> clean,
              )
          }
      }
  }
}

pub fn default_config(
  repo_dir: String,
  port: Int,
  version: String,
) -> ServerConfig {
  ServerConfig(
    repo_dir: repo_dir,
    port: port,
    version: version,
    repo_validator: validate_repo_dir,
    diff_loader: git.load_diff,
    pr_loader: github.load_pr,
    pr_commenter: github.post_pr_comment,
    post_merge_checker: github.check_post_merge,
    config_loader: git.load_repo_config,
    context_loader: git.load_context_docs,
    catalog_loader: runner.catalog,
    executor: fn(active_repo, spec, facet, prompt_text, timeout_ms) {
      let inner_timeout = case timeout_ms > 1500 {
        True -> timeout_ms - 500
        False -> timeout_ms
      }
      runner.execute(spec, facet, prompt_text, active_repo, inner_timeout)
    },
    chat_executor: fn(active_repo, spec, prompt_text) {
      runner.execute(spec, Holistic, prompt_text, active_repo, chat_timeout_ms)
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
        |> mist.after_start(fn(_, _, _) { Nil })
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
  case validate_security_headers(req.hosts, req.origins, cfg.port) {
    Error(resp) -> resp
    Ok(cors_headers) ->
      case decode_segments(req.segments) {
        Error(msg) -> json_error(400, msg, cors_headers)
        Ok(decoded_segments) ->
          route_api_request(
            cfg,
            store,
            req.method,
            decoded_segments,
            req.body,
            cors_headers,
          )
      }
  }
}

fn route_api_request(
  cfg: ServerConfig,
  store: Store,
  method: Method,
  segments: List(String),
  body: String,
  cors_headers: List(#(String, String)),
) -> ApiResponse {
  case method, segments {
    Options, ["api", ..] ->
      ApiResponse(status: 204, headers: cors_headers, body: "")
    Get, ["api", "health"] -> handle_health(cfg, store, cors_headers)
    Get, ["api", "config"] -> handle_config(cfg, store, cors_headers)
    Post, ["api", "repo"] -> handle_switch_repo(cfg, store, body, cors_headers)
    Get, ["api", "reviews"] -> handle_list_reviews(store, cors_headers)
    Post, ["api", "reviews"] ->
      handle_start_review(cfg, store, body, cors_headers)
    Get, ["api", "reviews", review_id] ->
      handle_get_review(store, review_id, cors_headers)
    Get, ["api", "reviews", review_id, "settled"] ->
      handle_get_settled(store, review_id, cors_headers)
    Post, ["api", "reviews", review_id, "findings", finding_id, "status"] ->
      handle_update_status(store, review_id, finding_id, body, cors_headers)
    Post, ["api", "reviews", review_id, "findings", finding_id, "chat"] ->
      handle_finding_chat(cfg, store, review_id, finding_id, body, cors_headers)
    Post, ["api", "reviews", review_id, "findings", finding_id, "publish"] ->
      handle_publish_finding(
        cfg,
        store,
        review_id,
        finding_id,
        body,
        cors_headers,
      )
    Get, ["api", "post-merge", target] ->
      handle_post_merge_check(cfg, store, target, cors_headers)
    _, _ -> json_error(404, "Endpoint not found", cors_headers)
  }
}

fn handle_mist_request(
  cfg: ServerConfig,
  store: Store,
  req: Request(Connection),
) -> Response(ResponseData) {
  let hosts = collect_headers(req, "host")
  let origins = collect_headers(req, "origin")
  let raw_segments = request.path_segments(req)

  case validate_security_headers(hosts, origins, cfg.port) {
    Error(err_resp) -> to_mist_response(err_resp)
    Ok(cors_headers) ->
      case decode_segments(raw_segments) {
        Error(msg) -> to_mist_response(json_error(400, msg, cors_headers))
        Ok(segments) ->
          case req.method, segments {
            Get, ["api", "reviews", review_id, "events"] ->
              handle_sse_stream(store, req, review_id, cors_headers)
            _, _ -> {
              let body_res = case req.method {
                Post -> read_utf8_body_bounded(req, cors_headers)
                _ -> Ok("")
              }
              let api_resp = case body_res {
                Error(err_resp) -> err_resp
                Ok(body_str) ->
                  route_api_request(
                    cfg,
                    store,
                    req.method,
                    segments,
                    body_str,
                    cors_headers,
                  )
              }
              to_mist_response(api_resp)
            }
          }
      }
  }
}

fn handle_sse_stream(
  store: Store,
  req: Request(Connection),
  review_id: String,
  cors_headers: List(#(String, String)),
) -> Response(ResponseData) {
  case state.check_subscribable(store, review_id) {
    Error(SubscribeNotFound(msg)) ->
      to_mist_response(json_error(404, msg, cors_headers))
    Error(TooManySubscribers(msg)) ->
      to_mist_response(json_error(429, msg, cors_headers))
    Ok(Nil) -> {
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
            Ok(sub_id) -> {
              let _ = process.send_after(subj, sse_heartbeat_ms, SseHeartbeat)
              SseActorState(
                store: store,
                review_id: review_id,
                sub_id: Some(sub_id),
                self: subj,
              )
            }
            Error(_) -> {
              // Defer closing briefly so mist completes controlling_process handoff cleanly.
              let _ = process.send_after(subj, 50, SseClosed)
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
            SseSnapshot(record) -> {
              let snap_json =
                record |> state.encode_review_record |> json.to_string
              let ev =
                mist.event(string_tree.from_string(snap_json))
                |> mist.event_name("snapshot")
              case mist.send_event(conn, ev) {
                Ok(Nil) -> actor.continue(sse_state)
                Error(Nil) -> {
                  cleanup_sub(sse_state)
                  actor.stop()
                }
              }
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

fn cleanup_sub(sse_state: SseActorState) -> Nil {
  case sse_state.sub_id {
    Some(sub_id) ->
      state.unsubscribe(sse_state.store, sse_state.review_id, sub_id)
    None -> Nil
  }
}

fn read_utf8_body_bounded(
  req: Request(Connection),
  cors_headers: List(#(String, String)),
) -> Result(String, ApiResponse) {
  let declared_excess = case request.get_header(req, "content-length") {
    Ok(raw_len) ->
      case int.parse(string.trim(raw_len)) {
        Ok(n) if n > max_request_body_bytes -> True
        _ -> False
      }
    Error(Nil) -> False
  }
  case declared_excess {
    True ->
      Error(json_error(413, "Request body exceeds 256 KB limit", cors_headers))
    False ->
      case mist.stream(req) {
        Error(mist.ExcessBody) ->
          Error(json_error(
            413,
            "Request body exceeds 256 KB limit",
            cors_headers,
          ))
        Error(mist.MalformedBody) ->
          Error(json_error(400, "Malformed HTTP request body", cors_headers))
        Ok(consume) ->
          case read_chunks_bounded(consume, 0, bytes_tree.new(), cors_headers) {
            Error(err_resp) -> Error(err_resp)
            Ok(body_bits) ->
              case bit_array.to_string(body_bits) {
                Ok(text) -> Ok(text)
                Error(Nil) ->
                  Error(json_error(
                    400,
                    "Request body must be valid UTF-8",
                    cors_headers,
                  ))
              }
          }
      }
  }
}

fn read_chunks_bounded(
  consume: fn(Int) -> Result(mist.Chunk, mist.ReadError),
  total_bytes: Int,
  acc: bytes_tree.BytesTree,
  cors_headers: List(#(String, String)),
) -> Result(BitArray, ApiResponse) {
  case consume(body_stream_chunk_bytes) {
    Error(mist.ExcessBody) ->
      Error(json_error(413, "Request body exceeds 256 KB limit", cors_headers))
    Error(mist.MalformedBody) ->
      Error(json_error(400, "Malformed HTTP request body", cors_headers))
    Ok(mist.Done) -> Ok(bytes_tree.to_bit_array(acc))
    Ok(mist.Chunk(data, next_consume)) -> {
      let next_total = total_bytes + bit_array.byte_size(data)
      case next_total > max_request_body_bytes {
        True ->
          Error(json_error(
            413,
            "Request body exceeds 256 KB limit",
            cors_headers,
          ))
        False ->
          read_chunks_bounded(
            next_consume,
            next_total,
            bytes_tree.append(acc, data),
            cors_headers,
          )
      }
    }
  }
}

fn validate_security_headers(
  hosts: List(String),
  origins: List(String),
  port: Int,
) -> Result(List(#(String, String)), ApiResponse) {
  let host_ok = case hosts {
    [single_host] -> is_allowed_host(single_host, port)
    _ -> False
  }
  case host_ok {
    False ->
      Error(
        json_error(
          403,
          "Forbidden or missing Host header (loopback access only)",
          [],
        ),
      )
    True ->
      case origins {
        [] -> Ok([])
        [orig] ->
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
        _ -> Error(json_error(403, "Duplicate Origin header", []))
      }
  }
}

fn decode_segments(raw_segments: List(String)) -> Result(List(String), String) {
  list.try_map(raw_segments, fn(seg) {
    case uri.percent_decode(seg) {
      Ok(decoded) -> Ok(decoded)
      Error(Nil) -> Error("Invalid percent-encoding in URL path")
    }
  })
}

fn active_repo_dir(cfg: ServerConfig, store: Store) -> String {
  state.get_repo_dir(store, cfg.repo_dir)
}

fn handle_health(
  cfg: ServerConfig,
  store: Store,
  cors_headers: List(#(String, String)),
) -> ApiResponse {
  let repo_dir = active_repo_dir(cfg, store)
  let body =
    json.object([
      #("status", json.string("ok")),
      #("version", json.string(cfg.version)),
      #("repo", json.string(repo_label(repo_dir))),
      #("repo_dir", json.string(repo_dir)),
    ])
    |> json.to_string
  json_ok(200, body, cors_headers)
}

fn handle_switch_repo(
  cfg: ServerConfig,
  store: Store,
  raw_body: String,
  cors_headers: List(#(String, String)),
) -> ApiResponse {
  let decoder = {
    use path <- decode.field("path", decode.string)
    decode.success(path)
  }
  case json.parse(raw_body, decoder) {
    Error(err) ->
      json_error(
        400,
        "Invalid repo switch payload: " <> string.inspect(err),
        cors_headers,
      )
    Ok(raw_path) ->
      case cfg.repo_validator(raw_path) {
        Error(err) -> json_error(400, err, cors_headers)
        Ok(valid_path) ->
          case cfg.config_loader(valid_path) {
            Error(err) ->
              json_error(
                400,
                "Invalid repository config (.buenzli.yml): " <> err,
                cors_headers,
              )
            Ok(_) -> {
              state.set_repo_dir(store, valid_path)
              let body =
                json.object([
                  #("repo", json.string(repo_label(valid_path))),
                  #("repo_dir", json.string(valid_path)),
                ])
                |> json.to_string
              json_ok(200, body, cors_headers)
            }
          }
      }
  }
}

fn handle_config(
  cfg: ServerConfig,
  store: Store,
  cors_headers: List(#(String, String)),
) -> ApiResponse {
  let repo_dir = active_repo_dir(cfg, store)
  case cfg.config_loader(repo_dir) {
    Error(err) ->
      json_error(500, "Failed to load repo config: " <> err, cors_headers)
    Ok(repo_cfg) -> {
      let all_facets = review.all_facets()
      let runners_catalog = cfg.catalog_loader()
      let body =
        json.object([
          #("repo", json.string(repo_label(repo_dir))),
          #("repo_dir", json.string(repo_dir)),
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
          #("runners", json.array(runners_catalog, encode_catalog_entry)),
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
  let summaries = state.list_reviews(store)
  let body =
    json.object([
      #("reviews", json.array(summaries, state.encode_review_summary)),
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
    Ok(input) -> {
      let repo_dir = active_repo_dir(cfg, store)
      case validate_and_resolve_start(cfg, repo_dir, input) {
        Error(#(status, msg)) -> json_error(status, msg, cors_headers)
        Ok(#(
          repo_cfg,
          files,
          display_base,
          effective_committed,
          pr_title,
          pr_body,
          bar,
          facets,
          runners,
          all_hints,
          diff_budget,
          ctx_budget,
          concurrency,
          timeout_ms,
        )) -> {
          let runner_labels = list.map(runners, runner.format_spec)
          case
            state.create_review(
              store,
              NewReviewParams(
                repo_dir: repo_dir,
                base_ref: display_base,
                committed_only: effective_committed,
                bar: bar,
                facets: facets,
                runner_labels: runner_labels,
                runner_specs: runners,
                files_changed: list.length(files),
              ),
            )
          {
            Error(TooManyConcurrentReviews(msg)) ->
              json_error(429, msg, cors_headers)
            Ok(record) -> {
              let worker_pid =
                process.spawn_unlinked(fn() {
                  run_background_review(
                    cfg,
                    repo_dir,
                    store,
                    record,
                    repo_cfg,
                    files,
                    facets,
                    runners,
                    all_hints,
                    input.settled_ids,
                    pr_title,
                    pr_body,
                    diff_budget,
                    ctx_budget,
                    concurrency,
                    timeout_ms,
                  )
                })
              state.attach_worker(store, record.id, worker_pid)
              json_ok(
                202,
                record |> state.encode_review_record |> json.to_string,
                cors_headers,
              )
            }
          }
        }
      }
    }
  }
}

fn validate_and_resolve_start(
  cfg: ServerConfig,
  repo_dir: String,
  input: StartReviewInput,
) -> Result(
  #(
    Config,
    List(FileDiff),
    String,
    Bool,
    Option(String),
    Option(String),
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
  let pr_ref_res = case input.pr {
    None -> Ok(None)
    Some(raw) ->
      case string.trim(raw) {
        "" -> Ok(None)
        non_empty ->
          case github.parse_pr_ref(non_empty) {
            Ok(pr) -> Ok(Some(pr))
            Error(err) -> Error(#(400, err))
          }
      }
  }
  case pr_ref_res {
    Error(err) -> Error(err)
    Ok(pr_opt) ->
      case cfg.config_loader(repo_dir) {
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
                    Ok(runners) -> {
                      let loaded_source = case pr_opt {
                        Some(pr) ->
                          case cfg.pr_loader(repo_dir, pr) {
                            Error(err) -> Error(#(502, err))
                            Ok(pr_ctx) ->
                              Ok(#(
                                pr_ctx.raw_diff,
                                "PR " <> github.format_pr_target(pr),
                                False,
                                Some(pr_ctx.meta.title),
                                Some(pr_ctx.meta.body),
                              ))
                          }
                        None ->
                          case git.validate_git_ref(input.base_ref) {
                            Error(err) -> Error(#(400, err))
                            Ok(clean_ref) ->
                              case
                                cfg.diff_loader(
                                  repo_dir,
                                  clean_ref,
                                  input.committed_only,
                                )
                              {
                                Error(err) -> Error(#(400, err))
                                Ok(raw_diff) ->
                                  Ok(#(
                                    raw_diff,
                                    clean_ref,
                                    input.committed_only,
                                    None,
                                    None,
                                  ))
                              }
                          }
                      }
                      case loaded_source {
                        Error(err) -> Error(err)
                        Ok(#(
                          raw_diff,
                          display_base,
                          effective_committed,
                          pr_title,
                          pr_body,
                        )) -> {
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
                            display_base,
                            effective_committed,
                            pr_title,
                            pr_body,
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
}

fn run_background_review(
  cfg: ServerConfig,
  repo_dir: String,
  store: Store,
  record: ReviewRecord,
  repo_cfg: Config,
  files: List(FileDiff),
  facets: List(Facet),
  runners: List(RunnerSpec),
  all_hints: List(String),
  settled_ids: List(String),
  pr_title: Option(String),
  pr_body: Option(String),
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
      let context_docs = cfg.context_loader(repo_dir)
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
              pr_title: pr_title,
              pr_body: pr_body,
              diff_budget_bytes: diff_budget_bytes,
              context_budget_bytes: context_budget_bytes,
            ))
          },
          fn(spec, facet, prompt_text) {
            cfg.executor(repo_dir, spec, facet, prompt_text, timeout_ms)
          },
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
                  case cfg.chat_executor(chat_ctx.repo_dir, spec, chat_prompt) {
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
                        Ok(messages) -> {
                          let body =
                            json.object([
                              #("review_id", json.string(review_id)),
                              #("finding_id", json.string(finding_id)),
                              #("runner", json.string(runner.format_spec(spec))),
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

fn handle_publish_finding(
  cfg: ServerConfig,
  store: Store,
  review_id: String,
  finding_id: String,
  raw_body: String,
  cors_headers: List(#(String, String)),
) -> ApiResponse {
  let decoder = {
    use pr_ref <- decode.field("pr", decode.string)
    use confirm <- decode.optional_field("confirm", False, decode.bool)
    decode.success(#(pr_ref, confirm))
  }
  case json.parse(raw_body, decoder) {
    Error(err) ->
      json_error(
        400,
        "Invalid publish payload: " <> string.inspect(err),
        cors_headers,
      )
    Ok(#(_pr_ref, False)) ->
      json_error(
        400,
        "Publishing to a GitHub PR requires explicit confirm: true",
        cors_headers,
      )
    Ok(#(pr_ref, True)) ->
      case github.parse_pr_ref(pr_ref) {
        Error(err) -> json_error(400, err, cors_headers)
        Ok(pr_target) ->
          case state.get_chat_context(store, review_id, finding_id) {
            Error(NotFound(msg)) -> json_error(404, msg, cors_headers)
            Ok(ctx) -> {
              let body = github.format_finding_comment(ctx.finding, ctx.snippet)
              case cfg.pr_commenter(ctx.repo_dir, pr_target, body) {
                Error(err) ->
                  json_error(
                    502,
                    "Failed to publish PR comment: " <> err,
                    cors_headers,
                  )
                Ok(comment_url) ->
                  json_ok(
                    200,
                    json.object([
                      #("pr", json.string(github.format_pr_target(pr_target))),
                      #("finding_id", json.string(finding_id)),
                      #("url", json.string(comment_url)),
                    ])
                      |> json.to_string,
                    cors_headers,
                  )
              }
            }
          }
      }
  }
}

fn handle_post_merge_check(
  cfg: ServerConfig,
  store: Store,
  raw_target: String,
  cors_headers: List(#(String, String)),
) -> ApiResponse {
  case github.parse_post_merge_target(raw_target) {
    Error(err) -> json_error(400, err, cors_headers)
    Ok(target) -> {
      let repo_dir = active_repo_dir(cfg, store)
      case cfg.post_merge_checker(repo_dir, target) {
        Error(err) ->
          json_error(502, "Post-merge check failed: " <> err, cors_headers)
        Ok(report) ->
          json_ok(
            200,
            report |> github.encode_post_merge_report |> json.to_string,
            cors_headers,
          )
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
  use pr <- decode.optional_field("pr", None, decode.optional(decode.string))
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
    pr: pr,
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

fn encode_catalog_entry(entry: RunnerCatalogEntry) -> json.Json {
  json.object([
    #("spec", json.string(entry.spec)),
    #("kind", json.string(entry.kind)),
    #("env_var", json.nullable(entry.env_var, json.string)),
    #("configured", json.bool(entry.configured)),
  ])
}

pub fn repo_label(repo_dir: String) -> String {
  let clean =
    repo_dir
    |> string.trim
    |> string.replace("\\", "/")
    |> strip_trailing_separators
  case filepath.base_name(clean) {
    "" | "." | ".." -> clean
    name -> name
  }
}

fn strip_trailing_separators(path: String) -> String {
  case string.ends_with(path, "/") {
    False -> path
    True -> {
      let shortened = string.drop_end(path, 1)
      case shortened == "" || string.ends_with(shortened, ":") {
        True -> path
        False -> strip_trailing_separators(shortened)
      }
    }
  }
}

fn collect_headers(req: Request(a), target_key: String) -> List(String) {
  let lower_target = string.lowercase(target_key)
  list.filter_map(req.headers, fn(header) {
    case string.lowercase(header.0) == lower_target {
      True -> Ok(header.1)
      False -> Error(Nil)
    }
  })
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
