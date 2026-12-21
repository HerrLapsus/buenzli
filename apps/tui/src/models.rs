use std::collections::HashMap;

use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Deserialize)]
pub struct HealthResponse {
    pub repo: String,
}

#[derive(Debug, Clone, Deserialize)]
pub struct RunnerCatalogEntry {
    pub spec: String,
    pub configured: bool,
}

#[derive(Debug, Clone, Deserialize)]
pub struct ConfigResponse {
    pub default_bar: String,
    pub default_facets: Vec<String>,
    pub default_hints: Vec<String>,
    pub available_facets: Vec<String>,
    pub quality_bars: Vec<String>,
    pub runners: Vec<RunnerCatalogEntry>,
}

#[derive(Debug, Clone, Deserialize, PartialEq, Eq)]
pub struct Verdict {
    pub status: String,
    #[serde(default)]
    pub reasons: Vec<String>,
}

#[derive(Debug, Clone, Deserialize, PartialEq, Eq)]
pub struct RunnerSource {
    pub runner: String,
    pub model: String,
    pub facet: String,
}

#[derive(Debug, Clone, Deserialize, PartialEq, Eq)]
pub struct Finding {
    pub id: String,
    pub path: String,
    pub start_line: i64,
    pub end_line: i64,
    pub facet: String,
    pub severity: String,
    pub impact: String,
    pub likelihood: String,
    pub title: String,
    pub rationale: String,
    pub suggestion: Option<String>,
    pub status: String,
    pub sources: Vec<RunnerSource>,
}

#[derive(Debug, Clone, Deserialize, PartialEq, Eq)]
pub struct DiffLine {
    pub kind: String,
    pub old_line: Option<i64>,
    pub new_line: Option<i64>,
    pub content: String,
}

#[derive(Debug, Clone, Deserialize, PartialEq, Eq)]
pub struct CodeSnippet {
    pub path: String,
    pub start_line: i64,
    pub end_line: i64,
    pub lines: Vec<DiffLine>,
}

#[derive(Debug, Clone, Deserialize, PartialEq, Eq)]
pub struct HintAnswer {
    pub hint: String,
    pub answer: String,
}

#[derive(Debug, Clone, Deserialize, PartialEq, Eq)]
pub struct ProgressItem {
    pub source: RunnerSource,
    pub detail: String,
}

#[derive(Debug, Clone, Deserialize, PartialEq, Eq)]
pub struct ChatTurn {
    pub role: String,
    pub content: String,
}

#[derive(Debug, Clone, Deserialize, PartialEq, Eq)]
pub struct FailureEntry {
    pub source: RunnerSource,
    pub reason: String,
}

#[derive(Debug, Clone, Deserialize)]
pub struct ReviewRecord {
    pub id: String,
    pub status: String,
    pub error: Option<String>,
    pub base_ref: String,
    pub bar: String,
    pub verdict: Verdict,
    pub facets: Vec<String>,
    pub runners: Vec<String>,
    pub files_changed: usize,
    pub total_tasks: usize,
    pub completed_tasks: usize,
    pub progress: Vec<ProgressItem>,
    pub findings: Vec<Finding>,
    pub snippets: HashMap<String, CodeSnippet>,
    pub hint_answers: Vec<HintAnswer>,
    pub takeaways: Vec<String>,
    pub failures: Vec<FailureEntry>,
    pub chats: HashMap<String, Vec<ChatTurn>>,
}

#[derive(Debug, Clone, Deserialize)]
pub struct ReviewSummary {
    pub id: String,
}

#[derive(Debug, Clone, Deserialize)]
pub struct ReviewsListResponse {
    pub reviews: Vec<ReviewSummary>,
}

#[derive(Debug, Clone, Serialize)]
pub struct StartReviewPayload {
    pub base_ref: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub pr: Option<String>,
    pub committed_only: bool,
    pub facets: Vec<String>,
    pub runners: Vec<String>,
    pub hints: Vec<String>,
    pub bar: String,
    pub settled_ids: Vec<String>,
}

#[derive(Debug, Clone, Deserialize)]
pub struct PostMergeReport {
    pub target: String,
    pub commit_sha: Option<String>,
    pub status: String,
    pub summary: String,
    pub failing_run_name: Option<String>,
    pub failing_run_url: Option<String>,
    pub error_excerpt: Option<String>,
}

#[derive(Debug, Clone, Deserialize)]
pub struct ProgressEventPayload {
    pub review_id: String,
    pub completed_tasks: usize,
    pub total_tasks: usize,
    pub item: ProgressItem,
}

#[derive(Debug, Clone, Deserialize)]
pub struct FindingStatusEventPayload {
    pub review_id: String,
    pub finding: Finding,
    pub verdict: Verdict,
}

#[derive(Debug, Clone, Deserialize)]
pub struct ChatEventPayload {
    pub review_id: String,
    pub finding_id: String,
    pub messages: Vec<ChatTurn>,
}

#[derive(Debug, Clone, Deserialize)]
pub struct ReviewErrorEventPayload {
    pub review_id: String,
    pub error: String,
}

#[derive(Debug, Clone, Deserialize)]
pub struct StatusUpdateResponse {
    pub finding: Finding,
    pub verdict: Verdict,
}

#[derive(Debug, Clone, Deserialize)]
pub struct ChatResponse {
    pub runner: String,
    pub messages: Vec<ChatTurn>,
}

#[derive(Debug, Clone, Deserialize)]
pub struct ApiErrorBody {
    pub error: String,
}
