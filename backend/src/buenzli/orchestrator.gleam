import buenzli/codec.{type HintAnswer}
import buenzli/proc
import buenzli/review.{type Facet, type Finding, type RunnerSource}
import buenzli/runner.{type RunnerSpec}
import gleam/dict.{type Dict}
import gleam/erlang/process.{type Monitor, type Pid, type Selector, type Subject}
import gleam/int
import gleam/list
import gleam/string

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

  let initial =
    Collector(
      findings: [],
      hint_answers: [],
      takeaways: [],
      summaries: [],
      failures: [],
    )
  let final =
    drive_pool(
      items,
      dict.new(),
      dict.new(),
      concurrency,
      timeout_ms,
      prompts,
      executor,
      subject,
      selector,
      initial,
    )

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
  concurrency: Int,
  timeout_ms: Int,
  prompts: Dict(Facet, String),
  executor: Executor,
  subject: Subject(#(Int, Result(String, String))),
  selector: Selector(WorkerEvent),
  collector: Collector,
) -> Collector {
  let #(next_pending, next_active, next_pids) =
    fill_slots(
      pending,
      active_by_id,
      id_by_pid,
      concurrency,
      timeout_ms,
      prompts,
      executor,
      subject,
    )

  case dict.is_empty(next_active) {
    True -> collector
    False -> {
      let now = proc.monotonic_ms()
      let wait_ms = next_wait_ms(next_active, now)
      case process.selector_receive(from: selector, within: wait_ms) {
        Ok(TaskFinished(id, res)) ->
          case dict.get(next_active, id) {
            Error(Nil) ->
              drive_pool(
                next_pending,
                next_active,
                next_pids,
                concurrency,
                timeout_ms,
                prompts,
                executor,
                subject,
                selector,
                collector,
              )
            Ok(worker) -> {
              process.demonitor_process(worker.monitor)
              let trimmed_active = dict.delete(next_active, id)
              let trimmed_pids = dict.delete(next_pids, worker.pid)
              let updated = record_outcome(collector, worker.item.source, res)
              drive_pool(
                next_pending,
                trimmed_active,
                trimmed_pids,
                concurrency,
                timeout_ms,
                prompts,
                executor,
                subject,
                selector,
                updated,
              )
            }
          }
        Ok(WorkerDown(down)) ->
          case down {
            process.ProcessDown(_mon, _pid, process.Normal) ->
              drive_pool(
                next_pending,
                next_active,
                next_pids,
                concurrency,
                timeout_ms,
                prompts,
                executor,
                subject,
                selector,
                collector,
              )
            process.ProcessDown(_mon, pid, reason) ->
              case dict.get(next_pids, pid) {
                Error(Nil) ->
                  drive_pool(
                    next_pending,
                    next_active,
                    next_pids,
                    concurrency,
                    timeout_ms,
                    prompts,
                    executor,
                    subject,
                    selector,
                    collector,
                  )
                Ok(id) ->
                  case dict.get(next_active, id) {
                    Error(Nil) ->
                      drive_pool(
                        next_pending,
                        next_active,
                        dict.delete(next_pids, pid),
                        concurrency,
                        timeout_ms,
                        prompts,
                        executor,
                        subject,
                        selector,
                        collector,
                      )
                    Ok(worker) -> {
                      let trimmed_active = dict.delete(next_active, id)
                      let trimmed_pids = dict.delete(next_pids, pid)
                      let err =
                        "Worker process crashed: " <> string.inspect(reason)
                      let updated =
                        record_failure(collector, worker.item.source, err)
                      drive_pool(
                        next_pending,
                        trimmed_active,
                        trimmed_pids,
                        concurrency,
                        timeout_ms,
                        prompts,
                        executor,
                        subject,
                        selector,
                        updated,
                      )
                    }
                  }
              }
            process.PortDown(_, _, _) ->
              drive_pool(
                next_pending,
                next_active,
                next_pids,
                concurrency,
                timeout_ms,
                prompts,
                executor,
                subject,
                selector,
                collector,
              )
          }
        Error(Nil) -> {
          let #(alive_active, alive_pids, updated) =
            reap_expired(next_active, next_pids, proc.monotonic_ms(), collector)
          drive_pool(
            next_pending,
            alive_active,
            alive_pids,
            concurrency,
            timeout_ms,
            prompts,
            executor,
            subject,
            selector,
            updated,
          )
        }
      }
    }
  }
}

fn fill_slots(
  pending: List(WorkItem),
  active_by_id: Dict(Int, ActiveWorker),
  id_by_pid: Dict(Pid, Int),
  concurrency: Int,
  timeout_ms: Int,
  prompts: Dict(Facet, String),
  executor: Executor,
  subject: Subject(#(Int, Result(String, String))),
) -> #(List(WorkItem), Dict(Int, ActiveWorker), Dict(Pid, Int)) {
  case pending, dict.size(active_by_id) < concurrency {
    [item, ..rest], True -> {
      let prompt_text = case dict.get(prompts, item.facet) {
        Ok(p) -> p
        Error(Nil) -> ""
      }
      let pid =
        process.spawn_unlinked(fn() {
          let outcome = executor(item.spec, item.facet, prompt_text)
          process.send(subject, #(item.id, outcome))
        })
      let monitor = process.monitor(pid)
      let worker =
        ActiveWorker(
          item: item,
          pid: pid,
          monitor: monitor,
          deadline_ms: proc.monotonic_ms() + timeout_ms,
        )
      fill_slots(
        rest,
        dict.insert(active_by_id, item.id, worker),
        dict.insert(id_by_pid, pid, item.id),
        concurrency,
        timeout_ms,
        prompts,
        executor,
        subject,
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
) -> #(Dict(Int, ActiveWorker), Dict(Pid, Int), Collector) {
  list.fold(dict.values(active), #(active, pids, collector), fn(acc, worker) {
    let #(cur_active, cur_pids, cur_collector) = acc
    case worker.deadline_ms <= now {
      False -> acc
      True -> {
        process.demonitor_process(worker.monitor)
        process.kill(worker.pid)
        #(
          dict.delete(cur_active, worker.item.id),
          dict.delete(cur_pids, worker.pid),
          record_failure(cur_collector, worker.item.source, "Facet timed out"),
        )
      }
    }
  })
}

fn record_outcome(
  collector: Collector,
  source: RunnerSource,
  result: Result(String, String),
) -> Collector {
  case result {
    Error(err) -> record_failure(collector, source, err)
    Ok(raw_json) ->
      case codec.decode_facet_output(raw_json, source) {
        Error(err) -> record_failure(collector, source, err)
        Ok(out) ->
          Collector(
            findings: list.append(out.findings, collector.findings),
            hint_answers: list.append(out.hint_answers, collector.hint_answers),
            takeaways: list.append(out.takeaways, collector.takeaways),
            summaries: case out.summary {
              "" -> collector.summaries
              text -> [#(source, text), ..collector.summaries]
            },
            failures: collector.failures,
          )
      }
  }
}

fn record_failure(
  collector: Collector,
  source: RunnerSource,
  reason: String,
) -> Collector {
  Collector(..collector, failures: [#(source, reason), ..collector.failures])
}
