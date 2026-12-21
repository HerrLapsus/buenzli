use std::collections::BTreeSet;

use crate::api::BackendEvent;
use crate::models::{
    CodeSnippet, ConfigResponse, Finding, HealthResponse, ReviewRecord, ReviewSummary,
    RunnerSource, StartReviewPayload,
};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum InputMode {
    Normal,
    ChatInput,
    Launcher,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AgreementFilter {
    All,
    Consensus,
    Unique,
}

impl AgreementFilter {
    pub fn next(self) -> Self {
        match self {
            Self::All => Self::Consensus,
            Self::Consensus => Self::Unique,
            Self::Unique => Self::All,
        }
    }

    pub fn label(self) -> &'static str {
        match self {
            Self::All => "all",
            Self::Consensus => "consensus",
            Self::Unique => "unique",
        }
    }
}

#[derive(Debug, Clone)]
pub struct LauncherState {
    pub base_ref: String,
    pub committed_only: bool,
    pub bar_index: usize,
    pub available_bars: Vec<String>,
    pub available_facets: Vec<String>,
    pub selected_facets: Vec<bool>,
    pub available_runners: Vec<String>,
    pub selected_runners: Vec<bool>,
    pub extra_hint: String,
    pub focused_field: usize,
    pub facet_cursor: usize,
    pub runner_cursor: usize,
}

impl LauncherState {
    pub fn from_config(cfg: &ConfigResponse) -> Self {
        let available_bars = if cfg.quality_bars.is_empty() {
            vec![
                "lenient".to_string(),
                "standard".to_string(),
                "strict".to_string(),
            ]
        } else {
            cfg.quality_bars.clone()
        };
        let bar_index = available_bars
            .iter()
            .position(|b| b == &cfg.default_bar)
            .unwrap_or(0);
        let available_facets = cfg.available_facets.clone();
        let selected_facets = available_facets
            .iter()
            .map(|f| cfg.default_facets.contains(f))
            .collect();
        let available_runners: Vec<String> = cfg.runners.iter().map(|r| r.spec.clone()).collect();
        let mut selected_runners = vec![false; available_runners.len()];
        if let Some(first) = selected_runners.first_mut() {
            *first = true;
        }
        Self {
            base_ref: "main".to_string(),
            committed_only: false,
            bar_index,
            available_bars,
            available_facets,
            selected_facets,
            available_runners,
            selected_runners,
            extra_hint: String::new(),
            focused_field: 0,
            facet_cursor: 0,
            runner_cursor: 0,
        }
    }

    pub fn current_bar(&self) -> &str {
        self.available_bars
            .get(self.bar_index)
            .map(String::as_str)
            .unwrap_or("strict")
    }

    pub fn build_payload(&self, settled_ids: Vec<String>) -> Result<StartReviewPayload, String> {
        let facets: Vec<String> = self
            .available_facets
            .iter()
            .zip(self.selected_facets.iter())
            .filter_map(|(f, &on)| if on { Some(f.clone()) } else { None })
            .collect();
        if facets.is_empty() {
            return Err("Select at least one facet".to_string());
        }
        let runners: Vec<String> = self
            .available_runners
            .iter()
            .zip(self.selected_runners.iter())
            .filter_map(|(r, &on)| if on { Some(r.clone()) } else { None })
            .collect();
        if runners.is_empty() {
            return Err("Select at least one runner".to_string());
        }
        let base_ref = self.base_ref.trim();
        let hints = if self.extra_hint.trim().is_empty() {
            Vec::new()
        } else {
            vec![self.extra_hint.trim().to_string()]
        };
        Ok(StartReviewPayload {
            base_ref: if base_ref.is_empty() {
                "main".to_string()
            } else {
                base_ref.to_string()
            },
            committed_only: self.committed_only,
            facets,
            runners,
            hints,
            bar: self.current_bar().to_string(),
            settled_ids,
        })
    }
}

pub struct App {
    pub api_base: String,
    pub health: Option<HealthResponse>,
    pub config: Option<ConfigResponse>,
    pub connect_error: Option<String>,
    pub sse_connected: bool,

    pub reviews: Vec<ReviewSummary>,
    pub active_review: Option<ReviewRecord>,
    pub selected_index: usize,
    pub detail_scroll: u16,

    pub facet_filter: Option<String>,
    pub model_filter: Option<String>,
    pub agreement_filter: AgreementFilter,
    pub hide_settled: bool,

    pub input_mode: InputMode,
    pub chat_input: String,
    pub chat_runner_idx: usize,
    pub chat_busy: bool,
    pub status_busy: bool,
    pub launcher: Option<LauncherState>,
    pub launcher_busy: bool,

    pub notice: Option<String>,
    pub load_seq: u64,
    pub should_quit: bool,
}

impl App {
    pub fn new(api_base: String) -> Self {
        Self {
            api_base,
            health: None,
            config: None,
            connect_error: None,
            sse_connected: false,
            reviews: Vec::new(),
            active_review: None,
            selected_index: 0,
            detail_scroll: 0,
            facet_filter: None,
            model_filter: None,
            agreement_filter: AgreementFilter::All,
            hide_settled: false,
            input_mode: InputMode::Normal,
            chat_input: String::new(),
            chat_runner_idx: 0,
            chat_busy: false,
            status_busy: false,
            launcher: None,
            launcher_busy: false,
            notice: Some("Connecting to local Gleam backend...".to_string()),
            load_seq: 0,
            should_quit: false,
        }
    }

    pub fn next_seq(&mut self) -> u64 {
        self.load_seq = self.load_seq.saturating_add(1);
        self.load_seq
    }

    pub fn active_review_id(&self) -> Option<&str> {
        self.active_review.as_ref().map(|r| r.id.as_str())
    }

    pub fn filtered_findings(&self) -> Vec<&Finding> {
        let Some(rev) = &self.active_review else {
            return Vec::new();
        };
        rev.findings
            .iter()
            .filter(|f| {
                if let Some(facet) = &self.facet_filter {
                    if &f.facet != facet {
                        return false;
                    }
                }
                if self.model_filter.is_some() || self.agreement_filter != AgreementFilter::All {
                    let models = unique_model_keys(&f.sources);
                    if let Some(model) = &self.model_filter {
                        if !models.contains(model) {
                            return false;
                        }
                    }
                    match self.agreement_filter {
                        AgreementFilter::All => {}
                        AgreementFilter::Consensus if models.len() <= 1 => return false,
                        AgreementFilter::Unique if models.len() > 1 => return false,
                        _ => {}
                    }
                }
                !(self.hide_settled && (f.status == "dismissed" || f.status == "fixed"))
            })
            .collect()
    }

    pub fn selected_finding(&self) -> Option<&Finding> {
        let list = self.filtered_findings();
        list.get(self.selected_index).copied()
    }

    pub fn clamp_selection(&mut self) {
        let len = self.filtered_findings().len();
        if len == 0 {
            self.selected_index = 0;
        } else if self.selected_index >= len {
            self.selected_index = len - 1;
        }
    }

    pub fn select_next(&mut self) {
        let len = self.filtered_findings().len();
        if len > 0 && self.selected_index + 1 < len {
            self.selected_index += 1;
            self.detail_scroll = 0;
        }
    }

    pub fn select_prev(&mut self) {
        if self.selected_index > 0 {
            self.selected_index -= 1;
            self.detail_scroll = 0;
        }
    }

    pub fn cycle_facet_filter(&mut self) {
        let facets: Vec<String> = self
            .active_review
            .as_ref()
            .map(|r| r.facets.clone())
            .unwrap_or_default();
        if facets.is_empty() {
            self.facet_filter = None;
            return;
        }
        self.facet_filter = match &self.facet_filter {
            None => Some(facets[0].clone()),
            Some(cur) => match facets.iter().position(|f| f == cur) {
                Some(idx) if idx + 1 < facets.len() => Some(facets[idx + 1].clone()),
                _ => None,
            },
        };
        self.selected_index = 0;
        self.detail_scroll = 0;
    }

    pub fn available_models_in_review(&self) -> Vec<String> {
        let mut set = BTreeSet::new();
        if let Some(rev) = &self.active_review {
            for f in &rev.findings {
                for s in &f.sources {
                    set.insert(source_model_key(s));
                }
            }
        }
        set.into_iter().collect()
    }

    pub fn cycle_model_filter(&mut self) {
        let models = self.available_models_in_review();
        if models.is_empty() {
            self.model_filter = None;
            return;
        }
        self.model_filter = match &self.model_filter {
            None => Some(models[0].clone()),
            Some(cur) => match models.iter().position(|m| m == cur) {
                Some(idx) if idx + 1 < models.len() => Some(models[idx + 1].clone()),
                _ => None,
            },
        };
        self.selected_index = 0;
        self.detail_scroll = 0;
    }

    pub fn cycle_agreement_filter(&mut self) {
        self.agreement_filter = self.agreement_filter.next();
        self.selected_index = 0;
        self.detail_scroll = 0;
    }

    pub fn toggle_hide_settled(&mut self) {
        self.hide_settled = !self.hide_settled;
        self.clamp_selection();
        self.detail_scroll = 0;
    }

    pub fn chat_runner_options(&self) -> Vec<String> {
        let mut opts = vec!["(finding default)".to_string()];
        let mut seen = BTreeSet::new();
        if let Some(rev) = &self.active_review {
            for r in &rev.runners {
                if seen.insert(r.clone()) {
                    opts.push(r.clone());
                }
            }
        }
        if let Some(cfg) = &self.config {
            for entry in &cfg.runners {
                if seen.insert(entry.spec.clone()) {
                    opts.push(entry.spec.clone());
                }
            }
        }
        opts
    }

    pub fn selected_chat_runner_override(&self) -> Option<String> {
        if self.chat_runner_idx == 0 {
            return None;
        }
        self.chat_runner_options()
            .get(self.chat_runner_idx)
            .cloned()
    }

    pub fn carried_settled_ids(&self) -> Vec<String> {
        self.active_review
            .as_ref()
            .map(|rev| {
                rev.findings
                    .iter()
                    .filter(|f| f.status == "dismissed" || f.status == "fixed")
                    .map(|f| f.id.clone())
                    .collect()
            })
            .unwrap_or_default()
    }

    pub fn next_review_id_to_cycle(&self) -> Option<String> {
        if self.reviews.len() <= 1 {
            return None;
        }
        let current = self.active_review_id();
        let idx = current
            .and_then(|cid| self.reviews.iter().position(|r| r.id == cid))
            .unwrap_or(0);
        let next_idx = (idx + 1) % self.reviews.len();
        Some(self.reviews[next_idx].id.clone())
    }

    pub fn open_launcher(&mut self) {
        if let Some(cfg) = &self.config {
            self.launcher = Some(LauncherState::from_config(cfg));
            self.input_mode = InputMode::Launcher;
        } else {
            self.notice = Some("Backend not connected — press R to retry".to_string());
        }
    }

    /// Returns `Some(new_review_id)` whenever the caller should (re)subscribe SSE.
    pub fn apply_event(&mut self, event: BackendEvent) -> Option<String> {
        match event {
            BackendEvent::Connected {
                health,
                config,
                reviews,
                initial_review,
            } => {
                self.health = Some(health);
                self.config = Some(*config);
                self.connect_error = None;
                self.reviews = reviews;
                if let Some(rev) = initial_review {
                    let rev = *rev;
                    let rev_id = rev.id.clone();
                    self.active_review = Some(rev);
                    self.selected_index = 0;
                    self.detail_scroll = 0;
                    self.notice = Some(format!("Loaded review {rev_id}"));
                    return Some(rev_id);
                } else {
                    self.notice = Some("Connected. Press 'n' to start a new review.".to_string());
                }
            }
            BackendEvent::ConnectionFailed(err) => {
                self.health = None;
                self.sse_connected = false;
                self.connect_error = Some(err.clone());
                self.notice = Some(format!("Backend offline: {err}"));
            }
            BackendEvent::ReviewLoaded { seq, review } => {
                if seq != self.load_seq {
                    return None;
                }
                let review = *review;
                let rev_id = review.id.clone();
                self.active_review = Some(review);
                self.facet_filter = None;
                self.model_filter = None;
                self.agreement_filter = AgreementFilter::All;
                self.selected_index = 0;
                self.detail_scroll = 0;
                self.notice = Some(format!("Switched to review {rev_id}"));
                return Some(rev_id);
            }
            BackendEvent::ReviewStarted {
                seq,
                review,
                reviews,
            } => {
                self.launcher_busy = false;
                if seq != self.load_seq {
                    return None;
                }
                let review = *review;
                let rev_id = review.id.clone();
                self.reviews = reviews;
                self.active_review = Some(review);
                self.facet_filter = None;
                self.model_filter = None;
                self.agreement_filter = AgreementFilter::All;
                self.selected_index = 0;
                self.detail_scroll = 0;
                self.input_mode = InputMode::Normal;
                self.launcher = None;
                self.notice = Some(format!("Started review {rev_id}"));
                return Some(rev_id);
            }
            BackendEvent::ActionError { context, message } => {
                self.launcher_busy = false;
                self.status_busy = false;
                self.notice = Some(format!("{context}: {message}"));
            }
            BackendEvent::StatusUpdated {
                review_id,
                response,
            } => {
                self.status_busy = false;
                let response = *response;
                self.patch_finding_status(&review_id, response.finding, response.verdict);
                self.notice = Some("Finding status updated".to_string());
            }
            BackendEvent::ChatCompleted {
                review_id,
                finding_id,
                response,
            } => {
                self.chat_busy = false;
                if let Some(rev) = &mut self.active_review {
                    if rev.id == review_id {
                        rev.chats.insert(finding_id, response.messages);
                    }
                }
                self.notice = Some(format!("Reply from {}", response.runner));
            }
            BackendEvent::ChatFailed {
                review_id,
                finding_id,
                message,
            } => {
                self.chat_busy = false;
                let still_viewing = self.active_review_id() == Some(review_id.as_str())
                    && self.selected_finding().map(|f| f.id.as_str()) == Some(finding_id.as_str());
                if still_viewing {
                    self.notice = Some(format!("Chat failed: {message}"));
                }
            }
            BackendEvent::SseConnected(ok) => {
                self.sse_connected = ok;
            }
            BackendEvent::SseSnapshot(record) => {
                let record = *record;
                if self.active_review_id() == Some(record.id.as_str()) {
                    self.active_review = Some(record);
                    self.clamp_selection();
                }
            }
            BackendEvent::SseProgress(ev) => {
                if let Some(rev) = &mut self.active_review {
                    if rev.id == ev.review_id {
                        rev.completed_tasks = ev.completed_tasks;
                        rev.total_tasks = ev.total_tasks;
                        rev.progress.push(ev.item);
                        if rev.progress.len() > 64 {
                            let drain = rev.progress.len() - 64;
                            rev.progress.drain(0..drain);
                        }
                    }
                }
            }
            BackendEvent::SseCompleted { review, reviews } => {
                let review = *review;
                if let Some(list) = reviews {
                    self.reviews = list;
                }
                if self.active_review_id() == Some(review.id.as_str()) {
                    let count = review.findings.len();
                    let status = review.verdict.status.clone();
                    self.active_review = Some(review);
                    self.clamp_selection();
                    self.notice = Some(format!(
                        "Review completed: {count} finding(s) ({})",
                        status.to_uppercase()
                    ));
                }
            }
            BackendEvent::SseFindingStatus(ev) => {
                let ev = *ev;
                self.patch_finding_status(&ev.review_id, ev.finding, ev.verdict);
            }
            BackendEvent::SseChat(ev) => {
                if let Some(rev) = &mut self.active_review {
                    if rev.id == ev.review_id {
                        rev.chats.insert(ev.finding_id, ev.messages);
                    }
                }
            }
            BackendEvent::SseReviewError(ev) => {
                if let Some(rev) = &mut self.active_review {
                    if rev.id == ev.review_id {
                        rev.status = "failed".to_string();
                        rev.error = Some(ev.error.clone());
                    }
                }
                for summary in &mut self.reviews {
                    if summary.id == ev.review_id {
                        summary.status = "failed".to_string();
                    }
                }
                self.notice = Some(format!("Review failed: {}", ev.error));
            }
        }
        None
    }

    fn patch_finding_status(
        &mut self,
        review_id: &str,
        finding: Finding,
        verdict: crate::models::Verdict,
    ) {
        if let Some(rev) = &mut self.active_review {
            if rev.id == review_id {
                rev.verdict = verdict.clone();
                if let Some(slot) = rev.findings.iter_mut().find(|f| f.id == finding.id) {
                    *slot = finding;
                }
                self.clamp_selection();
            }
        }
        for summary in &mut self.reviews {
            if summary.id == review_id {
                summary.verdict = verdict.clone();
            }
        }
    }
}

pub fn source_model_key(source: &RunnerSource) -> String {
    format!("{}/{}", source.runner, source.model)
}

pub fn unique_model_keys(sources: &[RunnerSource]) -> Vec<String> {
    let mut keys = Vec::new();
    for s in sources {
        let key = source_model_key(s);
        if !keys.contains(&key) {
            keys.push(key);
        }
    }
    keys
}

pub fn safe_fence(content: &str) -> String {
    let mut max_run = 0usize;
    let mut current = 0usize;
    for ch in content.chars() {
        if ch == '`' {
            current += 1;
            if current > max_run {
                max_run = current;
            }
        } else {
            current = 0;
        }
    }
    "`".repeat(max_run.saturating_add(1).max(3))
}

pub fn format_finding_for_agent(finding: &Finding, snippet: Option<&CodeSnippet>) -> String {
    let models = unique_model_keys(&finding.sources).join(", ");
    let mut out = vec![
        format!(
            "Please review and fix this {} ({}) finding from buenzli:",
            finding.severity.to_uppercase(),
            finding.facet
        ),
        String::new(),
        format!("- Title: {}", finding.title),
        format!(
            "- Location: {}:{}-{}",
            finding.path, finding.start_line, finding.end_line
        ),
        format!(
            "- Impact: {} | Likelihood: {}",
            finding.impact, finding.likelihood
        ),
        format!("- Reported by: {models}"),
        format!("- Finding ID: {}", finding.id),
    ];
    if !finding.rationale.is_empty() {
        out.push(String::new());
        out.push("Rationale:".to_string());
        out.push(finding.rationale.clone());
    }
    if let Some(snip) = snippet {
        if !snip.lines.is_empty() {
            let hunk = snip
                .lines
                .iter()
                .map(|l| {
                    let prefix = match l.kind.as_str() {
                        "added" => '+',
                        "removed" => '-',
                        _ => ' ',
                    };
                    format!("{prefix}{}", l.content)
                })
                .collect::<Vec<_>>()
                .join("\n");
            let fence = safe_fence(&hunk);
            out.push(String::new());
            out.push(format!(
                "Referenced diff ({}:{}-{}):",
                snip.path, snip.start_line, snip.end_line
            ));
            out.push(format!("{fence}diff"));
            out.push(hunk);
            out.push(fence);
        }
    }
    if let Some(suggestion) = &finding.suggestion {
        if !suggestion.trim().is_empty() {
            let fence = safe_fence(suggestion);
            out.push(String::new());
            out.push("Suggested fix:".to_string());
            out.push(fence.clone());
            out.push(suggestion.clone());
            out.push(fence);
        }
    }
    out.join("\n")
}

/// Builds a terminal-portable OSC 52 clipboard escape sequence (`\x1b]52;c;<base64>\x07`).
pub fn osc52_clipboard_sequence(text: &str) -> String {
    format!("\x1b]52;c;{}\x07", base64_encode(text.as_bytes()))
}

fn base64_encode(input: &[u8]) -> String {
    const TABLE: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::with_capacity(input.len().div_ceil(3) * 4);
    for chunk in input.chunks(3) {
        let b0 = chunk[0] as u32;
        let b1 = if chunk.len() > 1 { chunk[1] as u32 } else { 0 };
        let b2 = if chunk.len() > 2 { chunk[2] as u32 } else { 0 };
        let n = (b0 << 16) | (b1 << 8) | b2;
        out.push(TABLE[((n >> 18) & 0x3f) as usize] as char);
        out.push(TABLE[((n >> 12) & 0x3f) as usize] as char);
        if chunk.len() > 1 {
            out.push(TABLE[((n >> 6) & 0x3f) as usize] as char);
        } else {
            out.push('=');
        }
        if chunk.len() > 2 {
            out.push(TABLE[(n & 0x3f) as usize] as char);
        } else {
            out.push('=');
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::api::{encode_path_segment, parse_sse_block, validate_loopback_base_url};
    use crate::models::{DiffLine, Verdict};

    fn sample_finding(id: &str, facet: &str, multi_model: bool) -> Finding {
        let mut sources = vec![RunnerSource {
            runner: "claude".to_string(),
            model: "default".to_string(),
            facet: facet.to_string(),
        }];
        if multi_model {
            sources.push(RunnerSource {
                runner: "openai".to_string(),
                model: "gpt-4.1".to_string(),
                facet: facet.to_string(),
            });
        }
        Finding {
            id: id.to_string(),
            path: "src/auth.gleam".to_string(),
            start_line: 10,
            end_line: 12,
            facet: facet.to_string(),
            severity: "major".to_string(),
            impact: "high".to_string(),
            likelihood: "medium".to_string(),
            title: "Token leak".to_string(),
            rationale: "Do not echo raw tokens".to_string(),
            suggestion: Some("```gleam\nredact(tok)\n```".to_string()),
            status: "open".to_string(),
            sources,
        }
    }

    #[test]
    fn validates_loopback_urls_strictly() {
        assert_eq!(
            validate_loopback_base_url("").unwrap(),
            "http://127.0.0.1:4800"
        );
        assert_eq!(
            validate_loopback_base_url("http://127.0.0.1:4899/extra").unwrap(),
            "http://127.0.0.1:4899"
        );
        assert_eq!(
            validate_loopback_base_url("http://localhost:4800").unwrap(),
            "http://localhost:4800"
        );
        assert_eq!(
            validate_loopback_base_url("http://[::1]:4800").unwrap(),
            "http://[::1]:4800"
        );
        assert!(validate_loopback_base_url("https://127.0.0.1:4800").is_err());
        assert!(validate_loopback_base_url("http://evil.example:4800").is_err());
        assert!(validate_loopback_base_url("http://user:pass@127.0.0.1:4800").is_err());
        assert!(validate_loopback_base_url("http://127.0.0.1:4800?x=1").is_err());
    }

    #[test]
    fn encodes_finding_id_path_segments() {
        let encoded = encode_path_segment("src/auth.gleam:10:security:token-leak");
        assert!(encoded.contains("%2F"));
        assert!(encoded.contains("%3A"));
        assert!(!encoded.contains('/'));
    }

    #[test]
    fn parses_sse_blocks_and_ignores_comments() {
        let lines = vec![
            ": heartbeat".to_string(),
            "event: progress".to_string(),
            "data: {\"ok\":true}".to_string(),
        ];
        let frame = parse_sse_block(&lines).expect("expected SSE frame");
        assert_eq!(frame.event, "progress");
        assert_eq!(frame.data, "{\"ok\":true}");
    }

    #[test]
    fn filters_consensus_and_settled_findings() {
        let mut app = App::new("http://127.0.0.1:4800".to_string());
        let mut settled = sample_finding("f2", "performance", false);
        settled.status = "dismissed".to_string();
        app.active_review = Some(ReviewRecord {
            id: "rev-1".to_string(),
            status: "completed".to_string(),
            error: None,
            base_ref: "main".to_string(),
            bar: "strict".to_string(),
            verdict: Verdict {
                status: "blocked".to_string(),
                reasons: vec!["major".to_string()],
            },
            facets: vec!["security".to_string(), "performance".to_string()],
            runners: vec!["claude".to_string(), "openai:gpt-4.1".to_string()],
            files_changed: 1,
            total_tasks: 4,
            completed_tasks: 4,
            progress: vec![],
            findings: vec![sample_finding("f1", "security", true), settled],
            snippets: std::collections::HashMap::new(),
            hint_answers: vec![],
            takeaways: vec![],
            failures: vec![],
            chats: std::collections::HashMap::new(),
        });

        assert_eq!(app.filtered_findings().len(), 2);
        app.cycle_agreement_filter();
        assert_eq!(app.agreement_filter, AgreementFilter::Consensus);
        assert_eq!(app.filtered_findings().len(), 1);
        assert_eq!(app.filtered_findings()[0].id, "f1");

        app.agreement_filter = AgreementFilter::All;
        app.toggle_hide_settled();
        assert_eq!(app.filtered_findings().len(), 1);
        assert_eq!(app.carried_settled_ids(), vec!["f2".to_string()]);
    }

    #[test]
    fn formats_agent_prompt_with_dynamic_fences_and_osc52() {
        let finding = sample_finding("f1", "security", true);
        let snippet = CodeSnippet {
            path: "src/auth.gleam".to_string(),
            start_line: 10,
            end_line: 11,
            lines: vec![DiffLine {
                kind: "added".to_string(),
                old_line: None,
                new_line: Some(10),
                content: "io.println(token)".to_string(),
            }],
        };
        let text = format_finding_for_agent(&finding, Some(&snippet));
        assert!(text.contains("MAJOR (security)"));
        assert!(text.contains("+io.println(token)"));
        assert!(text.contains("````\n```gleam"));
        assert_eq!(osc52_clipboard_sequence("hi"), "\x1b]52;c;aGk=\x07");
    }
}
