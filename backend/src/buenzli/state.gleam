import buenzli/codec.{type HintAnswer}
import buenzli/diff.{type CodeSnippet}
import buenzli/orchestrator.{
  type ProgressEvent, type RunResult, TaskCompleted, TaskFailed, TaskStarted,
}
import buenzli/prompt.{type ChatTurn, ChatTurn}
import buenzli/review.{
  type BarVerdict, type Facet, type Finding, type FindingStatus, type QualityBar,
  type RunnerSource, Dismissed, Fixed,
}
import buenzli/runner.{type RunnerSpec}
import gleam/bit_array
import gleam/dict.{type Dict}
import gleam/erlang/process.{type Monitor, type Pid, type Subject}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/set
import gleam/string

pub type Store =
  Subject(Message)

pub type ReviewLifecycle {
  Running
  Completed
  Failed(reason: String)
}

pub type ProgressItem {
  ProgressItem(kind: String, source: RunnerSource, detail: String)
}

pub type ReviewRecord {
  ReviewRecord(
    id: String,
    repo_dir: String,
    status: ReviewLifecycle,
    base_ref: String,
    committed_only: Bool,
    bar: QualityBar,
    facets: List(Facet),
    runner_labels: List(String),
    runner_specs: List(RunnerSpec),
    files_changed: Int,
    total_tasks: Int,
    completed_tasks: Int,
    progress: List(ProgressItem),
    findings: List(Finding),
    snippets_by_finding: Dict(String, CodeSnippet),
    hint_answers: List(HintAnswer),
    takeaways: List(String),
    summaries: List(#(RunnerSource, String)),
    failures: List(#(RunnerSource, String)),
    chats: Dict(String, List(ChatTurn)),
  )
}

pub type ReviewSummary {
  ReviewSummary(
    id: String,
    status: ReviewLifecycle,
    base_ref: String,
    bar: QualityBar,
    verdict: BarVerdict,
    files_changed: Int,
    finding_count: Int,
    failure_count: Int,
    completed_tasks: Int,
    total_tasks: Int,
    runner_labels: List(String),
    failures: List(#(RunnerSource, String)),
  )
}

pub type NewReviewParams {
  NewReviewParams(
    repo_dir: String,
    base_ref: String,
    committed_only: Bool,
    bar: QualityBar,
    facets: List(Facet),
    runner_labels: List(String),
    runner_specs: List(RunnerSpec),
    files_changed: Int,
  )
}

pub type SsePayload {
  SseSnapshot(record: ReviewRecord)
  SseEvent(name: String, data: String)
  SseHeartbeat
  SseClosed
}

pub type ChatContext {
  ChatContext(
    repo_dir: String,
    finding: Finding,
    snippet: Option(CodeSnippet),
    history: List(ChatTurn),
    runner_specs: List(RunnerSpec),
  )
}

pub type LookupError {
  NotFound(String)
}

pub type CreateError {
  TooManyConcurrentReviews(String)
}

pub type SubscribeError {
  SubscribeNotFound(String)
  TooManySubscribers(String)
}

pub opaque type Message {
  CreateReview(
    params: NewReviewParams,
    reply: Subject(Result(ReviewRecord, CreateError)),
  )
  AttachWorker(id: String, pid: Pid)
  GetReview(id: String, reply: Subject(Result(ReviewRecord, LookupError)))
  ListReviews(reply: Subject(List(ReviewSummary)))
  RecordProgress(id: String, event: ProgressEvent)
  CompleteReview(
    id: String,
    result: RunResult,
    snippets: Dict(String, CodeSnippet),
    settled_ids: List(String),
  )
  FailReview(id: String, reason: String)
  UpdateFindingStatus(
    review_id: String,
    finding_id: String,
    status: FindingStatus,
    reply: Subject(
      Result(#(Finding, BarVerdict, List(#(RunnerSource, String))), LookupError),
    ),
  )
  GetChatContext(
    review_id: String,
    finding_id: String,
    reply: Subject(Result(ChatContext, LookupError)),
  )
  AppendChatTurns(
    review_id: String,
    finding_id: String,
    user_message: String,
    assistant_message: String,
    reply: Subject(Result(List(ChatTurn), LookupError)),
  )
  CheckSubscribable(id: String, reply: Subject(Result(Nil, SubscribeError)))
  Subscribe(
    review_id: String,
    client: Subject(SsePayload),
    reply: Subject(Result(Int, SubscribeError)),
  )
  Unsubscribe(review_id: String, sub_id: Int)
  GetRepoDir(reply: Subject(Option(String)))
  SetRepoDir(path: String, reply: Subject(Nil))
  MonitoredDown(process.Down)
}

type Subscriber {
  Subscriber(id: Int, pid: Pid, monitor: Monitor, client: Subject(SsePayload))
}

type ActorState {
  ActorState(
    next_review_id: Int,
    next_sub_id: Int,
    repo_dir: Option(String),
    reviews: Dict(String, ReviewRecord),
    review_order: List(String),
    subscribers: Dict(String, List(Subscriber)),
    workers: Dict(Pid, #(String, Monitor)),
  )
}

pub const max_reviews = 20

pub const max_concurrent_reviews = 4

pub const max_subscribers_per_review = 16

pub const max_progress_items = 64

pub const max_chat_messages_per_finding = 24

pub const max_stored_chat_bytes = 16_384

const call_timeout_ms = 5000

pub fn start() -> Result(Store, actor.StartError) {
  let initial =
    ActorState(
      next_review_id: 1,
      next_sub_id: 1,
      repo_dir: None,
      reviews: dict.new(),
      review_order: [],
      subscribers: dict.new(),
      workers: dict.new(),
    )
  let result =
    actor.new_with_initialiser(5000, fn(self_subject) {
      let selector =
        process.new_selector()
        |> process.select(self_subject)
        |> process.select_monitors(MonitoredDown)
      actor.initialised(initial)
      |> actor.selecting(selector)
      |> actor.returning(self_subject)
      |> Ok
    })
    |> actor.on_message(handle_message)
    |> actor.start
  case result {
    Ok(started) -> Ok(started.data)
    Error(err) -> Error(err)
  }
}

pub fn create_review(
  store: Store,
  params: NewReviewParams,
) -> Result(ReviewRecord, CreateError) {
  actor.call(store, call_timeout_ms, fn(reply) { CreateReview(params, reply) })
}

pub fn attach_worker(store: Store, id: String, pid: Pid) -> Nil {
  actor.send(store, AttachWorker(id, pid))
}

pub fn get_review(
  store: Store,
  id: String,
) -> Result(ReviewRecord, LookupError) {
  actor.call(store, call_timeout_ms, fn(reply) { GetReview(id, reply) })
}

pub fn list_reviews(store: Store) -> List(ReviewSummary) {
  actor.call(store, call_timeout_ms, ListReviews)
}

pub fn record_progress(store: Store, id: String, event: ProgressEvent) -> Nil {
  actor.send(store, RecordProgress(id, event))
}

pub fn complete_review(
  store: Store,
  id: String,
  result: RunResult,
  snippets: Dict(String, CodeSnippet),
  settled_ids: List(String),
) -> Nil {
  actor.send(store, CompleteReview(id, result, snippets, settled_ids))
}

pub fn fail_review(store: Store, id: String, reason: String) -> Nil {
  actor.send(store, FailReview(id, reason))
}

pub fn update_finding_status(
  store: Store,
  review_id: String,
  finding_id: String,
  status: FindingStatus,
) -> Result(#(Finding, BarVerdict, List(#(RunnerSource, String))), LookupError) {
  actor.call(store, call_timeout_ms, fn(reply) {
    UpdateFindingStatus(review_id, finding_id, status, reply)
  })
}

pub fn get_chat_context(
  store: Store,
  review_id: String,
  finding_id: String,
) -> Result(ChatContext, LookupError) {
  actor.call(store, call_timeout_ms, fn(reply) {
    GetChatContext(review_id, finding_id, reply)
  })
}

pub fn append_chat_turns(
  store: Store,
  review_id: String,
  finding_id: String,
  user_message: String,
  assistant_message: String,
) -> Result(List(ChatTurn), LookupError) {
  actor.call(store, call_timeout_ms, fn(reply) {
    AppendChatTurns(
      review_id,
      finding_id,
      user_message,
      assistant_message,
      reply,
    )
  })
}

pub fn check_subscribable(
  store: Store,
  review_id: String,
) -> Result(Nil, SubscribeError) {
  actor.call(store, call_timeout_ms, fn(reply) {
    CheckSubscribable(review_id, reply)
  })
}

pub fn subscribe(
  store: Store,
  review_id: String,
  client: Subject(SsePayload),
) -> Result(Int, SubscribeError) {
  actor.call(store, call_timeout_ms, fn(reply) {
    Subscribe(review_id, client, reply)
  })
}

pub fn unsubscribe(store: Store, review_id: String, sub_id: Int) -> Nil {
  actor.send(store, Unsubscribe(review_id, sub_id))
}

pub fn get_repo_dir(store: Store, fallback: String) -> String {
  case actor.call(store, call_timeout_ms, GetRepoDir) {
    Some(path) -> path
    None -> fallback
  }
}

pub fn set_repo_dir(store: Store, path: String) -> Nil {
  actor.call(store, call_timeout_ms, fn(reply) { SetRepoDir(path, reply) })
}

pub fn settled_ids(record: ReviewRecord) -> List(String) {
  record.findings
  |> list.filter_map(fn(f) {
    case f.status {
      Dismissed | Fixed -> Ok(f.id)
      _ -> Error(Nil)
    }
  })
}

pub fn encode_review_record(record: ReviewRecord) -> json.Json {
  let verdict = review.evaluate_bar(record.findings, record.bar)
  let #(lifecycle_str, error_opt) = case record.status {
    Running -> #("running", None)
    Completed -> #("completed", None)
    Failed(reason) -> #("failed", Some(reason))
  }
  let snippets_entries =
    record.snippets_by_finding
    |> dict.to_list
    |> list.map(fn(entry) { #(entry.0, codec.encode_snippet(entry.1)) })
  let chats_entries =
    record.chats
    |> dict.to_list
    |> list.map(fn(entry) { #(entry.0, json.array(entry.1, encode_chat_turn)) })
  let summaries_json =
    json.array(record.summaries, fn(entry) {
      let #(source, text) = entry
      json.object([
        #("source", codec.encode_source(source)),
        #("summary", json.string(text)),
      ])
    })

  json.object([
    #("id", json.string(record.id)),
    #("status", json.string(lifecycle_str)),
    #("error", json.nullable(error_opt, json.string)),
    #("base_ref", json.string(record.base_ref)),
    #("committed_only", json.bool(record.committed_only)),
    #("bar", json.string(review.bar_label(record.bar))),
    #("verdict", codec.encode_verdict(verdict, record.failures)),
    #(
      "facets",
      json.array(record.facets, fn(f) { json.string(review.facet_label(f)) }),
    ),
    #("runners", json.array(record.runner_labels, json.string)),
    #("files_changed", json.int(record.files_changed)),
    #("total_tasks", json.int(record.total_tasks)),
    #("completed_tasks", json.int(record.completed_tasks)),
    #("progress", json.array(record.progress, encode_progress_item)),
    #("findings", json.array(record.findings, codec.encode_finding)),
    #("snippets", json.object(snippets_entries)),
    #("hint_answers", json.array(record.hint_answers, codec.encode_hint_answer)),
    #("takeaways", json.array(record.takeaways, json.string)),
    #("summaries", summaries_json),
    #("failures", json.array(record.failures, codec.encode_failure)),
    #("chats", json.object(chats_entries)),
  ])
}

pub fn encode_review_summary(summary: ReviewSummary) -> json.Json {
  let lifecycle_str = case summary.status {
    Running -> "running"
    Completed -> "completed"
    Failed(_) -> "failed"
  }
  json.object([
    #("id", json.string(summary.id)),
    #("status", json.string(lifecycle_str)),
    #("base_ref", json.string(summary.base_ref)),
    #("bar", json.string(review.bar_label(summary.bar))),
    #("verdict", codec.encode_verdict(summary.verdict, summary.failures)),
    #("files_changed", json.int(summary.files_changed)),
    #("finding_count", json.int(summary.finding_count)),
    #("failure_count", json.int(summary.failure_count)),
    #("completed_tasks", json.int(summary.completed_tasks)),
    #("total_tasks", json.int(summary.total_tasks)),
    #("runners", json.array(summary.runner_labels, json.string)),
  ])
}

pub fn encode_chat_turn(turn: ChatTurn) -> json.Json {
  json.object([
    #("role", json.string(turn.role)),
    #("content", json.string(turn.content)),
  ])
}

fn encode_progress_item(item: ProgressItem) -> json.Json {
  json.object([
    #("kind", json.string(item.kind)),
    #("source", codec.encode_source(item.source)),
    #("detail", json.string(item.detail)),
  ])
}

fn to_summary(record: ReviewRecord) -> ReviewSummary {
  ReviewSummary(
    id: record.id,
    status: record.status,
    base_ref: record.base_ref,
    bar: record.bar,
    verdict: review.evaluate_bar(record.findings, record.bar),
    files_changed: record.files_changed,
    finding_count: list.length(record.findings),
    failure_count: list.length(record.failures),
    completed_tasks: record.completed_tasks,
    total_tasks: record.total_tasks,
    runner_labels: record.runner_labels,
    failures: record.failures,
  )
}

fn handle_message(
  state: ActorState,
  msg: Message,
) -> actor.Next(ActorState, Message) {
  case msg {
    CreateReview(params, reply) -> {
      let running_count =
        dict.fold(state.reviews, 0, fn(acc, _id, rec) {
          case rec.status {
            Running -> acc + 1
            Completed | Failed(_) -> acc
          }
        })
      case running_count >= max_concurrent_reviews {
        True -> {
          actor.send(
            reply,
            Error(TooManyConcurrentReviews(
              "Too many concurrent reviews running (max "
              <> int.to_string(max_concurrent_reviews)
              <> ")",
            )),
          )
          actor.continue(state)
        }
        False -> {
          let id = "rev-" <> int.to_string(state.next_review_id)
          let total =
            list.length(params.facets) * list.length(params.runner_specs)
          let record =
            ReviewRecord(
              id: id,
              repo_dir: params.repo_dir,
              status: Running,
              base_ref: params.base_ref,
              committed_only: params.committed_only,
              bar: params.bar,
              facets: params.facets,
              runner_labels: params.runner_labels,
              runner_specs: params.runner_specs,
              files_changed: params.files_changed,
              total_tasks: total,
              completed_tasks: 0,
              progress: [],
              findings: [],
              snippets_by_finding: dict.new(),
              hint_answers: [],
              takeaways: [],
              summaries: [],
              failures: [],
              chats: dict.new(),
            )
          let #(evicted_reviews, evicted_order, evicted_subs) =
            enforce_review_cap(
              state.reviews,
              state.review_order,
              state.subscribers,
            )
          let next_state =
            ActorState(
              ..state,
              next_review_id: state.next_review_id + 1,
              reviews: dict.insert(evicted_reviews, id, record),
              review_order: [id, ..evicted_order],
              subscribers: evicted_subs,
            )
          actor.send(reply, Ok(record))
          actor.continue(next_state)
        }
      }
    }

    GetRepoDir(reply) -> {
      actor.send(reply, state.repo_dir)
      actor.continue(state)
    }

    SetRepoDir(path, reply) -> {
      actor.send(reply, Nil)
      actor.continue(ActorState(..state, repo_dir: Some(path)))
    }

    AttachWorker(id, pid) ->
      case dict.get(state.reviews, id) {
        Ok(ReviewRecord(status: Running, ..)) -> {
          let mon = process.monitor(pid)
          let next_workers = dict.insert(state.workers, pid, #(id, mon))
          actor.continue(ActorState(..state, workers: next_workers))
        }
        _ -> actor.continue(state)
      }

    GetReview(id, reply) -> {
      let res = case dict.get(state.reviews, id) {
        Ok(record) -> Ok(record)
        Error(Nil) -> Error(NotFound("Review not found: " <> id))
      }
      actor.send(reply, res)
      actor.continue(state)
    }

    ListReviews(reply) -> {
      let summaries =
        list.filter_map(state.review_order, fn(id) {
          case dict.get(state.reviews, id) {
            Ok(rec) -> Ok(to_summary(rec))
            Error(Nil) -> Error(Nil)
          }
        })
      actor.send(reply, summaries)
      actor.continue(state)
    }

    RecordProgress(id, event) ->
      case dict.get(state.reviews, id) {
        Error(Nil) -> actor.continue(state)
        Ok(record) -> {
          let #(item, delta) = case event {
            TaskStarted(src) -> #(ProgressItem("started", src, "Running"), 0)
            TaskCompleted(src, count) -> #(
              ProgressItem(
                "completed",
                src,
                int.to_string(count) <> " findings",
              ),
              1,
            )
            TaskFailed(src, reason) -> #(ProgressItem("failed", src, reason), 1)
          }
          let next_completed =
            int.min(record.completed_tasks + delta, record.total_tasks)
          let next_progress =
            append_capped(record.progress, item, max_progress_items)
          let updated =
            ReviewRecord(
              ..record,
              completed_tasks: next_completed,
              progress: next_progress,
            )
          broadcast_lazy(state.subscribers, id, "progress", fn() {
            json.object([
              #("review_id", json.string(id)),
              #("completed_tasks", json.int(updated.completed_tasks)),
              #("total_tasks", json.int(updated.total_tasks)),
              #("item", encode_progress_item(item)),
            ])
            |> json.to_string
          })
          actor.continue(
            ActorState(
              ..state,
              reviews: dict.insert(state.reviews, id, updated),
            ),
          )
        }
      }

    CompleteReview(id, result, snippets, settled) ->
      case dict.get(state.reviews, id) {
        Error(Nil) -> actor.continue(state)
        Ok(record) -> {
          let findings =
            review.apply_settled(result.findings, set.from_list(settled))
          let updated =
            ReviewRecord(
              ..record,
              status: Completed,
              completed_tasks: record.total_tasks,
              findings: findings,
              snippets_by_finding: snippets,
              hint_answers: result.hint_answers,
              takeaways: result.takeaways,
              summaries: result.summaries,
              failures: result.failures,
            )
          let next_workers = detach_worker_for_review(state.workers, id)
          broadcast_lazy(state.subscribers, id, "completed", fn() {
            updated |> encode_review_record |> json.to_string
          })
          actor.continue(
            ActorState(
              ..state,
              reviews: dict.insert(state.reviews, id, updated),
              workers: next_workers,
            ),
          )
        }
      }

    FailReview(id, reason) ->
      actor.continue(mark_review_failed(state, id, reason))

    UpdateFindingStatus(review_id, finding_id, status, reply) ->
      case dict.get(state.reviews, review_id) {
        Error(Nil) -> {
          actor.send(reply, Error(NotFound("Review not found: " <> review_id)))
          actor.continue(state)
        }
        Ok(record) ->
          case replace_finding_status(record.findings, finding_id, status) {
            Error(Nil) -> {
              actor.send(
                reply,
                Error(NotFound("Finding not found: " <> finding_id)),
              )
              actor.continue(state)
            }
            Ok(#(updated_finding, updated_findings)) -> {
              let updated = ReviewRecord(..record, findings: updated_findings)
              let verdict = review.evaluate_bar(updated_findings, updated.bar)
              broadcast_lazy(
                state.subscribers,
                review_id,
                "finding_status",
                fn() {
                  json.object([
                    #("review_id", json.string(review_id)),
                    #("finding", codec.encode_finding(updated_finding)),
                    #(
                      "verdict",
                      codec.encode_verdict(verdict, updated.failures),
                    ),
                  ])
                  |> json.to_string
                },
              )
              actor.send(
                reply,
                Ok(#(updated_finding, verdict, updated.failures)),
              )
              actor.continue(
                ActorState(
                  ..state,
                  reviews: dict.insert(state.reviews, review_id, updated),
                ),
              )
            }
          }
      }

    GetChatContext(review_id, finding_id, reply) ->
      case dict.get(state.reviews, review_id) {
        Error(Nil) -> {
          actor.send(reply, Error(NotFound("Review not found: " <> review_id)))
          actor.continue(state)
        }
        Ok(record) ->
          case list.find(record.findings, fn(f) { f.id == finding_id }) {
            Error(Nil) -> {
              actor.send(
                reply,
                Error(NotFound("Finding not found: " <> finding_id)),
              )
              actor.continue(state)
            }
            Ok(finding) -> {
              let snippet = case
                dict.get(record.snippets_by_finding, finding_id)
              {
                Ok(s) -> Some(s)
                Error(Nil) -> None
              }
              let history = case dict.get(record.chats, finding_id) {
                Ok(turns) -> turns
                Error(Nil) -> []
              }
              actor.send(
                reply,
                Ok(ChatContext(
                  repo_dir: record.repo_dir,
                  finding: finding,
                  snippet: snippet,
                  history: history,
                  runner_specs: record.runner_specs,
                )),
              )
              actor.continue(state)
            }
          }
      }

    AppendChatTurns(review_id, finding_id, user_msg, assistant_msg, reply) ->
      case dict.get(state.reviews, review_id) {
        Error(Nil) -> {
          actor.send(reply, Error(NotFound("Review not found: " <> review_id)))
          actor.continue(state)
        }
        Ok(record) ->
          case list.any(record.findings, fn(f) { f.id == finding_id }) {
            False -> {
              actor.send(
                reply,
                Error(NotFound("Finding not found: " <> finding_id)),
              )
              actor.continue(state)
            }
            True -> {
              let existing = case dict.get(record.chats, finding_id) {
                Ok(turns) -> turns
                Error(Nil) -> []
              }
              let bounded_user =
                truncate_utf8(string.trim(user_msg), max_stored_chat_bytes)
              let bounded_assistant =
                truncate_utf8(string.trim(assistant_msg), max_stored_chat_bytes)
              let next_turns =
                list.append(existing, [
                  ChatTurn("user", bounded_user),
                  ChatTurn("assistant", bounded_assistant),
                ])
                |> keep_last(max_chat_messages_per_finding)
              let updated =
                ReviewRecord(
                  ..record,
                  chats: dict.insert(record.chats, finding_id, next_turns),
                )
              broadcast_lazy(state.subscribers, review_id, "chat", fn() {
                json.object([
                  #("review_id", json.string(review_id)),
                  #("finding_id", json.string(finding_id)),
                  #("messages", json.array(next_turns, encode_chat_turn)),
                ])
                |> json.to_string
              })
              actor.send(reply, Ok(next_turns))
              actor.continue(
                ActorState(
                  ..state,
                  reviews: dict.insert(state.reviews, review_id, updated),
                ),
              )
            }
          }
      }

    CheckSubscribable(review_id, reply) -> {
      let res = case dict.get(state.reviews, review_id) {
        Error(Nil) ->
          Error(SubscribeNotFound("Review not found: " <> review_id))
        Ok(_) -> {
          let current = case dict.get(state.subscribers, review_id) {
            Ok(subs) -> subs
            Error(Nil) -> []
          }
          case list.length(current) >= max_subscribers_per_review {
            True ->
              Error(TooManySubscribers(
                "Too many active event streams for review " <> review_id,
              ))
            False -> Ok(Nil)
          }
        }
      }
      actor.send(reply, res)
      actor.continue(state)
    }

    Subscribe(review_id, client, reply) ->
      case dict.get(state.reviews, review_id) {
        Error(Nil) -> {
          actor.send(
            reply,
            Error(SubscribeNotFound("Review not found: " <> review_id)),
          )
          actor.continue(state)
        }
        Ok(record) -> {
          let current = case dict.get(state.subscribers, review_id) {
            Ok(subs) -> subs
            Error(Nil) -> []
          }
          case list.length(current) >= max_subscribers_per_review {
            True -> {
              actor.send(
                reply,
                Error(TooManySubscribers(
                  "Too many active event streams for review " <> review_id,
                )),
              )
              actor.continue(state)
            }
            False ->
              case process.subject_owner(client) {
                Error(Nil) -> {
                  actor.send(
                    reply,
                    Error(TooManySubscribers("Invalid subscriber process")),
                  )
                  actor.continue(state)
                }
                Ok(pid) -> {
                  let sub_id = state.next_sub_id
                  let mon = process.monitor(pid)
                  let sub = Subscriber(sub_id, pid, mon, client)
                  let next_subs =
                    dict.insert(state.subscribers, review_id, [sub, ..current])
                  // Enqueue initial snapshot directly from the store process so
                  // Erlang FIFO ordering guarantees it precedes any later events.
                  process.send(client, SseSnapshot(record))
                  actor.send(reply, Ok(sub_id))
                  actor.continue(
                    ActorState(
                      ..state,
                      next_sub_id: sub_id + 1,
                      subscribers: next_subs,
                    ),
                  )
                }
              }
          }
        }
      }

    Unsubscribe(review_id, sub_id) ->
      case dict.get(state.subscribers, review_id) {
        Error(Nil) -> actor.continue(state)
        Ok(subs) -> {
          let remaining =
            list.filter(subs, fn(s) {
              case s.id == sub_id {
                True -> {
                  process.demonitor_process(s.monitor)
                  False
                }
                False -> True
              }
            })
          let next_subs = case remaining {
            [] -> dict.delete(state.subscribers, review_id)
            _ -> dict.insert(state.subscribers, review_id, remaining)
          }
          actor.continue(ActorState(..state, subscribers: next_subs))
        }
      }

    MonitoredDown(down) ->
      case down {
        process.ProcessDown(_mon, pid, reason) -> {
          let state_after_worker = case dict.get(state.workers, pid) {
            Error(Nil) -> state
            Ok(#(rev_id, _wmon)) -> {
              let next_workers = dict.delete(state.workers, pid)
              let cleaned_state = ActorState(..state, workers: next_workers)
              case reason {
                process.Normal -> cleaned_state
                _ ->
                  mark_review_failed(
                    cleaned_state,
                    rev_id,
                    "Review worker crashed unexpectedly",
                  )
              }
            }
          }
          let cleaned_subs =
            dict.fold(
              state_after_worker.subscribers,
              dict.new(),
              fn(acc, rev_id, subs) {
                let alive = list.filter(subs, fn(s) { s.pid != pid })
                case alive {
                  [] -> acc
                  _ -> dict.insert(acc, rev_id, alive)
                }
              },
            )
          actor.continue(
            ActorState(..state_after_worker, subscribers: cleaned_subs),
          )
        }
        process.PortDown(_, _, _) -> actor.continue(state)
      }
  }
}

fn mark_review_failed(
  state: ActorState,
  id: String,
  reason: String,
) -> ActorState {
  let next_workers = detach_worker_for_review(state.workers, id)
  case dict.get(state.reviews, id) {
    Error(Nil) -> ActorState(..state, workers: next_workers)
    Ok(ReviewRecord(status: Running, ..) as record) -> {
      let updated = ReviewRecord(..record, status: Failed(reason))
      broadcast_lazy(state.subscribers, id, "error", fn() {
        json.object([
          #("review_id", json.string(id)),
          #("status", json.string("failed")),
          #("error", json.string(reason)),
        ])
        |> json.to_string
      })
      ActorState(
        ..state,
        reviews: dict.insert(state.reviews, id, updated),
        workers: next_workers,
      )
    }
    Ok(_) -> ActorState(..state, workers: next_workers)
  }
}

fn detach_worker_for_review(
  workers: Dict(Pid, #(String, Monitor)),
  review_id: String,
) -> Dict(Pid, #(String, Monitor)) {
  dict.fold(workers, dict.new(), fn(acc, pid, entry) {
    let #(rid, mon) = entry
    case rid == review_id {
      True -> {
        process.demonitor_process(mon)
        acc
      }
      False -> dict.insert(acc, pid, entry)
    }
  })
}

fn broadcast_lazy(
  subscribers: Dict(String, List(Subscriber)),
  review_id: String,
  event_name: String,
  build_json: fn() -> String,
) -> Nil {
  case dict.get(subscribers, review_id) {
    Error(Nil) | Ok([]) -> Nil
    Ok(subs) -> {
      let payload = SseEvent(event_name, build_json())
      list.each(subs, fn(sub) { process.send(sub.client, payload) })
    }
  }
}

fn replace_finding_status(
  findings: List(Finding),
  finding_id: String,
  status: FindingStatus,
) -> Result(#(Finding, List(Finding)), Nil) {
  replace_finding_loop(findings, finding_id, status, [], None)
}

fn replace_finding_loop(
  rest: List(Finding),
  finding_id: String,
  status: FindingStatus,
  acc: List(Finding),
  found: Option(Finding),
) -> Result(#(Finding, List(Finding)), Nil) {
  case rest {
    [] ->
      case found {
        Some(f) -> Ok(#(f, list.reverse(acc)))
        None -> Error(Nil)
      }
    [f, ..tail] ->
      case f.id == finding_id {
        True -> {
          let updated = review.Finding(..f, status: status)
          replace_finding_loop(
            tail,
            finding_id,
            status,
            [updated, ..acc],
            Some(updated),
          )
        }
        False ->
          replace_finding_loop(tail, finding_id, status, [f, ..acc], found)
      }
  }
}

fn enforce_review_cap(
  reviews: Dict(String, ReviewRecord),
  order: List(String),
  subscribers: Dict(String, List(Subscriber)),
) -> #(Dict(String, ReviewRecord), List(String), Dict(String, List(Subscriber))) {
  case list.length(order) < max_reviews {
    True -> #(reviews, order, subscribers)
    False -> {
      let victim = pick_eviction_victim(list.reverse(order), reviews)
      case victim {
        None -> #(reviews, order, subscribers)
        Some(evict_id) -> {
          case dict.get(subscribers, evict_id) {
            Ok(subs) ->
              list.each(subs, fn(sub) {
                process.demonitor_process(sub.monitor)
                process.send(sub.client, SseClosed)
              })
            Error(Nil) -> Nil
          }
          #(
            dict.delete(reviews, evict_id),
            list.filter(order, fn(id) { id != evict_id }),
            dict.delete(subscribers, evict_id),
          )
        }
      }
    }
  }
}

fn pick_eviction_victim(
  oldest_first: List(String),
  reviews: Dict(String, ReviewRecord),
) -> Option(String) {
  let finished =
    list.find(oldest_first, fn(id) {
      case dict.get(reviews, id) {
        Ok(rec) ->
          case rec.status {
            Running -> False
            Completed | Failed(_) -> True
          }
        Error(Nil) -> True
      }
    })
  case finished {
    Ok(id) -> Some(id)
    Error(Nil) ->
      case oldest_first {
        [first, ..] -> Some(first)
        [] -> None
      }
  }
}

fn append_capped(items: List(a), item: a, cap: Int) -> List(a) {
  list.append(items, [item]) |> keep_last(cap)
}

fn keep_last(items: List(a), cap: Int) -> List(a) {
  let len = list.length(items)
  case len > cap {
    True -> list.drop(items, len - cap)
    False -> items
  }
}

fn truncate_utf8(text: String, max_bytes: Int) -> String {
  let bytes =
    text
    |> bit_array.from_string
    |> bit_array.byte_size
  case bytes <= max_bytes {
    True -> text
    False ->
      take_within_bytes(text, max_bytes, 0, [])
      |> list.reverse
      |> string.concat
  }
}

fn take_within_bytes(
  rest: String,
  max_bytes: Int,
  used: Int,
  acc: List(String),
) -> List(String) {
  case string.pop_grapheme(rest) {
    Error(Nil) -> acc
    Ok(#(g, tail)) -> {
      let size =
        g
        |> bit_array.from_string
        |> bit_array.byte_size
      case used + size <= max_bytes {
        True -> take_within_bytes(tail, max_bytes, used + size, [g, ..acc])
        False -> acc
      }
    }
  }
}
