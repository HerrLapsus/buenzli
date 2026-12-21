import {
  formatFindingForAgent,
  isConsensusFinding,
  resolveApiBase,
  sourceModelKey,
  uniqueModelKeys,
} from "./helpers";

export {
  formatFindingForAgent,
  isConsensusFinding,
  resolveApiBase,
  sourceModelKey,
  uniqueModelKeys,
};

export interface HealthResponse {
  status: string;
  version: string;
  repo: string;
}

export interface RunnerCatalogEntry {
  spec: string;
  kind: "cli" | "http_api" | string;
  env_var: string | null;
  configured: boolean;
}

export interface ConfigResponse {
  repo: string;
  default_bar: QualityBar;
  default_facets: string[];
  default_hints: string[];
  focus_paths: string[];
  published_paths: string[];
  available_facets: string[];
  quality_bars: QualityBar[];
  runners: RunnerCatalogEntry[];
}

export type QualityBar = "lenient" | "standard" | "strict";
export type FindingStatus = "open" | "accepted" | "dismissed" | "fixed";
export type Severity = "critical" | "major" | "minor" | "nit";

export interface Verdict {
  status: "ready" | "blocked" | "incomplete";
  reasons: string[];
}

export interface RunnerSource {
  kind: string;
  runner: string;
  model: string;
  facet: string;
}

export interface Finding {
  id: string;
  path: string;
  start_line: number;
  end_line: number;
  facet: string;
  severity: Severity;
  impact: string;
  likelihood: string;
  title: string;
  rationale: string;
  suggestion: string | null;
  status: FindingStatus;
  sources: RunnerSource[];
}

export interface DiffLine {
  kind: "added" | "removed" | "context";
  old_line: number | null;
  new_line: number | null;
  content: string;
}

export interface CodeSnippet {
  path: string;
  start_line: number;
  end_line: number;
  lines: DiffLine[];
}

export interface HintAnswer {
  hint: string;
  answer: string;
}

export interface ProgressItem {
  kind: "started" | "completed" | "failed" | string;
  source: RunnerSource;
  detail: string;
}

export interface ChatTurn {
  role: "user" | "assistant" | string;
  content: string;
}

export interface FacetSummary {
  source: RunnerSource;
  summary: string;
}

export interface FailureEntry {
  source: RunnerSource;
  reason: string;
}

export interface ReviewRecord {
  id: string;
  status: "running" | "completed" | "failed";
  error: string | null;
  base_ref: string;
  committed_only: boolean;
  bar: QualityBar;
  verdict: Verdict;
  facets: string[];
  runners: string[];
  files_changed: number;
  total_tasks: number;
  completed_tasks: number;
  progress: ProgressItem[];
  findings: Finding[];
  snippets: Record<string, CodeSnippet>;
  hint_answers: HintAnswer[];
  takeaways: string[];
  summaries: FacetSummary[];
  failures: FailureEntry[];
  chats: Record<string, ChatTurn[]>;
}

export interface ReviewSummary {
  id: string;
  status: "running" | "completed" | "failed";
  base_ref: string;
  bar: QualityBar;
  verdict: Verdict;
  files_changed: number;
  finding_count: number;
  failure_count: number;
  completed_tasks: number;
  total_tasks: number;
  runners: string[];
}

export interface StartReviewPayload {
  base_ref: string;
  committed_only: boolean;
  facets: string[];
  runners: string[];
  hints: string[];
  bar: QualityBar;
  settled_ids: string[];
}

export interface ProgressEventPayload {
  review_id: string;
  completed_tasks: number;
  total_tasks: number;
  item: ProgressItem;
}

export interface FindingStatusEventPayload {
  review_id: string;
  finding: Finding;
  verdict: Verdict;
}

export interface ChatEventPayload {
  review_id: string;
  finding_id: string;
  messages: ChatTurn[];
}

export interface ReviewErrorEventPayload {
  review_id: string;
  status: "failed";
  error: string;
}

export interface ChatResponse {
  review_id: string;
  finding_id: string;
  runner: string;
  reply: string;
  messages: ChatTurn[];
}

export interface StatusUpdateResponse {
  finding: Finding;
  verdict: Verdict;
}

const API_BASE = resolveApiBase(
  import.meta.env.VITE_BUENZLI_API_URL as string | undefined,
);

async function requestJson<T>(path: string, init?: RequestInit): Promise<T> {
  const resp = await fetch(`${API_BASE}${path}`, {
    ...init,
    headers: {
      ...(init?.body ? { "content-type": "application/json" } : {}),
      ...(init?.headers ?? {}),
    },
  });
  const text = await resp.text();
  let parsed: unknown = null;
  if (text) {
    try {
      parsed = JSON.parse(text);
    } catch {
      parsed = null;
    }
  }
  if (!resp.ok) {
    const errMsg =
      parsed && typeof parsed === "object" && "error" in parsed && typeof (parsed as { error: unknown }).error === "string"
        ? (parsed as { error: string }).error
        : `HTTP ${resp.status}`;
    throw new Error(errMsg);
  }
  if (parsed === null) {
    throw new Error("Server returned an invalid JSON payload");
  }
  return parsed as T;
}

export function getApiBase(): string {
  return API_BASE;
}

export function fetchHealth(): Promise<HealthResponse> {
  return requestJson<HealthResponse>("/api/health");
}

export function fetchConfig(): Promise<ConfigResponse> {
  return requestJson<ConfigResponse>("/api/config");
}

export async function listReviews(): Promise<ReviewSummary[]> {
  const data = await requestJson<{ reviews: ReviewSummary[] }>("/api/reviews");
  return data.reviews;
}

export function startReview(payload: StartReviewPayload): Promise<ReviewRecord> {
  return requestJson<ReviewRecord>("/api/reviews", {
    method: "POST",
    body: JSON.stringify(payload),
  });
}

export function fetchReview(reviewId: string): Promise<ReviewRecord> {
  return requestJson<ReviewRecord>(`/api/reviews/${encodeURIComponent(reviewId)}`);
}

export function fetchSettledIds(reviewId: string): Promise<{ settled_ids: string[] }> {
  return requestJson<{ settled_ids: string[] }>(
    `/api/reviews/${encodeURIComponent(reviewId)}/settled`,
  );
}

export function updateFindingStatus(
  reviewId: string,
  findingId: string,
  status: FindingStatus,
): Promise<StatusUpdateResponse> {
  return requestJson<StatusUpdateResponse>(
    `/api/reviews/${encodeURIComponent(reviewId)}/findings/${encodeURIComponent(findingId)}/status`,
    {
      method: "POST",
      body: JSON.stringify({ status }),
    },
  );
}

export function sendFindingChat(
  reviewId: string,
  findingId: string,
  message: string,
  runner?: string,
): Promise<ChatResponse> {
  const body: { message: string; runner?: string } = { message };
  if (runner && runner.trim()) {
    body.runner = runner.trim();
  }
  return requestJson<ChatResponse>(
    `/api/reviews/${encodeURIComponent(reviewId)}/findings/${encodeURIComponent(findingId)}/chat`,
    {
      method: "POST",
      body: JSON.stringify(body),
    },
  );
}

export interface ReviewStreamHandlers {
  onSnapshot: (record: ReviewRecord) => void;
  onProgress: (ev: ProgressEventPayload) => void;
  onCompleted: (record: ReviewRecord) => void;
  onFindingStatus: (ev: FindingStatusEventPayload) => void;
  onChat: (ev: ChatEventPayload) => void;
  onReviewError: (ev: ReviewErrorEventPayload) => void;
  onConnectionState?: (connected: boolean) => void;
}

export function subscribeReviewEvents(
  reviewId: string,
  handlers: ReviewStreamHandlers,
): () => void {
  const es = new EventSource(
    `${API_BASE}/api/reviews/${encodeURIComponent(reviewId)}/events`,
  );

  const safeParse = <T,>(raw: string, cb: (value: T) => void) => {
    try {
      cb(JSON.parse(raw) as T);
    } catch {
      // Ignore malformed SSE payload
    }
  };

  es.onopen = () => handlers.onConnectionState?.(true);
  es.onerror = () => handlers.onConnectionState?.(false);

  es.addEventListener("snapshot", (e) =>
    safeParse<ReviewRecord>((e as MessageEvent).data, handlers.onSnapshot),
  );
  es.addEventListener("progress", (e) =>
    safeParse<ProgressEventPayload>((e as MessageEvent).data, handlers.onProgress),
  );
  es.addEventListener("completed", (e) =>
    safeParse<ReviewRecord>((e as MessageEvent).data, handlers.onCompleted),
  );
  es.addEventListener("finding_status", (e) =>
    safeParse<FindingStatusEventPayload>(
      (e as MessageEvent).data,
      handlers.onFindingStatus,
    ),
  );
  es.addEventListener("chat", (e) =>
    safeParse<ChatEventPayload>((e as MessageEvent).data, handlers.onChat),
  );
  es.addEventListener("error", (e) => {
    const me = e as MessageEvent;
    if (typeof me.data === "string" && me.data.length > 0) {
      safeParse<ReviewErrorEventPayload>(me.data, handlers.onReviewError);
    }
  });

  return () => {
    es.close();
  };
}
