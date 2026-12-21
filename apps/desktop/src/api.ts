import { resolveApiBase } from "./helpers";
import type {
  ChatEventPayload,
  ChatResponse,
  ConfigResponse,
  FindingStatus,
  FindingStatusEventPayload,
  HealthResponse,
  PostMergeReport,
  ProgressEventPayload,
  ReviewErrorEventPayload,
  ReviewRecord,
  ReviewSummary,
  StartReviewPayload,
  StatusUpdateResponse,
} from "./types";

let apiBase = resolveApiBase(
  import.meta.env.VITE_BUENZLI_API_URL as string | undefined,
);

async function requestJson<T>(path: string, init?: RequestInit): Promise<T> {
  const resp = await fetch(`${apiBase}${path}`, {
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
      parsed &&
      typeof parsed === "object" &&
      "error" in parsed &&
      typeof (parsed as { error: unknown }).error === "string"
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
  return apiBase;
}

export function setApiBase(raw: string): string {
  apiBase = resolveApiBase(raw);
  return apiBase;
}

export function isTauriRuntime(): boolean {
  return typeof window !== "undefined" && "__TAURI_INTERNALS__" in window;
}

export interface ManagedBackendStatus {
  api_url: string;
  port: number;
  reachable: boolean;
  managed_running: boolean;
  starting: boolean;
  auto_start: boolean;
  launch_mode: string | null;
  repo_dir: string | null;
  last_error: string | null;
}

export async function fetchManagedBackendStatus(): Promise<ManagedBackendStatus> {
  const { invoke } = await import("@tauri-apps/api/core");
  return invoke<ManagedBackendStatus>("backend_status");
}

export async function startManagedBackend(): Promise<ManagedBackendStatus> {
  const { invoke } = await import("@tauri-apps/api/core");
  return invoke<ManagedBackendStatus>("ensure_backend");
}

export function fetchHealth(): Promise<HealthResponse> {
  return requestJson<HealthResponse>("/api/health");
}

export function fetchConfig(): Promise<ConfigResponse> {
  return requestJson<ConfigResponse>("/api/config");
}

export function switchRepo(
  path: string,
): Promise<{ repo: string; repo_dir: string }> {
  return requestJson<{ repo: string; repo_dir: string }>("/api/repo", {
    method: "POST",
    body: JSON.stringify({ path }),
  });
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

function encodePathSegment(raw: string): string {
  if (raw === ".") return "%2E";
  if (raw === "..") return "%2E%2E";
  return encodeURIComponent(raw);
}

export function fetchReview(
  reviewId: string,
  signal?: AbortSignal,
): Promise<ReviewRecord> {
  return requestJson<ReviewRecord>(
    `/api/reviews/${encodePathSegment(reviewId)}`,
    signal ? { signal } : undefined,
  );
}

export function updateFindingStatus(
  reviewId: string,
  findingId: string,
  status: FindingStatus,
): Promise<StatusUpdateResponse> {
  return requestJson<StatusUpdateResponse>(
    `/api/reviews/${encodePathSegment(reviewId)}/findings/${encodePathSegment(findingId)}/status`,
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
    `/api/reviews/${encodePathSegment(reviewId)}/findings/${encodePathSegment(findingId)}/chat`,
    {
      method: "POST",
      body: JSON.stringify(body),
    },
  );
}

export function fetchPostMergeCheck(target: string): Promise<PostMergeReport> {
  return requestJson<PostMergeReport>(
    `/api/post-merge/${encodePathSegment(target.trim())}`,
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
    `${apiBase}/api/reviews/${encodeURIComponent(reviewId)}/events`,
  );

  const safeParse = <T,>(raw: string, cb: (value: T) => void) => {
    try {
      cb(JSON.parse(raw) as T);
    } catch {
      // Ignore malformed SSE payload
    }
  };

  es.onopen = () => handlers.onConnectionState?.(true);

  es.addEventListener("snapshot", (e) =>
    safeParse<ReviewRecord>((e as MessageEvent).data, handlers.onSnapshot),
  );
  es.addEventListener("progress", (e) =>
    safeParse<ProgressEventPayload>(
      (e as MessageEvent).data,
      handlers.onProgress,
    ),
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
      // Server-sent `event: error` payload while SSE stream remains open
      safeParse<ReviewErrorEventPayload>(me.data, handlers.onReviewError);
    } else if (es.readyState !== EventSource.OPEN) {
      handlers.onConnectionState?.(false);
    }
  });

  return () => {
    es.close();
    handlers.onConnectionState?.(false);
  };
}

export async function copyTextToClipboard(text: string): Promise<boolean> {
  if (navigator.clipboard && typeof navigator.clipboard.writeText === "function") {
    try {
      await navigator.clipboard.writeText(text);
      return true;
    } catch {
      // Fall through to execCommand fallback for WebKitGTK / restricted WebViews
    }
  }
  try {
    const area = document.createElement("textarea");
    area.value = text;
    area.setAttribute("readonly", "");
    area.className = "sr-copy-buffer";
    document.body.appendChild(area);
    area.select();
    const ok = document.execCommand("copy");
    document.body.removeChild(area);
    return ok;
  } catch {
    return false;
  }
}
