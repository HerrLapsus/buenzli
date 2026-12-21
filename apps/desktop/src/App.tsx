import {
  For,
  Show,
  createEffect,
  createMemo,
  createSignal,
  onCleanup,
  onMount,
} from "solid-js";
import {
  type ConfigResponse,
  type Finding,
  type FindingStatus,
  type HealthResponse,
  type ReviewRecord,
  type ReviewSummary,
  type StartReviewPayload,
  fetchConfig,
  fetchHealth,
  fetchReview,
  fetchSettledIds,
  formatFindingForAgent,
  getApiBase,
  isConsensusFinding,
  listReviews,
  sendFindingChat,
  sourceModelKey,
  startReview,
  subscribeReviewEvents,
  uniqueModelKeys,
  updateFindingStatus,
} from "./api";
import { DiffSnippet } from "./components/DiffSnippet";
import { FindingChat } from "./components/FindingChat";
import { ReviewLauncher } from "./components/ReviewLauncher";

type AgreementFilter = "all" | "consensus" | "unique";

export default function App() {
  const [health, setHealth] = createSignal<HealthResponse | null>(null);
  const [config, setConfig] = createSignal<ConfigResponse | null>(null);
  const [connectError, setConnectError] = createSignal<string | null>(null);
  const [streamConnected, setStreamConnected] = createSignal(false);

  const [reviews, setReviews] = createSignal<ReviewSummary[]>([]);
  const [activeReview, setActiveReview] = createSignal<ReviewRecord | null>(null);
  const [selectedFindingId, setSelectedFindingId] = createSignal<string | null>(null);

  const [showLauncher, setShowLauncher] = createSignal(false);
  const [startingReview, setStartingReview] = createSignal(false);
  const [launcherError, setLauncherError] = createSignal<string | null>(null);

  const [facetFilter, setFacetFilter] = createSignal<string>("all");
  const [modelFilter, setModelFilter] = createSignal<string>("all");
  const [agreementFilter, setAgreementFilter] = createSignal<AgreementFilter>("all");
  const [hideSettled, setHideSettled] = createSignal<boolean>(false);

  const [statusBusy, setStatusBusy] = createSignal(false);
  const [actionNotice, setActionNotice] = createSignal<string | null>(null);
  const [chatBusy, setChatBusy] = createSignal(false);
  const [chatError, setChatError] = createSignal<string | null>(null);

  let noticeTimer: number | undefined;
  const flashNotice = (msg: string) => {
    setActionNotice(msg);
    if (noticeTimer !== undefined) {
      window.clearTimeout(noticeTimer);
    }
    noticeTimer = window.setTimeout(() => setActionNotice(null), 2600);
  };

  onCleanup(() => {
    if (noticeTimer !== undefined) {
      window.clearTimeout(noticeTimer);
    }
  });

  const refreshConnection = async () => {
    setConnectError(null);
    try {
      const [h, cfg, existing] = await Promise.all([
        fetchHealth(),
        fetchConfig(),
        listReviews(),
      ]);
      setHealth(h);
      setConfig(cfg);
      setReviews(existing);
      if (!activeReview() && existing.length > 0) {
        const latest = await fetchReview(existing[0].id);
        setActiveReview(latest);
      } else if (!activeReview() && existing.length === 0) {
        setShowLauncher(true);
      }
    } catch (err) {
      setHealth(null);
      setConnectError(
        err instanceof Error ? err.message : "Unable to reach buenzli backend",
      );
    }
  };

  onMount(() => {
    void refreshConnection();
  });

  // Subscribe to SSE updates only when switching to a different review ID
  const activeReviewId = createMemo(() => activeReview()?.id ?? null);
  createEffect(() => {
    const revId = activeReviewId();
    if (!revId) {
      setStreamConnected(false);
      return;
    }
    const unsubscribe = subscribeReviewEvents(revId, {
      onConnectionState: (ok) => setStreamConnected(ok),
      onSnapshot: (record) => {
        setActiveReview(record);
      },
      onProgress: (ev) => {
        setActiveReview((prev) => {
          if (!prev || prev.id !== ev.review_id) return prev;
          const nextProgress = [...prev.progress, ev.item].slice(-64);
          return {
            ...prev,
            completed_tasks: ev.completed_tasks,
            total_tasks: ev.total_tasks,
            progress: nextProgress,
          };
        });
      },
      onCompleted: (record) => {
        setActiveReview(record);
        void listReviews()
          .then(setReviews)
          .catch(() => {});
      },
      onFindingStatus: (ev) => {
        setActiveReview((prev) => {
          if (!prev || prev.id !== ev.review_id) return prev;
          return {
            ...prev,
            verdict: ev.verdict,
            findings: prev.findings.map((f) =>
              f.id === ev.finding.id ? ev.finding : f,
            ),
          };
        });
      },
      onChat: (ev) => {
        setActiveReview((prev) => {
          if (!prev || prev.id !== ev.review_id) return prev;
          return {
            ...prev,
            chats: { ...prev.chats, [ev.finding_id]: ev.messages },
          };
        });
      },
      onReviewError: (ev) => {
        setActiveReview((prev) => {
          if (!prev || prev.id !== ev.review_id) return prev;
          return { ...prev, status: "failed", error: ev.error };
        });
      },
    });
    onCleanup(unsubscribe);
  });

  // Facets and models present in active review
  const facetCounts = createMemo(() => {
    const counts = new Map<string, number>();
    for (const f of activeReview()?.findings ?? []) {
      counts.set(f.facet, (counts.get(f.facet) ?? 0) + 1);
    }
    return counts;
  });

  const modelKeysInReview = createMemo(() => {
    const keys = new Set<string>();
    for (const f of activeReview()?.findings ?? []) {
      for (const s of f.sources) {
        keys.add(sourceModelKey(s));
      }
    }
    return Array.from(keys).sort();
  });

  const filteredFindings = createMemo(() => {
    const list = activeReview()?.findings ?? [];
    const facet = facetFilter();
    const model = modelFilter();
    const agreement = agreementFilter();
    const skipSettled = hideSettled();

    return list.filter((f) => {
      if (facet !== "all" && f.facet !== facet) return false;
      if (model !== "all" && !uniqueModelKeys(f.sources).includes(model)) {
        return false;
      }
      if (agreement === "consensus" && !isConsensusFinding(f)) return false;
      if (agreement === "unique" && isConsensusFinding(f)) return false;
      if (skipSettled && (f.status === "dismissed" || f.status === "fixed")) {
        return false;
      }
      return true;
    });
  });

  // Keep selectedFindingId valid as filters or reviews change
  createEffect(() => {
    const list = filteredFindings();
    const current = selectedFindingId();
    if (list.length === 0) {
      setSelectedFindingId(null);
      return;
    }
    if (!current || !list.some((f) => f.id === current)) {
      setSelectedFindingId(list[0].id);
      setChatError(null);
    }
  });

  // Keyboard navigation (j / k) when not typing in an input
  onMount(() => {
    const onKeyDown = (e: KeyboardEvent) => {
      const target = e.target as HTMLElement | null;
      if (
        target &&
        (target.tagName === "INPUT" ||
          target.tagName === "TEXTAREA" ||
          target.tagName === "SELECT" ||
          target.isContentEditable)
      ) {
        return;
      }
      const list = filteredFindings();
      if (list.length === 0) return;
      const idx = list.findIndex((f) => f.id === selectedFindingId());
      if (e.key === "j" || e.key === "ArrowDown") {
        e.preventDefault();
        const next = list[Math.min(idx + 1, list.length - 1)];
        setSelectedFindingId(next.id);
      } else if (e.key === "k" || e.key === "ArrowUp") {
        e.preventDefault();
        const prev = list[Math.max(idx - 1, 0)];
        setSelectedFindingId(prev.id);
      }
    };
    window.addEventListener("keydown", onKeyDown);
    onCleanup(() => window.removeEventListener("keydown", onKeyDown));
  });

  const selectedFinding = createMemo<Finding | undefined>(() =>
    filteredFindings().find((f) => f.id === selectedFindingId()),
  );

  const carriedSettledIds = createMemo(() => {
    const rev = activeReview();
    if (!rev) return [];
    return rev.findings
      .filter((f) => f.status === "dismissed" || f.status === "fixed")
      .map((f) => f.id);
  });

  const handleStartReview = async (payload: StartReviewPayload) => {
    setStartingReview(true);
    setLauncherError(null);
    try {
      const created = await startReview(payload);
      setActiveReview(created);
      setShowLauncher(false);
      setFacetFilter("all");
      setModelFilter("all");
      setAgreementFilter("all");
      const updated = await listReviews();
      setReviews(updated);
    } catch (err) {
      setLauncherError(
        err instanceof Error ? err.message : "Failed to start review",
      );
    } finally {
      setStartingReview(false);
    }
  };

  const handleSelectReview = async (id: string) => {
    if (!id) return;
    try {
      const rec = await fetchReview(id);
      setActiveReview(rec);
      setFacetFilter("all");
      setModelFilter("all");
      setAgreementFilter("all");
      setChatError(null);
    } catch (err) {
      flashNotice(
        err instanceof Error ? err.message : "Failed to load review",
      );
    }
  };

  const handleStatusChange = async (status: FindingStatus) => {
    const rev = activeReview();
    const finding = selectedFinding();
    if (!rev || !finding || statusBusy()) return;
    setStatusBusy(true);
    try {
      const res = await updateFindingStatus(rev.id, finding.id, status);
      setActiveReview((prev) => {
        if (!prev || prev.id !== rev.id) return prev;
        return {
          ...prev,
          verdict: res.verdict,
          findings: prev.findings.map((f) =>
            f.id === res.finding.id ? res.finding : f,
          ),
        };
      });
      flashNotice(`Marked finding as ${status}`);
    } catch (err) {
      flashNotice(
        err instanceof Error ? err.message : "Failed to update status",
      );
    } finally {
      setStatusBusy(false);
    }
  };

  const handleCopyForAgent = async () => {
    const rev = activeReview();
    const finding = selectedFinding();
    if (!rev || !finding) return;
    const text = formatFindingForAgent(finding, rev.snippets[finding.id]);
    try {
      await navigator.clipboard.writeText(text);
      flashNotice("Copied finding + diff hunk for agent");
    } catch {
      flashNotice("Clipboard permission denied");
    }
  };

  const handleExportSettled = async () => {
    const rev = activeReview();
    if (!rev) return;
    try {
      const data = await fetchSettledIds(rev.id);
      await navigator.clipboard.writeText(JSON.stringify(data, null, 2));
      flashNotice(`Copied ${data.settled_ids.length} settled ID(s) as JSON`);
    } catch (err) {
      flashNotice(
        err instanceof Error ? err.message : "Failed to export settled IDs",
      );
    }
  };

  const handleSendChat = async (message: string, runnerOverride?: string) => {
    const rev = activeReview();
    const finding = selectedFinding();
    if (!rev || !finding) return;
    setChatBusy(true);
    setChatError(null);
    try {
      const res = await sendFindingChat(
        rev.id,
        finding.id,
        message,
        runnerOverride,
      );
      setActiveReview((prev) => {
        if (!prev || prev.id !== rev.id) return prev;
        return {
          ...prev,
          chats: { ...prev.chats, [finding.id]: res.messages },
        };
      });
    } catch (err) {
      const msg = err instanceof Error ? err.message : "Chat request failed";
      setChatError(msg);
      throw err;
    } finally {
      setChatBusy(false);
    }
  };

  const progressPercent = () => {
    const rev = activeReview();
    if (!rev || rev.total_tasks <= 0) return 0;
    return Math.min(100, Math.round((rev.completed_tasks / rev.total_tasks) * 100));
  };

  return (
    <div class="workbench">
      <header class="topbar">
        <div class="brand-group">
          <span class="badge">buenzli</span>
          <Show when={health()}>
            {(h) => (
              <span class="repo-pill" title={`Backend v${h().version}`}>
                {h().repo}
              </span>
            )}
          </Show>
          <span
            class={`conn-pill ${health() ? (streamConnected() ? "conn-live" : "conn-ok") : "conn-off"}`}
          >
            {health()
              ? streamConnected()
                ? "SSE Live"
                : "Connected"
              : "Backend Offline"}
          </span>
        </div>

        <div class="topbar-actions">
          <Show when={reviews().length > 0}>
            <select
              aria-label="Select review run"
              class="review-select"
              value={activeReview()?.id ?? ""}
              onChange={(e) => void handleSelectReview(e.currentTarget.value)}
            >
              <For each={reviews()}>
                {(r) => (
                  <option value={r.id}>
                    {r.id} · {r.base_ref} ({r.finding_count} findings · {r.verdict.status})
                  </option>
                )}
              </For>
            </select>
          </Show>

          <Show when={activeReview()}>
            <button
              type="button"
              class="btn btn-secondary"
              onClick={() => void handleExportSettled()}
            >
              Copy Settled JSON
            </button>
          </Show>

          <button
            type="button"
            class="btn btn-primary"
            onClick={() => setShowLauncher((v) => !v)}
            disabled={!health()}
          >
            {showLauncher() ? "Hide Launcher" : "+ New Review"}
          </button>
        </div>
      </header>

      <Show when={actionNotice()}>
        {(msg) => (
          <div class="toast" role="status">
            {msg()}
          </div>
        )}
      </Show>

      <Show when={connectError()}>
        {(err) => (
          <section class="offline-card">
            <h2>Gleam Backend Not Reachable</h2>
            <p>
              Could not connect to <code>{getApiBase()}</code> ({err()}). Start the local loopback backend in your repository:
            </p>
            <pre class="cmd-block">make serve</pre>
            <p class="muted">
              Or run <code>cd backend &amp;&amp; gleam run -- serve --repo .. --port 4800</code>.
            </p>
            <button
              type="button"
              class="btn btn-primary"
              onClick={() => void refreshConnection()}
            >
              Retry Connection
            </button>
          </section>
        )}
      </Show>

      <Show when={showLauncher() && health()}>
        <ReviewLauncher
          config={config()}
          starting={startingReview()}
          error={launcherError()}
          carriedSettledIds={carriedSettledIds()}
          onStart={handleStartReview}
          onClose={() => setShowLauncher(false)}
        />
      </Show>

      <Show when={activeReview()}>
        {(rev) => (
          <>
            <section class="verdict-strip">
              <div class="verdict-left">
                <span class={`verdict-badge verdict-${rev().verdict.status}`}>
                  {rev().verdict.status.toUpperCase()}
                </span>
                <span class="verdict-meta">
                  bar: <strong>{rev().bar}</strong> · base: <code>{rev().base_ref}</code> ·{" "}
                  {rev().files_changed} file(s) · {rev().findings.length} finding(s)
                </span>
                <Show when={rev().runners.length > 1}>
                  <span class="compare-badge">
                    Comparing {rev().runners.length} models
                  </span>
                </Show>
              </div>

              <Show when={rev().status === "running"}>
                <div class="progress-wrap">
                  <div class="progress-bar">
                    <div
                      class="progress-fill"
                      style={{ width: `${progressPercent()}%` }}
                    />
                  </div>
                  <span class="progress-label">
                    {rev().completed_tasks}/{rev().total_tasks} facets
                  </span>
                </div>
              </Show>

              <Show when={rev().status === "failed" && rev().error}>
                <span class="inline-error">{rev().error}</span>
              </Show>
            </section>

            <Show
              when={
                rev().failures.length > 0 ||
                rev().hint_answers.length > 0 ||
                rev().takeaways.length > 0
              }
            >
              <details class="meta-drawer">
                <summary>
                  Review Context — {rev().hint_answers.length} hint answer(s),{" "}
                  {rev().takeaways.length} takeaway(s), {rev().failures.length} failure(s)
                </summary>
                <div class="meta-drawer-grid">
                  <Show when={rev().hint_answers.length > 0}>
                    <div>
                      <h4>Hint Answers</h4>
                      <ul>
                        <For each={rev().hint_answers}>
                          {(ha) => (
                            <li>
                              <strong>{ha.hint}:</strong> {ha.answer}
                            </li>
                          )}
                        </For>
                      </ul>
                    </div>
                  </Show>
                  <Show when={rev().takeaways.length > 0}>
                    <div>
                      <h4>Worth Remembering</h4>
                      <ul>
                        <For each={rev().takeaways}>
                          {(t) => <li>{t}</li>}
                        </For>
                      </ul>
                    </div>
                  </Show>
                  <Show when={rev().failures.length > 0}>
                    <div>
                      <h4>Runner / Facet Failures</h4>
                      <ul>
                        <For each={rev().failures}>
                          {(f) => (
                            <li class="failure-item">
                              <strong>
                                {sourceModelKey(f.source)} ({f.source.facet}):
                              </strong>{" "}
                              {f.reason}
                            </li>
                          )}
                        </For>
                      </ul>
                    </div>
                  </Show>
                </div>
              </details>
            </Show>

            <section class="filter-bar">
              <div class="chip-row">
                <button
                  type="button"
                  class={`chip ${facetFilter() === "all" ? "chip-active" : ""}`}
                  onClick={() => setFacetFilter("all")}
                >
                  All facets ({rev().findings.length})
                </button>
                <For each={rev().facets}>
                  {(facet) => (
                    <button
                      type="button"
                      class={`chip ${facetFilter() === facet ? "chip-active" : ""}`}
                      onClick={() => setFacetFilter(facet)}
                    >
                      {facet} ({facetCounts().get(facet) ?? 0})
                    </button>
                  )}
                </For>
              </div>

              <div class="filter-right">
                <Show when={modelKeysInReview().length > 1}>
                  <select
                    aria-label="Filter by model"
                    value={modelFilter()}
                    onChange={(e) => setModelFilter(e.currentTarget.value)}
                  >
                    <option value="all">All models</option>
                    <For each={modelKeysInReview()}>
                      {(m) => <option value={m}>{m}</option>}
                    </For>
                  </select>
                  <select
                    aria-label="Filter by model agreement"
                    value={agreementFilter()}
                    onChange={(e) =>
                      setAgreementFilter(e.currentTarget.value as AgreementFilter)
                    }
                  >
                    <option value="all">All agreement</option>
                    <option value="consensus">Multi-model consensus</option>
                    <option value="unique">Single-model unique</option>
                  </select>
                </Show>

                <label class="field-checkbox compact-check">
                  <input
                    type="checkbox"
                    checked={hideSettled()}
                    onChange={(e) => setHideSettled(e.currentTarget.checked)}
                  />
                  <span>Hide settled</span>
                </label>
              </div>
            </section>

            <main class="split-pane">
              <aside class="finding-list" aria-label="Review findings">
                <Show
                  when={filteredFindings().length > 0}
                  fallback={
                    <div class="empty-pane">
                      <Show
                        when={rev().status === "running"}
                        fallback={<p>No findings match the current filters.</p>}
                      >
                        <p>Specialist agents are reviewing your diff…</p>
                        <Show when={rev().progress.length > 0}>
                          <ul class="progress-log">
                            <For each={rev().progress.slice(-6)}>
                              {(p) => (
                                <li>
                                  <code>{p.source.facet}</code> ({sourceModelKey(p.source)}):{" "}
                                  {p.detail}
                                </li>
                              )}
                            </For>
                          </ul>
                        </Show>
                      </Show>
                    </div>
                  }
                >
                  <For each={filteredFindings()}>
                    {(finding) => {
                      const models = uniqueModelKeys(finding.sources);
                      const consensus = models.length > 1;
                      return (
                        <button
                          type="button"
                          class={`finding-card ${selectedFindingId() === finding.id ? "finding-selected" : ""} finding-status-${finding.status}`}
                          onClick={() => {
                            setSelectedFindingId(finding.id);
                            setChatError(null);
                          }}
                        >
                          <div class="finding-card-top">
                            <span class={`sev-pill sev-${finding.severity}`}>
                              {finding.severity}
                            </span>
                            <span class="facet-tag">{finding.facet}</span>
                            <Show when={finding.status !== "open"}>
                              <span class={`status-pill status-${finding.status}`}>
                                {finding.status}
                              </span>
                            </Show>
                            <Show when={consensus}>
                              <span class="consensus-pill">
                                Consensus ×{models.length}
                              </span>
                            </Show>
                          </div>
                          <div class="finding-title">{finding.title}</div>
                          <div class="finding-loc">
                            {finding.path}:{finding.start_line}–{finding.end_line}
                          </div>
                          <div class="provenance-row">
                            <For each={models}>
                              {(m) => <span class="model-tag">{m}</span>}
                            </For>
                          </div>
                        </button>
                      );
                    }}
                  </For>
                </Show>
              </aside>

              <section class="detail-pane">
                <Show
                  when={selectedFinding()}
                  fallback={
                    <div class="empty-pane">
                      <p>Select a finding (or press <code>j</code>/<code>k</code>) to inspect its referenced code hunk and chat with an agent.</p>
                    </div>
                  }
                >
                  {(finding) => {
                    const snippet = () => rev().snippets[finding().id];
                    const messages = () => rev().chats[finding().id] ?? [];
                    const models = () => uniqueModelKeys(finding().sources);
                    return (
                      <div class="detail-inner">
                        <header class="detail-head">
                          <div class="detail-badges">
                            <span class={`sev-pill sev-${finding().severity}`}>
                              {finding().severity}
                            </span>
                            <span class="facet-tag">{finding().facet}</span>
                            <span class={`status-pill status-${finding().status}`}>
                              {finding().status}
                            </span>
                            <Show when={models().length > 1}>
                              <span class="consensus-pill">
                                Multi-model agreement ({models().length})
                              </span>
                            </Show>
                          </div>
                          <h2>{finding().title}</h2>
                          <div class="detail-meta">
                            <span>
                              <code>
                                {finding().path}:{finding().start_line}–{finding().end_line}
                              </code>
                            </span>
                            <span>Impact: {finding().impact}</span>
                            <span>Likelihood: {finding().likelihood}</span>
                          </div>
                          <div class="provenance-row">
                            <For each={finding().sources}>
                              {(s) => (
                                <span class="model-tag">
                                  {sourceModelKey(s)} ({s.facet})
                                </span>
                              )}
                            </For>
                          </div>
                        </header>

                        <div class="action-bar">
                          <button
                            type="button"
                            class="btn btn-secondary"
                            disabled={statusBusy() || finding().status === "accepted"}
                            onClick={() => void handleStatusChange("accepted")}
                          >
                            Accept
                          </button>
                          <button
                            type="button"
                            class="btn btn-secondary"
                            disabled={statusBusy() || finding().status === "dismissed"}
                            onClick={() => void handleStatusChange("dismissed")}
                          >
                            Dismiss (Settle)
                          </button>
                          <button
                            type="button"
                            class="btn btn-secondary"
                            disabled={statusBusy() || finding().status === "fixed"}
                            onClick={() => void handleStatusChange("fixed")}
                          >
                            Mark Fixed
                          </button>
                          <Show when={finding().status !== "open"}>
                            <button
                              type="button"
                              class="btn btn-ghost"
                              disabled={statusBusy()}
                              onClick={() => void handleStatusChange("open")}
                            >
                              Reopen
                            </button>
                          </Show>
                          <button
                            type="button"
                            class="btn btn-primary action-push-right"
                            onClick={() => void handleCopyForAgent()}
                          >
                            Copy for Agent
                          </button>
                        </div>

                        <Show when={finding().rationale}>
                          <section class="rationale-box">
                            <h3>Rationale</h3>
                            <p>{finding().rationale}</p>
                          </section>
                        </Show>

                        <DiffSnippet
                          snippet={snippet()}
                          fallbackPath={finding().path}
                          startLine={finding().start_line}
                          endLine={finding().end_line}
                        />

                        <Show when={finding().suggestion}>
                          {(code) => (
                            <section class="suggestion-box">
                              <h3>Suggested Fix</h3>
                              <pre>{code()}</pre>
                            </section>
                          )}
                        </Show>

                        <FindingChat
                          findingId={finding().id}
                          messages={messages()}
                          runners={config()?.runners ?? []}
                          reviewRunners={rev().runners}
                          busy={chatBusy()}
                          error={chatError()}
                          onSend={handleSendChat}
                        />
                      </div>
                    );
                  }}
                </Show>
              </section>
            </main>
          </>
        )}
      </Show>
    </div>
  );
}
