import buenzli/codec.{type HintAnswer}
import buenzli/proc
import buenzli/review.{type Facet, type Finding, type RunnerSource}
import buenzli/runner.{type RunnerSpec}
import gleam/dict.{type Dict}
import gleam/erlang/process.{type Monitor, type Pid, type Selector, type Subject}
import gleam/int
import gleam/list

pub type OrchestratorConfig {
  OrchestratorConfig(
    facets: List(Facet),
    runners: List(RunnerSpec),
    max_concurrency: Int,
    timeout_ms: Int,
  )
}

pub type RunResult {
  RunResult(
    findings: List(Finding),
    hint_answers: List(HintAnswer),
    takeaways: List(String),
    summaries: List(#(RunnerSource, String)),
    failures: List(#(RunnerSource, String)),
  )
}

pub type Executor =
  fn(RunnerSpec, Facet, String) -> Result(String, String)

pub type ProgressEvent {
  TaskStarted(source: RunnerSource)
  TaskCompleted(source: RunnerSource, finding_count: Int)
  TaskFailed(source: RunnerSource, reason: String)
}

pub type ProgressCallback =
  fn(ProgressEvent) -> Nil

type WorkItem {
  WorkItem(id: Int, spec: RunnerSpec, facet: Facet, source: RunnerSource)
}

type ActiveWorker {
  ActiveWorker(item: WorkItem, pid: Pid, monitor: Monitor, deadline_ms: Int)
}

type WorkerEvent {
  TaskFinished(id: Int, result: Result(String, String))
  WorkerDown(process.Down)
}

type PoolContext {
  PoolContext(
    concurrency: Int,
    timeout_ms: Int,
    prompts: Dict(Facet, String),
    executor: Executor,
    on_progress: ProgressCallback,
    subject: Subject(#(Int, Result(String, String))),
    selector: Selector(WorkerEvent),
  )
}

type Collector {
  Collector(
    findings: List(Finding),
    hint_answers: List(HintAnswer),
    takeaways: List(String),
    summaries: List(#(RunnerSource, String)),
    failures: List(#(RunnerSource, String)),
  )
}

pub fn run(
  config: OrchestratorConfig,
  build_prompt: fn(Facet) -> String,
  executor: Executor,
) -> RunResult {
  run_with_progress(config, build_prompt, executor, fn(_) { Nil })
}

pub fn run_with_progress(
  config: OrchestratorConfig,
  build_prompt: fn(Facet) -> String,
  executor: Executor,
  on_progress: ProgressCallback,
) -> RunResult {
  let reply_subject = process.new_subject()
  let _coordinator =
    process.spawn(fn() {
      let result = run_isolated(config, build_prompt, executor, on_progress)
      process.send(reply_subject, result)
    })
  process.receive_forever(reply_subject)
}

fn run_isolated(
  config: OrchestratorConfig,
  build_prompt: fn(Facet) -> String,
  executor: Executor,
  on_progress: ProgressCallback,
) -> RunResult {
  let concurrency = int.max(config.max_concurrency, 1)
  let timeout_ms = int.max(config.timeout_ms, 1)
  let items = build_work_items(config.runners, config.facets)
  let prompts =
    config.facets
    |> list.unique
    |> list.map(fn(facet) { #(facet, build_prompt(facet)) })
    |> dict.from_list

  let subject = process.new_subject()
  let selector =
    process.new_selector()
    |> process.select_map(subject, fn(msg) {
      let #(id, res) = msg
      TaskFinished(id, res)
    })
    |> process.select_monitors(WorkerDown)

  let ctx =
    PoolContext(
      concurrency: concurrency,
      timeout_ms: timeout_ms,
      prompts: prompts,
      executor: executor,
      on_progress: on_progress,
      subject: subject,
      selector: selector,
    )
  let initial =
    Collector(
      findings: [],
      hint_answers: [],
      takeaways: [],
      summaries: [],
      failures: [],
    )
  let final = drive_pool(items, dict.new(), dict.new(), ctx, initial)

  RunResult(
    findings: review.merge_findings(final.findings),
    hint_answers: list.reverse(final.hint_answers),
    takeaways: final.takeaways |> list.reverse |> list.unique,
    summaries: list.reverse(final.summaries),
    failures: list.reverse(final.failures),
  )
}

fn build_work_items(
  runners: List(RunnerSpec),
  facets: List(Facet),
) -> List(WorkItem) {
  let pairs =
    list.flat_map(runners, fn(spec) {
      list.map(facets, fn(facet) { #(spec, facet) })
    })
  list.index_map(pairs, fn(pair, idx) {
    let #(spec, facet) = pair
    WorkItem(
      id: idx,
      spec: spec,
      facet: facet,
      source: runner.to_source(spec, facet),
    )
  })
}

fn drive_pool(
  pending: List(WorkItem),
  active_by_id: Dict(Int, ActiveWorker),
  id_by_pid: Dict(Pid, Int),
  ctx: PoolContext,
  collector: Collector,
) -> Collector {
  let #(reaped_active, reaped_pids, reaped_collector) =
    reap_expired(
      active_by_id,
      id_by_pid,
      proc.monotonic_ms(),
      collector,
      ctx.on_progress,
    )

  let #(next_pending, next_active, next_pids) =
    fill_slots(pending, reaped_active, reaped_pids, ctx)

  case dict.is_empty(next_active) {
    True -> reaped_collector
    False -> {
      let wait_ms = next_wait_ms(next_active, proc.monotonic_ms())
      case process.selector_receive(from: ctx.selector, within: wait_ms) {
        Ok(TaskFinished(id, res)) ->
          case dict.get(next_active, id) {
            Error(Nil) ->
              drive_pool(
                next_pending,
                next_active,
                next_pids,
                ctx,
                reaped_collector,
              )
            Ok(worker) -> {
              process.demonitor_process(worker.monitor)
              let updated =
                record_outcome(
                  reaped_collector,
                  worker.item.source,
                  res,
                  ctx.on_progress,
                )
              drive_pool(
                next_pending,
                dict.delete(next_active, id),
                dict.delete(next_pids, worker.pid),
                ctx,
                updated,
              )
            }
          }
        Ok(WorkerDown(down)) ->
          handle_worker_down(
            down,
            next_pending,
            next_active,
            next_pids,
            ctx,
            reaped_collector,
          )
        Error(Nil) ->
          drive_pool(
            next_pending,
            next_active,
            next_pids,
            ctx,
            reaped_collector,
          )
      }
    }
  }
}

fn handle_worker_down(
  down: process.Down,
  pending: List(WorkItem),
  active_by_id: Dict(Int, ActiveWorker),
  id_by_pid: Dict(Pid, Int),
  ctx: PoolContext,
  collector: Collector,
) -> Collector {
  case down {
    process.ProcessDown(_mon, _pid, process.Normal) ->
      drive_pool(pending, active_by_id, id_by_pid, ctx, collector)
    process.ProcessDown(_mon, pid, _reason) ->
      case dict.get(id_by_pid, pid) {
        Error(Nil) ->
          drive_pool(pending, active_by_id, id_by_pid, ctx, collector)
        Ok(id) ->
          case dict.get(active_by_id, id) {
            Error(Nil) ->
              drive_pool(
                pending,
                active_by_id,
                dict.delete(id_by_pid, pid),
                ctx,
                collector,
              )
            Ok(worker) -> {
              let reason = "Worker process crashed unexpectedly"
              ctx.on_progress(TaskFailed(worker.item.source, reason))
              let updated =
                record_failure(collector, worker.item.source, reason)
              drive_pool(
                pending,
                dict.delete(active_by_id, id),
                dict.delete(id_by_pid, pid),
                ctx,
                updated,
              )
            }
          }
      }
    process.PortDown(_, _, _) ->
      drive_pool(pending, active_by_id, id_by_pid, ctx, collector)
  }
}

fn fill_slots(
  pending: List(WorkItem),
  active_by_id: Dict(Int, ActiveWorker),
  id_by_pid: Dict(Pid, Int),
  ctx: PoolContext,
) -> #(List(WorkItem), Dict(Int, ActiveWorker), Dict(Pid, Int)) {
  case pending, dict.size(active_by_id) < ctx.concurrency {
    [item, ..rest], True -> {
      let prompt_text = case dict.get(ctx.prompts, item.facet) {
        Ok(p) -> p
        Error(Nil) -> ""
      }
      let pid =
        process.spawn_unlinked(fn() {
          let outcome = ctx.executor(item.spec, item.facet, prompt_text)
          process.send(ctx.subject, #(item.id, outcome))
        })
      ctx.on_progress(TaskStarted(item.source))
      let monitor = process.monitor(pid)
      let worker =
        ActiveWorker(
          item: item,
          pid: pid,
          monitor: monitor,
          deadline_ms: proc.monotonic_ms() + ctx.timeout_ms,
        )
      fill_slots(
        rest,
        dict.insert(active_by_id, item.id, worker),
        dict.insert(id_by_pid, pid, item.id),
        ctx,
      )
    }
    _, _ -> #(pending, active_by_id, id_by_pid)
  }
}

fn next_wait_ms(active: Dict(Int, ActiveWorker), now: Int) -> Int {
  case dict.values(active) {
    [] -> 0
    [first, ..rest] -> {
      let min_deadline =
        list.fold(rest, first.deadline_ms, fn(acc, w) {
          int.min(acc, w.deadline_ms)
        })
      int.max(min_deadline - now, 0)
    }
  }
}

fn reap_expired(
  active: Dict(Int, ActiveWorker),
  pids: Dict(Pid, Int),
  now: Int,
  collector: Collector,
  on_progress: ProgressCallback,
) -> #(Dict(Int, ActiveWorker), Dict(Pid, Int), Collector) {
  list.fold(dict.values(active), #(active, pids, collector), fn(acc, worker) {
    let #(cur_active, cur_pids, cur_collector) = acc
    case worker.deadline_ms <= now {
      False -> acc
      True -> {
        process.demonitor_process(worker.monitor)
        process.kill(worker.pid)
        let reason = "Facet timed out"
        on_progress(TaskFailed(worker.item.source, reason))
        #(
          dict.delete(cur_active, worker.item.id),
          dict.delete(cur_pids, worker.pid),
          record_failure(cur_collector, worker.item.source, reason),
        )
      }
    }
  })
}

fn record_outcome(
  collector: Collector,
  source: RunnerSource,
  result: Result(String, String),
  on_progress: ProgressCallback,
) -> Collector {
  case result {
    Error(err) -> {
      on_progress(TaskFailed(source, err))
      record_failure(collector, source, err)
    }
    Ok(raw_json) ->
      case codec.decode_facet_output(raw_json, source) {
        Error(err) -> {
          on_progress(TaskFailed(source, err))
          record_failure(collector, source, err)
        }
        Ok(out) -> {
          on_progress(TaskCompleted(source, list.length(out.findings)))
          Collector(
            findings: list.append(out.findings, collector.findings),
            hint_answers: prepend_preserving_order(
              out.hint_answers,
              collector.hint_answers,
            ),
            takeaways: prepend_preserving_order(
              out.takeaways,
              collector.takeaways,
            ),
            summaries: case out.summary {
              "" -> collector.summaries
              text -> [#(source, text), ..collector.summaries]
            },
            failures: collector.failures,
          )
        }
      }
  }
}

fn prepend_preserving_order(items: List(a), acc: List(a)) -> List(a) {
  list.fold(items, acc, fn(cur, item) { [item, ..cur] })
}

fn record_failure(
  collector: Collector,
  source: RunnerSource,
  reason: String,
) -> Collector {
  Collector(..collector, failures: [#(source, reason), ..collector.failures])
}
