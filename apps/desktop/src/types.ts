export interface HealthResponse {
  status: string;
  version: string;
  repo: string;
  repo_dir?: string;
}

export interface RunnerCatalogEntry {
  spec: string;
  kind: "cli" | "http_api" | string;
  env_var: string | null;
  configured: boolean;
}

export type QualityBar = "lenient" | "standard" | "strict";
export type FindingStatus = "open" | "accepted" | "dismissed" | "fixed";
export type Severity = "critical" | "major" | "minor" | "nit";

export interface ConfigResponse {
  repo: string;
  repo_dir?: string;
  default_bar: QualityBar;
  default_facets: string[];
  default_hints: string[];
  focus_paths: string[];
  published_paths: string[];
  available_facets: string[];
  quality_bars: QualityBar[];
  runners: RunnerCatalogEntry[];
}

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
  pr?: string;
  committed_only: boolean;
  facets: string[];
  runners: string[];
  hints: string[];
  bar: QualityBar;
  settled_ids: string[];
}

export interface PostMergeReport {
  target: string;
  commit_sha: string | null;
  status: "passed" | "pending" | "failed" | "not_merged" | "no_runs" | string;
  summary: string;
  failing_run_name: string | null;
  failing_run_url: string | null;
  error_excerpt: string | null;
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
