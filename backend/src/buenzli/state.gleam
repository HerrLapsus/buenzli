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

pub type NewReviewParams {
  NewReviewParams(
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
  SseEvent(name: String, data: String)
  SseHeartbeat
  SseClosed
}

pub type ChatContext {
  ChatContext(
    finding: Finding,
    snippet: Option(CodeSnippet),
    history: List(ChatTurn),
    runner_specs: List(RunnerSpec),
  )
}

pub type StoreError {
  NotFound(String)
  LimitReached(String)
}

pub opaque type Message {
  CreateReview(params: NewReviewParams, reply: Subject(ReviewRecord))
  GetReview(id: String, reply: Subject(Result(ReviewRecord, StoreError)))
  ListReviews(reply: Subject(List(ReviewRecord)))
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
      Result(#(Finding, BarVerdict, List(#(RunnerSource, String))), StoreError),
    ),
  )
  GetChatContext(
    review_id: String,
    finding_id: String,
    reply: Subject(Result(ChatContext, StoreError)),
  )
  AppendChatTurns(
    review_id: String,
    finding_id: String,
    user_message: String,
    assistant_message: String,
    reply: Subject(Result(List(ChatTurn), StoreError)),
  )
  Subscribe(
    review_id: String,
    client: Subject(SsePayload),
    reply: Subject(Result(#(Int, ReviewRecord), StoreError)),
  )
  Unsubscribe(review_id: String, sub_id: Int)
  SubscriberDown(process.Down)
}

type Subscriber {
  Subscriber(id: Int, pid: Pid, monitor: Monitor, client: Subject(SsePayload))
}

type ActorState {
  ActorState(
    next_review_id: Int,
    next_sub_id: Int,
    reviews: Dict(String, ReviewRecord),
    review_order: List(String),
    subscribers: Dict(String, List(Subscriber)),
  )
}

const max_reviews = 20

const max_subscribers_per_review = 16

const max_progress_items = 64

const max_chat_messages_per_finding = 24

const call_timeout_ms = 5000

pub fn start() -> Result(Store, actor.StartError) {
  let initial =
    ActorState(
      next_review_id: 1,
      next_sub_id: 1,
      reviews: dict.new(),
      review_order: [],
      subscribers: dict.new(),
    )
  let result =
    actor.new_with_initialiser(5000, fn(self_subject) {
      let selector =
        process.new_selector()
        |> process.select(self_subject)
        |> process.select_monitors(SubscriberDown)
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

pub fn create_review(store: Store, params: NewReviewParams) -> ReviewRecord {
  actor.call(store, call_timeout_ms, fn(reply) { CreateReview(params, reply) })
}

pub fn get_review(
  store: Store,
  id: String,
) -> Result(ReviewRecord, StoreError) {
  actor.call(store, call_timeout_ms, fn(reply) { GetReview(id, reply) })
}

pub fn list_reviews(store: Store) -> List(ReviewRecord) {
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
) -> Result(#(Finding, BarVerdict, List(#(RunnerSource, String))), StoreError) {
  actor.call(store, call_timeout_ms, fn(reply) {
    UpdateFindingStatus(review_id, finding_id, status, reply)
  })
}

pub fn get_chat_context(
  store: Store,
  review_id: String,
  finding_id: String,
) -> Result(ChatContext, StoreError) {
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
) -> Result(List(ChatTurn), StoreError) {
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

pub fn subscribe(
  store: Store,
  review_id: String,
  client: Subject(SsePayload),
) -> Result(#(Int, ReviewRecord), StoreError) {
  actor.call(store, call_timeout_ms, fn(reply) {
    Subscribe(review_id, client, reply)
  })
}

pub fn unsubscribe(store: Store, review_id: String, sub_id: Int) -> Nil {
  actor.send(store, Unsubscribe(review_id, sub_id))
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

pub fn encode_review_summary(record: ReviewRecord) -> json.Json {
  let verdict = review.evaluate_bar(record.findings, record.bar)
  let lifecycle_str = case record.status {
    Running -> "running"
    Completed -> "completed"
    Failed(_) -> "failed"
  }
  json.object([
    #("id", json.string(record.id)),
    #("status", json.string(lifecycle_str)),
    #("base_ref", json.string(record.base_ref)),
    #("bar", json.string(review.bar_label(record.bar))),
    #("verdict", codec.encode_verdict(verdict, record.failures)),
    #("files_changed", json.int(record.files_changed)),
    #("finding_count", json.int(list.length(record.findings))),
    #("failure_count", json.int(list.length(record.failures))),
    #("completed_tasks", json.int(record.completed_tasks)),
    #("total_tasks", json.int(record.total_tasks)),
    #("runners", json.array(record.runner_labels, json.string)),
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

fn handle_message(
  state: ActorState,
  msg: Message,
) -> actor.Next(ActorState, Message) {
  case msg {
    CreateReview(params, reply) -> {
      let id = "rev-" <> int.to_string(state.next_review_id)
      let total = list.length(params.facets) * list.length(params.runner_specs)
      let record =
        ReviewRecord(
          id: id,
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
        enforce_review_cap(state.reviews, state.review_order, state.subscribers)
      let next_state =
        ActorState(
          ..state,
          next_review_id: state.next_review_id + 1,
          reviews: dict.insert(evicted_reviews, id, record),
          review_order: [id, ..evicted_order],
          subscribers: evicted_subs,
        )
      actor.send(reply, record)
      actor.continue(next_state)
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
      let records =
        list.filter_map(state.review_order, fn(id) {
          dict.get(state.reviews, id)
        })
      actor.send(reply, records)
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
          let payload =
            json.object([
              #("review_id", json.string(id)),
              #("completed_tasks", json.int(updated.completed_tasks)),
              #("total_tasks", json.int(updated.total_tasks)),
              #("item", encode_progress_item(item)),
            ])
            |> json.to_string
          broadcast(state.subscribers, id, SseEvent("progress", payload))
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
          let payload = updated |> encode_review_record |> json.to_string
          broadcast(state.subscribers, id, SseEvent("completed", payload))
          actor.continue(
            ActorState(
              ..state,
              reviews: dict.insert(state.reviews, id, updated),
            ),
          )
        }
      }

    FailReview(id, reason) ->
      case dict.get(state.reviews, id) {
        Error(Nil) -> actor.continue(state)
        Ok(record) -> {
          let updated = ReviewRecord(..record, status: Failed(reason))
          let payload =
            json.object([
              #("review_id", json.string(id)),
              #("status", json.string("failed")),
              #("error", json.string(reason)),
            ])
            |> json.to_string
          broadcast(state.subscribers, id, SseEvent("error", payload))
          actor.continue(
            ActorState(
              ..state,
              reviews: dict.insert(state.reviews, id, updated),
            ),
          )
        }
      }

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
              let payload =
                json.object([
                  #("review_id", json.string(review_id)),
                  #("finding", codec.encode_finding(updated_finding)),
                  #("verdict", codec.encode_verdict(verdict, updated.failures)),
                ])
                |> json.to_string
              broadcast(
                state.subscribers,
                review_id,
                SseEvent("finding_status", payload),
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
              let next_turns =
                list.append(existing, [
                  ChatTurn("user", string.trim(user_msg)),
                  ChatTurn("assistant", string.trim(assistant_msg)),
                ])
                |> keep_last(max_chat_messages_per_finding)
              let updated =
                ReviewRecord(
                  ..record,
                  chats: dict.insert(record.chats, finding_id, next_turns),
                )
              let payload =
                json.object([
                  #("review_id", json.string(review_id)),
                  #("finding_id", json.string(finding_id)),
                  #("messages", json.array(next_turns, encode_chat_turn)),
                ])
                |> json.to_string
              broadcast(state.subscribers, review_id, SseEvent("chat", payload))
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

    Subscribe(review_id, client, reply) ->
      case dict.get(state.reviews, review_id) {
        Error(Nil) -> {
          actor.send(reply, Error(NotFound("Review not found: " <> review_id)))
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
                Error(LimitReached(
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
                    Error(LimitReached("Invalid subscriber process")),
                  )
                  actor.continue(state)
                }
                Ok(pid) -> {
                  let sub_id = state.next_sub_id
                  let mon = process.monitor(pid)
                  let sub = Subscriber(sub_id, pid, mon, client)
                  let next_subs =
                    dict.insert(state.subscribers, review_id, [sub, ..current])
                  actor.send(reply, Ok(#(sub_id, record)))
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

    SubscriberDown(down) ->
      case down {
        process.ProcessDown(_mon, pid, _reason) -> {
          let cleaned =
            dict.fold(state.subscribers, dict.new(), fn(acc, rev_id, subs) {
              let alive = list.filter(subs, fn(s) { s.pid != pid })
              case alive {
                [] -> acc
                _ -> dict.insert(acc, rev_id, alive)
              }
            })
          actor.continue(ActorState(..state, subscribers: cleaned))
        }
        process.PortDown(_, _, _) -> actor.continue(state)
      }
  }
}

fn broadcast(
  subscribers: Dict(String, List(Subscriber)),
  review_id: String,
  payload: SsePayload,
) -> Nil {
  case dict.get(subscribers, review_id) {
    Error(Nil) -> Nil
    Ok(subs) -> list.each(subs, fn(sub) { process.send(sub.client, payload) })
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
