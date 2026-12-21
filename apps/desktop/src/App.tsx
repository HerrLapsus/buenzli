import {
  For,
  Show,
  createEffect,
  createMemo,
  createSelector,
  createSignal,
  on,
  onCleanup,
  onMount,
} from "solid-js";
import { createStore, reconcile } from "solid-js/store";
import {
  copyTextToClipboard,
  fetchConfig,
  fetchHealth,
  fetchManagedBackendStatus,
  fetchPostMergeCheck,
  fetchReview,
  getApiBase,
  isTauriRuntime,
  listReviews,
  sendFindingChat,
  setApiBase,
  startManagedBackend,
  startReview,
  subscribeReviewEvents,
  switchRepo,
  updateFindingStatus,
} from "./api";
import { DiffSnippet } from "./components/DiffSnippet";
import { FindingChat } from "./components/FindingChat";
import { ReviewLauncher } from "./components/ReviewLauncher";
import {
  formatFindingForAgent,
  sourceModelKey,
  uniqueModelKeys,
} from "./helpers";
import type {
  ConfigResponse,
  Finding,
  FindingStatus,
  HealthResponse,
  PostMergeReport,
  ReviewRecord,
  ReviewSummary,
  StartReviewPayload,
} from "./types";

type AgreementFilter = "all" | "consensus" | "unique";

function toErrorMessage(err: unknown, fallback: string): string {
  if (typeof err === "string" && err.trim().length > 0) {
    return err;
  }
  if (err instanceof Error && err.message.trim().length > 0) {
    return err.message;
  }
  return fallback;
}

export default function App() {
  const [apiBaseUrl, setApiBaseUrl] = createSignal(getApiBase());
  const [health, setHealth] = createSignal<HealthResponse | null>(null);
  const [config, setConfig] = createSignal<ConfigResponse | null>(null);
  const [connectError, setConnectError] = createSignal<string | null>(null);
  const [startingBackend, setStartingBackend] = createSignal(false);
  const [streamConnected, setStreamConnected] = createSignal(false);

  const [reviews, setReviews] = createSignal<ReviewSummary[]>([]);
  const [reviewStore, setReviewStore] = createStore<{
    review: ReviewRecord | null;
  }>({ review: null });
  const [selectedFindingId, setSelectedFindingId] = createSignal<string | null>(
    null,
  );

  const [showLauncher, setShowLauncher] = createSignal(false);
  const [startingReview, setStartingReview] = createSignal(false);
  const [launcherError, setLauncherError] = createSignal<string | null>(null);

  const [showPostMerge, setShowPostMerge] = createSignal(false);
  const [postMergeTarget, setPostMergeTarget] = createSignal("");
  const [postMergeBusy, setPostMergeBusy] = createSignal(false);
  const [postMergeReport, setPostMergeReport] =
    createSignal<PostMergeReport | null>(null);
  const [postMergeError, setPostMergeError] = createSignal<string | null>(null);

  const [showRepoSwitcher, setShowRepoSwitcher] = createSignal(false);
  const [repoInput, setRepoInput] = createSignal("");
  const [repoSwitching, setRepoSwitching] = createSignal(false);
  const [repoSwitchError, setRepoSwitchError] = createSignal<string | null>(
    null,
  );
  let restoredSavedRepo = false;

  const [facetFilter, setFacetFilter] = createSignal<string>("all");
  const [modelFilter, setModelFilter] = createSignal<string>("all");
  const [agreementFilter, setAgreementFilter] =
    createSignal<AgreementFilter>("all");
  const [hideSettled, setHideSettled] = createSignal<boolean>(false);

  const [statusBusy, setStatusBusy] = createSignal(false);
  const [actionNotice, setActionNotice] = createSignal<string | null>(null);
  const [chatBusy, setChatBusy] = createSignal(false);
  const [chatError, setChatError] = createSignal<string | null>(null);

  let reviewSelectRef: HTMLSelectElement | undefined;
  let loadSeq = 0;
  let activeFetchController: AbortController | undefined;
  let noticeTimer: number | undefined;

  const flashNotice = (msg: string) => {
    setActionNotice(msg);
    if (noticeTimer !== undefined) {
      window.clearTimeout(noticeTimer);
    }
    noticeTimer = window.setTimeout(() => setActionNotice(null), 2600);
  };

  onCleanup(() => {
    activeFetchController?.abort();
    if (noticeTimer !== undefined) {
      window.clearTimeout(noticeTimer);
    }
  });

  const activeReviewId = createMemo(() => reviewStore.review?.id ?? null);

  const patchReviewSummary = (
    reviewId: string,
    patch: Partial<ReviewSummary>,
  ) => {
    setReviews((prev) =>
      prev.map((item) => (item.id === reviewId ? { ...item, ...patch } : item)),
    );
  };

  // Sync topbar <select> whenever options list or active review ID changes
  createEffect(() => {
    void reviews();
    const id = activeReviewId() ?? "";
    if (reviewSelectRef) {
      reviewSelectRef.value = id;
    }
  });

  const syncTauriBackendUrl = async () => {
    if (!isTauriRuntime()) return null;
    try {
      const status = await fetchManagedBackendStatus();
      if (status.api_url) {
        setApiBaseUrl(setApiBase(status.api_url));
      }
      return status;
    } catch {
      return null;
    }
  };

  const refreshConnection = async (opts?: {
    skipUrlSync?: boolean;
    knownHealth?: HealthResponse;
  }) => {
    const seq = ++loadSeq;
    activeFetchController?.abort();
    const controller = new AbortController();
    activeFetchController = controller;
    setConnectError(null);
    if (!opts?.skipUrlSync) {
      await syncTauriBackendUrl();
      if (seq !== loadSeq) return;
    }

    let savedRepoToRestore: string | null = null;
    if (!restoredSavedRepo && !opts?.knownHealth) {
      try {
        const raw = window.localStorage.getItem("buenzli.lastRepoDir");
        if (raw && raw.trim()) {
          savedRepoToRestore = raw.trim();
        }
      } catch {
        savedRepoToRestore = null;
      }
    }

    try {
      let h: HealthResponse;
      let cfg: ConfigResponse;
      let existing: ReviewSummary[];

      if (opts?.knownHealth) {
        h = opts.knownHealth;
        setHealth(h);
        [cfg, existing] = await Promise.all([fetchConfig(), listReviews()]);
      } else if (savedRepoToRestore) {
        h = await fetchHealth();
        if (seq !== loadSeq) return;
        restoredSavedRepo = true;
        setHealth(h);
        if (savedRepoToRestore !== h.repo_dir) {
          try {
            const switched = await switchRepo(savedRepoToRestore);
            if (seq !== loadSeq) return;
            h = { ...h, repo: switched.repo, repo_dir: switched.repo_dir };
            setHealth(h);
          } catch {
            // Saved repo moved/invalid — stay on backend default cleanly
          }
        }
        [cfg, existing] = await Promise.all([fetchConfig(), listReviews()]);
      } else {
        [h, cfg, existing] = await Promise.all([
          fetchHealth(),
          fetchConfig(),
          listReviews(),
        ]);
        if (seq !== loadSeq) return;
        restoredSavedRepo = true;
        setHealth(h);
      }

      if (seq !== loadSeq) return;
      setConfig(cfg);
      setReviews(existing);
      if (h.repo_dir && !showRepoSwitcher()) {
        setRepoInput(h.repo_dir);
      }
      if (opts?.knownHealth) {
        setShowLauncher(true);
      } else if (!reviewStore.review && existing.length > 0) {
        const latest = await fetchReview(existing[0].id, controller.signal);
        if (seq !== loadSeq || reviewStore.review) return;
        setReviewStore("review", reconcile(latest, { key: "id" }));
      } else if (!reviewStore.review && existing.length === 0) {
        setShowLauncher(true);
      }
    } catch (err) {
      if (err instanceof DOMException && err.name === "AbortError") return;
      if (seq !== loadSeq) return;
      const msg = toErrorMessage(err, "Unable to reach buenzli backend");
      if (health()) {
        // Backend is alive (e.g. repo config error) — keep topbar repo switcher accessible
        setRepoSwitchError(msg);
        setShowRepoSwitcher(true);
      } else {
        setConnectError(msg);
      }
    }
  };

  const handleStartLocalBackend = async () => {
    if (startingBackend()) return;
    setStartingBackend(true);
    try {
      const status = await startManagedBackend();
      if (status.api_url) {
        setApiBaseUrl(setApiBase(status.api_url));
      }
      await refreshConnection({ skipUrlSync: true });
    } catch (err) {
      setConnectError(toErrorMessage(err, "Failed to start local backend"));
    } finally {
      setStartingBackend(false);
    }
  };

  onMount(() => {
    void (async () => {
      const status = await syncTauriBackendUrl();
      if (status && !status.reachable && (status.starting || status.auto_start)) {
        await handleStartLocalBackend();
      } else {
        await refreshConnection({ skipUrlSync: true });
      }
    })();
  });

  // Subscribe to SSE updates only when switching to a different review ID
  createEffect(() => {
    const revId = activeReviewId();
    setStreamConnected(false);
    if (!revId) {
      return;
    }
    const unsubscribe = subscribeReviewEvents(revId, {
      onConnectionState: (ok) => setStreamConnected(ok),
      onSnapshot: (record) => {
        if (activeReviewId() !== record.id) return;
        setReviewStore("review", reconcile(record, { key: "id" }));
      },
      onProgress: (ev) => {
        if (activeReviewId() !== ev.review_id) return;
        setReviewStore("review", "completed_tasks", ev.completed_tasks);
        setReviewStore("review", "total_tasks", ev.total_tasks);
        setReviewStore("review", "progress", (prev) =>
          [...(prev ?? []), ev.item].slice(-64),
        );
      },
      onCompleted: (record) => {
        if (activeReviewId() !== record.id) return;
        setReviewStore("review", reconcile(record, { key: "id" }));
        void listReviews()
          .then(setReviews)
          .catch(() => {});
      },
      onFindingStatus: (ev) => {
        if (activeReviewId() !== ev.review_id) return;
        setReviewStore("review", "verdict", reconcile(ev.verdict));
        const idx =
          reviewStore.review?.findings.findIndex(
            (f) => f.id === ev.finding.id,
          ) ?? -1;
        if (idx >= 0) {
          setReviewStore("review", "findings", idx, reconcile(ev.finding));
        }
        patchReviewSummary(ev.review_id, { verdict: ev.verdict });
      },
      onChat: (ev) => {
        if (activeReviewId() !== ev.review_id) return;
        setReviewStore(
          "review",
          "chats",
          ev.finding_id,
          reconcile(ev.messages),
        );
      },
      onReviewError: (ev) => {
        if (activeReviewId() !== ev.review_id) return;
        setReviewStore("review", "status", "failed");
        setReviewStore("review", "error", ev.error);
        patchReviewSummary(ev.review_id, { status: "failed" });
      },
    });
    onCleanup(unsubscribe);
  });

  const facetCounts = createMemo(() => {
    const counts = new Map<string, number>();
    for (const f of reviewStore.review?.findings ?? []) {
      counts.set(f.facet, (counts.get(f.facet) ?? 0) + 1);
    }
    return counts;
  });

  const modelKeysInReview = createMemo(() => {
    const keys = new Set<string>();
    for (const f of reviewStore.review?.findings ?? []) {
      for (const s of f.sources) {
        keys.add(sourceModelKey(s));
      }
    }
    return Array.from(keys).sort();
  });

  const filteredFindings = createMemo(() => {
    const list = reviewStore.review?.findings ?? [];
    const facet = facetFilter();
    const model = modelFilter();
    const agreement = agreementFilter();
    const skipSettled = hideSettled();

    return list.filter((f) => {
      if (facet !== "all" && f.facet !== facet) return false;
      if (model !== "all" || agreement !== "all") {
        const models = uniqueModelKeys(f.sources);
        if (model !== "all" && !models.includes(model)) return false;
        if (agreement === "consensus" && models.length <= 1) return false;
        if (agreement === "unique" && models.length > 1) return false;
      }
      if (skipSettled && (f.status === "dismissed" || f.status === "fixed")) {
        return false;
      }
      return true;
    });
  });

  const isSelectedFinding = createSelector(selectedFindingId);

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
    }
  });

  // Clear chat error whenever switching findings or reviews
  createEffect(
    on(
      () => [activeReviewId(), selectedFindingId()] as const,
      () => {
        setChatError(null);
      },
      { defer: true },
    ),
  );

  // Keyboard navigation (j / k and non-modifier arrows outside inputs/detail pane)
  onMount(() => {
    const onKeyDown = (e: KeyboardEvent) => {
      if (e.ctrlKey || e.metaKey || e.altKey || showLauncher()) return;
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
      const isArrow = e.key === "ArrowDown" || e.key === "ArrowUp";
      if (isArrow && target?.closest(".detail-pane")) {
        return;
      }
      const list = filteredFindings();
      if (list.length === 0) return;
      const idx = list.findIndex((f) => f.id === selectedFindingId());
      let nextId: string | undefined;
      if (e.key === "j" || e.key === "ArrowDown") {
        e.preventDefault();
        nextId = list[Math.min(idx + 1, list.length - 1)].id;
      } else if (e.key === "k" || e.key === "ArrowUp") {
        e.preventDefault();
        nextId = list[Math.max(idx - 1, 0)].id;
      }
      if (nextId && nextId !== selectedFindingId()) {
        setSelectedFindingId(nextId);
        const card = document.querySelector<HTMLElement>(
          `.finding-card[data-finding-id="${CSS.escape(nextId)}"]`,
        );
        card?.scrollIntoView({ block: "nearest" });
      }
    };
    window.addEventListener("keydown", onKeyDown);
    onCleanup(() => window.removeEventListener("keydown", onKeyDown));
  });

  const selectedFinding = createMemo<Finding | undefined>(() =>
    filteredFindings().find((f) => f.id === selectedFindingId()),
  );

  const carriedSettledIds = createMemo(() => {
    const rev = reviewStore.review;
    if (!rev) return [];
    return rev.findings
      .filter((f) => f.status === "dismissed" || f.status === "fixed")
      .map((f) => f.id);
  });

  const handleStartReview = async (payload: StartReviewPayload) => {
    if (startingReview()) return;
    const seq = ++loadSeq;
    activeFetchController?.abort();
    setStartingReview(true);
    setLauncherError(null);
    try {
      const created = await startReview(payload);
      if (seq !== loadSeq) return;
      const updated = await listReviews().catch(() => reviews());
      if (seq !== loadSeq) return;
      setReviews(updated);
      setReviewStore("review", reconcile(created, { key: "id" }));
      setShowLauncher(false);
      setFacetFilter("all");
      setModelFilter("all");
      setAgreementFilter("all");
    } catch (err) {
      if (seq !== loadSeq) return;
      setLauncherError(
        err instanceof Error ? err.message : "Failed to start review",
      );
    } finally {
      setStartingReview(false);
    }
  };

  const handleSelectReview = async (id: string) => {
    if (!id) return;
    const seq = ++loadSeq;
    activeFetchController?.abort();
    const controller = new AbortController();
    activeFetchController = controller;
    try {
      const rec = await fetchReview(id, controller.signal);
      if (seq !== loadSeq) return;
      setReviewStore("review", reconcile(rec, { key: "id" }));
      setFacetFilter("all");
      setModelFilter("all");
      setAgreementFilter("all");
    } catch (err) {
      if (err instanceof DOMException && err.name === "AbortError") return;
      if (seq !== loadSeq) return;
      flashNotice(
        err instanceof Error ? err.message : "Failed to load review",
      );
    }
  };

  const handleStatusChange = async (status: FindingStatus) => {
    const revId = activeReviewId();
    const finding = selectedFinding();
    if (!revId || !finding || statusBusy()) return;
    setStatusBusy(true);
    try {
      const res = await updateFindingStatus(revId, finding.id, status);
      if (activeReviewId() === revId) {
        setReviewStore("review", "verdict", reconcile(res.verdict));
        const idx =
          reviewStore.review?.findings.findIndex(
            (f) => f.id === res.finding.id,
          ) ?? -1;
        if (idx >= 0) {
          setReviewStore("review", "findings", idx, reconcile(res.finding));
        }
      }
      patchReviewSummary(revId, { verdict: res.verdict });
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
    const rev = reviewStore.review;
    const finding = selectedFinding();
    if (!rev || !finding) return;
    const text = formatFindingForAgent(finding, rev.snippets[finding.id]);
    const ok = await copyTextToClipboard(text);
    flashNotice(
      ok
        ? "Copied finding + diff hunk for agent"
        : "Clipboard copy unavailable in this WebView",
    );
  };

  const handleExportSettled = async () => {
    const rev = reviewStore.review;
    if (!rev) return;
    const settledIds = carriedSettledIds();
    const json = JSON.stringify({ settled_ids: settledIds }, null, 2);
    const ok = await copyTextToClipboard(json);
    flashNotice(
      ok
        ? `Copied ${settledIds.length} settled ID(s) as JSON`
        : "Clipboard copy unavailable in this WebView",
    );
  };

  const handleSendChat = async (message: string, runnerOverride?: string) => {
    const revId = activeReviewId();
    const findingId = selectedFindingId();
    if (!revId || !findingId || chatBusy()) return;
    setChatBusy(true);
    setChatError(null);
    try {
      const res = await sendFindingChat(
        revId,
        findingId,
        message,
        runnerOverride,
      );
      if (activeReviewId() === revId) {
        setReviewStore(
          "review",
          "chats",
          findingId,
          reconcile(res.messages),
        );
      }
    } catch (err) {
      const msg = err instanceof Error ? err.message : "Chat request failed";
      if (activeReviewId() === revId && selectedFindingId() === findingId) {
        setChatError(msg);
      }
      throw err;
    } finally {
      setChatBusy(false);
    }
  };

  const handleSwitchRepo = async (e: Event) => {
    e.preventDefault();
    const targetPath = repoInput().trim();
    if (!targetPath || repoSwitching()) return;
    setRepoSwitching(true);
    setRepoSwitchError(null);
    try {
      const res = await switchRepo(targetPath);
      try {
        window.localStorage.setItem("buenzli.lastRepoDir", res.repo_dir);
      } catch {
        // Ignore storage restrictions
      }
      // Clear repo-scoped UI state from the previous repository
      setReviewStore("review", null);
      setSelectedFindingId(null);
      setPostMergeReport(null);
      setPostMergeError(null);
      setLauncherError(null);
      setShowRepoSwitcher(false);
      const prev = health();
      const updatedHealth: HealthResponse | undefined = prev
        ? { ...prev, repo: res.repo, repo_dir: res.repo_dir }
        : undefined;
      await refreshConnection({
        skipUrlSync: true,
        knownHealth: updatedHealth,
      });
      flashNotice(`Switched repository to ${res.repo}`);
    } catch (err) {
      setRepoSwitchError(
        toErrorMessage(err, "Failed to switch repository directory"),
      );
    } finally {
      setRepoSwitching(false);
    }
  };

  const handlePostMergeCheck = async (e: Event) => {
    e.preventDefault();
    const target = postMergeTarget().trim();
    if (!target || postMergeBusy()) return;
    setPostMergeBusy(true);
    setPostMergeError(null);
    try {
      const report = await fetchPostMergeCheck(target);
      setPostMergeReport(report);
    } catch (err) {
      setPostMergeReport(null);
      setPostMergeError(
        err instanceof Error ? err.message : "Post-merge check failed",
      );
    } finally {
      setPostMergeBusy(false);
    }
  };

  const progressPercent = () => {
    const rev = reviewStore.review;
    if (!rev || rev.total_tasks <= 0) return 0;
    return Math.min(
      100,
      Math.round((rev.completed_tasks / rev.total_tasks) * 100),
    );
  };

  return (
    <div class="workbench">
      <header class="topbar">
        <div class="brand-group">
          <span class="badge">buenzli</span>
          <Show when={health()}>
            {(h) => (
              <button
                type="button"
                class="repo-pill repo-pill-btn"
                title={`Switch repository (${h().repo_dir ?? h().repo}) · Backend v${h().version}`}
                onClick={() => {
                  setRepoInput(h().repo_dir ?? "");
                  setRepoSwitchError(null);
                  setShowRepoSwitcher((v) => !v);
                }}
              >
                {h().repo} ▾
              </button>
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
              ref={reviewSelectRef}
              aria-label="Select review run"
              class="review-select"
              value={activeReviewId() ?? ""}
              onChange={(e) => void handleSelectReview(e.currentTarget.value)}
            >
              <For each={reviews()}>
                {(r) => (
                  <option value={r.id} selected={r.id === activeReviewId()}>
                    {r.id} · {r.base_ref} ({r.finding_count} findings ·{" "}
                    {r.verdict.status})
                  </option>
                )}
              </For>
            </select>
          </Show>

          <Show when={reviewStore.review}>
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
            class="btn btn-secondary"
            onClick={() => setShowPostMerge((v) => !v)}
            disabled={!health()}
          >
            {showPostMerge() ? "Hide Post-Merge" : "Post-Merge Check"}
          </button>

          <button
            type="button"
            class="btn btn-primary"
            onClick={() => setShowLauncher((v) => !v)}
            disabled={!health() || !config()}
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

      <Show when={!health() && (connectError() || startingBackend())}>
        <section class="offline-card">
          <h2>
            {startingBackend()
              ? "Starting Local Gleam Backend…"
              : "Gleam Backend Not Reachable"}
          </h2>
          <Show
            when={!startingBackend()}
            fallback={
              <p>
                Launching local loopback backend on <code>{apiBaseUrl()}</code>…
              </p>
            }
          >
            <p>
              Could not connect to <code>{apiBaseUrl()}</code> ({connectError()}
              ). Start the local loopback backend in your repository:
            </p>
            <pre class="cmd-block">make serve</pre>
            <p class="muted">
              Or run <code>gleam run -- serve --repo .. --port 4800</code>{" "}
              inside <code>backend/</code>.
            </p>
          </Show>
          <div class="topbar-actions">
            <Show when={isTauriRuntime()}>
              <button
                type="button"
                class="btn btn-primary"
                disabled={startingBackend()}
                onClick={() => void handleStartLocalBackend()}
              >
                {startingBackend()
                  ? "Starting Backend…"
                  : "Start Local Backend"}
              </button>
            </Show>
            <button
              type="button"
              class={isTauriRuntime() ? "btn btn-secondary" : "btn btn-primary"}
              disabled={startingBackend()}
              onClick={() => void refreshConnection()}
            >
              Retry Connection
            </button>
          </div>
        </section>
      </Show>

      <Show when={showRepoSwitcher() && health()}>
        <section class="post-merge-panel">
          <form class="post-merge-form" onSubmit={handleSwitchRepo}>
            <input
              type="text"
              value={repoInput()}
              onInput={(e) => setRepoInput(e.currentTarget.value)}
              placeholder="Local git repository path (e.g. C:\code\my-repo or /home/user/my-repo)…"
              required
            />
            <button
              type="submit"
              class="btn btn-primary"
              disabled={repoSwitching() || repoInput().trim().length === 0}
            >
              {repoSwitching() ? "Switching…" : "Open Repo"}
            </button>
            <button
              type="button"
              class="btn btn-secondary"
              onClick={() => setShowRepoSwitcher(false)}
            >
              Cancel
            </button>
          </form>
          <Show when={repoSwitchError()}>
            {(err) => (
              <p class="inline-error" role="alert">
                {err()}
              </p>
            )}
          </Show>
        </section>
      </Show>

      <Show when={showPostMerge() && health()}>
        <section class="post-merge-panel">
          <form class="post-merge-form" onSubmit={handlePostMergeCheck}>
            <input
              type="text"
              value={postMergeTarget()}
              onInput={(e) => setPostMergeTarget(e.currentTarget.value)}
              placeholder="Merged PR (#14 or URL) or commit SHA…"
              required
            />
            <button
              type="submit"
              class="btn btn-primary"
              disabled={postMergeBusy() || postMergeTarget().trim().length === 0}
            >
              {postMergeBusy() ? "Checking…" : "Check Merge CI"}
            </button>
          </form>
          <Show when={postMergeError()}>
            {(err) => (
              <p class="inline-error" role="alert">
                {err()}
              </p>
            )}
          </Show>
          <Show when={postMergeReport()}>
            {(rep) => (
              <div class="post-merge-result">
                <div class="verdict-left">
                  <span
                    class={`verdict-badge ${
                      rep().status === "passed"
                        ? "verdict-ready"
                        : rep().status === "failed"
                          ? "verdict-blocked"
                          : "verdict-incomplete"
                    }`}
                  >
                    {rep().status.toUpperCase()}
                  </span>
                  <span class="verdict-meta">{rep().summary}</span>
                  <Show when={rep().commit_sha}>
                    {(sha) => <code>{sha().slice(0, 10)}</code>}
                  </Show>
                  <Show when={rep().failing_run_name}>
                    {(name) => <span class="failure-item">Workflow: {name()}</span>}
                  </Show>
                </div>
                <Show when={rep().failing_run_url}>
                  {(url) => (
                    <p class="muted">
                      Run URL: <code>{url()}</code>
                    </p>
                  )}
                </Show>
                <Show when={rep().error_excerpt}>
                  {(excerpt) => (
                    <pre class="cmd-block post-merge-excerpt">{excerpt()}</pre>
                  )}
                </Show>
              </div>
            )}
          </Show>
        </section>
      </Show>

      <Show when={showLauncher() && health() && config()}>
        <ReviewLauncher
          config={config()!}
          starting={startingReview()}
          error={launcherError()}
          carriedSettledIds={carriedSettledIds()}
          onStart={handleStartReview}
          onClose={() => setShowLauncher(false)}
        />
      </Show>

      <Show when={reviewStore.review}>
        {(rev) => (
          <>
            <section class="verdict-strip">
              <div class="verdict-left">
                <span class={`verdict-badge verdict-${rev().verdict.status}`}>
                  {rev().verdict.status.toUpperCase()}
                </span>
                <span class="verdict-meta">
                  bar: <strong>{rev().bar}</strong> · base:{" "}
                  <code>{rev().base_ref}</code> · {rev().files_changed} file(s)
                  · {rev().findings.length} finding(s)
                </span>
                <Show when={rev().runners.length > 1}>
                  <span class="compare-badge">
                    Comparing {rev().runners.length} models
                  </span>
                </Show>
              </div>

              <Show when={rev().status === "running"}>
                <div class="progress-wrap">
                  <progress
                    class="progress-bar"
                    value={progressPercent()}
                    max={100}
                    aria-label="Review facet progress"
                  />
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
                  {rev().takeaways.length} takeaway(s), {rev().failures.length}{" "}
                  failure(s)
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
                      setAgreementFilter(
                        e.currentTarget.value as AgreementFilter,
                      )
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
                                  <code>{p.source.facet}</code> (
                                  {sourceModelKey(p.source)}): {p.detail}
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
                      const models = () => uniqueModelKeys(finding.sources);
                      return (
                        <button
                          type="button"
                          data-finding-id={finding.id}
                          class={`finding-card ${isSelectedFinding(finding.id) ? "finding-selected" : ""} finding-status-${finding.status}`}
                          onClick={() => setSelectedFindingId(finding.id)}
                        >
                          <div class="finding-card-top">
                            <span class={`sev-pill sev-${finding.severity}`}>
                              {finding.severity}
                            </span>
                            <span class="facet-tag">{finding.facet}</span>
                            <Show when={finding.status !== "open"}>
                              <span
                                class={`status-pill status-${finding.status}`}
                              >
                                {finding.status}
                              </span>
                            </Show>
                            <Show when={models().length > 1}>
                              <span class="consensus-pill">
                                Consensus ×{models().length}
                              </span>
                            </Show>
                          </div>
                          <div class="finding-title">{finding.title}</div>
                          <div class="finding-loc">
                            {finding.path}:{finding.start_line}–
                            {finding.end_line}
                          </div>
                          <div class="provenance-row">
                            <For each={models()}>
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
                      <p>
                        Select a finding (or press <code>j</code>/<code>k</code>
                        ) to inspect its referenced code hunk and chat with an
                        agent.
                      </p>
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
                            <span
                              class={`status-pill status-${finding().status}`}
                            >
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
                                {finding().path}:{finding().start_line}–
                                {finding().end_line}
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
                            disabled={
                              statusBusy() || finding().status === "accepted"
                            }
                            onClick={() => void handleStatusChange("accepted")}
                          >
                            Accept
                          </button>
                          <button
                            type="button"
                            class="btn btn-secondary"
                            disabled={
                              statusBusy() || finding().status === "dismissed"
                            }
                            onClick={() => void handleStatusChange("dismissed")}
                          >
                            Dismiss (Settle)
                          </button>
                          <button
                            type="button"
                            class="btn btn-secondary"
                            disabled={
                              statusBusy() || finding().status === "fixed"
                            }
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
                          findingId={selectedFindingId()!}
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
