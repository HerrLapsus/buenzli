use std::collections::BTreeSet;

use ratatui::widgets::ListState;

use crate::api::BackendEvent;
use crate::models::{
    CodeSnippet, ConfigResponse, Finding, HealthResponse, PostMergeReport, ReviewRecord,
    ReviewSummary, RunnerSource, StartReviewPayload,
};

pub const MAX_OSC52_RAW_BYTES: usize = 74_994;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum InputMode {
    Normal,
    ChatInput,
    Launcher,
    PostMergeModal,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SseAction {
    Subscribe(String),
    Stop,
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
    pub pr_ref: String,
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
            pr_ref: String::new(),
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
        let pr = if self.pr_ref.trim().is_empty() {
            None
        } else {
            Some(self.pr_ref.trim().to_string())
        };
        Ok(StartReviewPayload {
            base_ref: if base_ref.is_empty() {
                "main".to_string()
            } else {
                base_ref.to_string()
            },
            pr,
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
    pub active_stream_id: u64,

    pub reviews: Vec<ReviewSummary>,
    pub active_review: Option<ReviewRecord>,
    pub selected_index: usize,
    pub list_state: ListState,
    pub detail_scroll: u16,

    pub facet_filter: Option<String>,
    pub model_filter: Option<String>,
    pub agreement_filter: AgreementFilter,
    pub hide_settled: bool,

    pub input_mode: InputMode,
    pub chat_input: String,
    pub chat_target: Option<(String, String)>,
    pub chat_runner_idx: usize,
    pub chat_busy: bool,
    pub status_busy: bool,
    pub launcher: Option<LauncherState>,
    pub launcher_busy: bool,

    pub post_merge_input: String,
    pub post_merge_busy: bool,
    pub post_merge_report: Option<PostMergeReport>,
    pub post_merge_error: Option<String>,
    pub post_merge_scroll: u16,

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
            active_stream_id: 0,
            reviews: Vec::new(),
            active_review: None,
            selected_index: 0,
            list_state: ListState::default(),
            detail_scroll: 0,
            facet_filter: None,
            model_filter: None,
            agreement_filter: AgreementFilter::All,
            hide_settled: false,
            input_mode: InputMode::Normal,
            chat_input: String::new(),
            chat_target: None,
            chat_runner_idx: 0,
            chat_busy: false,
            status_busy: false,
            launcher: None,
            launcher_busy: false,
            post_merge_input: String::new(),
            post_merge_busy: false,
            post_merge_report: None,
            post_merge_error: None,
            post_merge_scroll: 0,
            notice: Some("Connecting to local Gleam backend...".to_string()),
            load_seq: 0,
            should_quit: false,
        }
    }

    pub fn next_seq(&mut self) -> u64 {
        self.load_seq = self.load_seq.saturating_add(1);
        self.load_seq
    }

    pub fn next_stream_id(&mut self) -> u64 {
        self.active_stream_id = self.active_stream_id.saturating_add(1);
        self.sse_connected = false;
        self.active_stream_id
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
            self.list_state.select(None);
        } else {
            if self.selected_index >= len {
                self.selected_index = len - 1;
            }
            self.list_state.select(Some(self.selected_index));
        }
    }

    pub fn select_next(&mut self) {
        let len = self.filtered_findings().len();
        if len > 0 && self.selected_index + 1 < len {
            self.selected_index += 1;
            self.list_state.select(Some(self.selected_index));
            self.detail_scroll = 0;
        }
    }

    pub fn select_prev(&mut self) {
        if self.selected_index > 0 {
            self.selected_index -= 1;
            self.list_state.select(Some(self.selected_index));
            self.detail_scroll = 0;
        }
    }

    pub fn reset_filters_and_selection(&mut self) {
        self.facet_filter = None;
        self.model_filter = None;
        self.agreement_filter = AgreementFilter::All;
        self.selected_index = 0;
        self.detail_scroll = 0;
        self.list_state = ListState::default();
        self.clamp_selection();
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
        self.clamp_selection();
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
        self.clamp_selection();
    }

    pub fn cycle_agreement_filter(&mut self) {
        self.agreement_filter = self.agreement_filter.next();
        self.selected_index = 0;
        self.detail_scroll = 0;
        self.clamp_selection();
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

    /// Applies an asynchronous backend event and returns an optional SSE lifecycle command.
    pub fn apply_event(&mut self, event: BackendEvent) -> Option<SseAction> {
        match event {
            BackendEvent::Connected {
                seq,
                health,
                config,
                reviews,
                initial_review,
            } => {
                self.health = Some(health);
                self.config = Some(*config);
                self.connect_error = None;
                self.reviews = reviews;
                if seq != self.load_seq {
                    return None;
                }
                if let Some(rev) = initial_review {
                    let rev = *rev;
                    let rev_id = rev.id.clone();
                    self.active_review = Some(rev);
                    self.reset_filters_and_selection();
                    self.notice = Some(format!("Loaded review {rev_id}"));
                    return Some(SseAction::Subscribe(rev_id));
                } else {
                    self.active_review = None;
                    self.reset_filters_and_selection();
                    self.notice = Some("Connected. Press 'n' to start a new review.".to_string());
                    return Some(SseAction::Stop);
                }
            }
            BackendEvent::ConnectionFailed { seq, message } => {
                if seq != self.load_seq {
                    return None;
                }
                self.health = None;
                self.sse_connected = false;
                self.connect_error = Some(message.clone());
                self.notice = Some(format!("Backend offline: {message}"));
                return Some(SseAction::Stop);
            }
            BackendEvent::ReviewLoaded { seq, review } => {
                if seq != self.load_seq {
                    return None;
                }
                let review = *review;
                let rev_id = review.id.clone();
                self.active_review = Some(review);
                self.reset_filters_and_selection();
                self.notice = Some(format!("Switched to review {rev_id}"));
                return Some(SseAction::Subscribe(rev_id));
            }
            BackendEvent::LoadReviewFailed { seq, message } => {
                if seq == self.load_seq {
                    self.notice = Some(format!("Load review failed: {message}"));
                }
            }
            BackendEvent::ReviewStarted {
                seq,
                review,
                reviews,
            } => {
                self.launcher_busy = false;
                if let Some(list) = reviews {
                    self.reviews = list;
                }
                if seq != self.load_seq {
                    return None;
                }
                let review = *review;
                let rev_id = review.id.clone();
                self.active_review = Some(review);
                self.reset_filters_and_selection();
                self.input_mode = InputMode::Normal;
                self.launcher = None;
                self.notice = Some(format!("Started review {rev_id}"));
                return Some(SseAction::Subscribe(rev_id));
            }
            BackendEvent::StartReviewFailed { seq, message } => {
                self.launcher_busy = false;
                if seq == self.load_seq {
                    self.notice = Some(format!("Start review failed: {message}"));
                }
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
            BackendEvent::StatusUpdateFailed { message } => {
                self.status_busy = false;
                self.notice = Some(format!("Status update failed: {message}"));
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
            BackendEvent::SseConnected {
                stream_id,
                connected,
            } => {
                if stream_id == self.active_stream_id {
                    self.sse_connected = connected;
                }
            }
            BackendEvent::SseSnapshot { stream_id, review } => {
                if stream_id != self.active_stream_id {
                    return None;
                }
                let record = *review;
                if self.active_review_id() == Some(record.id.as_str()) {
                    self.active_review = Some(record);
                    self.clamp_selection();
                }
            }
            BackendEvent::SseProgress { stream_id, payload } => {
                if stream_id != self.active_stream_id {
                    return None;
                }
                if let Some(rev) = &mut self.active_review {
                    if rev.id == payload.review_id {
                        rev.completed_tasks = payload.completed_tasks;
                        rev.total_tasks = payload.total_tasks;
                        rev.progress.push(payload.item);
                        if rev.progress.len() > 64 {
                            let drain = rev.progress.len() - 64;
                            rev.progress.drain(0..drain);
                        }
                    }
                }
            }
            BackendEvent::SseCompleted {
                stream_id,
                review,
                reviews,
            } => {
                if let Some(list) = reviews {
                    self.reviews = list;
                }
                if stream_id != self.active_stream_id {
                    return None;
                }
                let review = *review;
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
            BackendEvent::SseFindingStatus { stream_id, payload } => {
                if stream_id != self.active_stream_id {
                    return None;
                }
                let ev = *payload;
                self.patch_finding_status(&ev.review_id, ev.finding, ev.verdict);
            }
            BackendEvent::SseChat { stream_id, payload } => {
                if stream_id != self.active_stream_id {
                    return None;
                }
                if let Some(rev) = &mut self.active_review {
                    if rev.id == payload.review_id {
                        rev.chats.insert(payload.finding_id, payload.messages);
                    }
                }
            }
            BackendEvent::SseReviewError { stream_id, payload } => {
                if stream_id != self.active_stream_id {
                    return None;
                }
                if let Some(rev) = &mut self.active_review {
                    if rev.id == payload.review_id {
                        rev.status = "failed".to_string();
                        rev.error = Some(payload.error.clone());
                        self.notice = Some(format!("Review failed: {}", payload.error));
                    }
                }
            }
            BackendEvent::PostMergeChecked { report } => {
                self.post_merge_busy = false;
                self.post_merge_error = None;
                self.post_merge_scroll = 0;
                let status = report.status.to_uppercase();
                self.post_merge_report = Some(*report);
                self.notice = Some(format!("Post-merge check: {status}"));
            }
            BackendEvent::PostMergeFailed { message } => {
                self.post_merge_busy = false;
                self.post_merge_report = None;
                self.post_merge_scroll = 0;
                self.post_merge_error = Some(message.clone());
                self.notice = Some(format!("Post-merge check failed: {message}"));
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
        let prev_selected_id = self.selected_finding().map(|f| f.id.clone());
        if let Some(rev) = &mut self.active_review {
            if rev.id == review_id {
                rev.verdict = verdict;
                if let Some(slot) = rev.findings.iter_mut().find(|f| f.id == finding.id) {
                    *slot = finding;
                }
                self.clamp_selection();
                if self.selected_finding().map(|f| f.id.as_str()) != prev_selected_id.as_deref() {
                    self.detail_scroll = 0;
                }
            }
        }
    }
}

/// Strips ANSI CSI/OSC/DCS escape sequences, C0/C1 control characters, and Unicode BiDi
/// overrides from untrusted repository/LLM strings before rendering in `ratatui`, and
/// expands `\t` into four spaces so terminal column widths remain accurate.
pub fn sanitize_terminal_text(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len());
    let mut chars = raw.chars().peekable();

    while let Some(ch) = chars.next() {
        match ch {
            '\t' => out.push_str("    "),
            '\x1b' => skip_escape_sequence(&mut chars),
            '\u{009b}' => skip_csi_body(&mut chars),
            '\u{009d}' | '\u{0090}' | '\u{0098}' | '\u{009e}' | '\u{009f}' => {
                skip_st_terminated(&mut chars);
            }
            c if c.is_control() || is_bidi_control(c) => {}
            c => out.push(c),
        }
    }
    out
}

fn skip_escape_sequence(chars: &mut std::iter::Peekable<std::str::Chars<'_>>) {
    match chars.peek().copied() {
        Some('[') => {
            chars.next();
            skip_csi_body(chars);
        }
        Some(']' | 'P' | 'X' | '^' | '_') => {
            chars.next();
            skip_st_terminated(chars);
        }
        Some(_) => {
            chars.next();
        }
        None => {}
    }
}

fn skip_csi_body(chars: &mut std::iter::Peekable<std::str::Chars<'_>>) {
    for c in chars.by_ref() {
        if ('@'..='~').contains(&c) {
            break;
        }
    }
}

fn skip_st_terminated(chars: &mut std::iter::Peekable<std::str::Chars<'_>>) {
    while let Some(c) = chars.next() {
        if c == '\x07' || c == '\u{009c}' {
            break;
        }
        if c == '\x1b' && chars.peek() == Some(&'\\') {
            chars.next();
            break;
        }
    }
}

fn is_bidi_control(ch: char) -> bool {
    matches!(
        ch,
        '\u{200E}' | '\u{200F}' | '\u{061C}' | '\u{202A}'..='\u{202E}' | '\u{2066}'..='\u{2069}'
    )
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

pub fn distinct_model_count(sources: &[RunnerSource]) -> usize {
    let mut count = 0usize;
    for (idx, src) in sources.iter().enumerate() {
        let dup = sources[..idx]
            .iter()
            .any(|prev| prev.runner == src.runner && prev.model == src.model);
        if !dup {
            count += 1;
        }
    }
    count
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

/// Builds a terminal-safe OSC 52 clipboard escape sequence (`\x1b]52;c;<base64>\x07`),
/// returning `(sequence, was_truncated)` capped at `MAX_OSC52_RAW_BYTES`.
pub fn osc52_clipboard_sequence(text: &str) -> (String, bool) {
    let (slice, truncated) = truncate_utf8_prefix(text, MAX_OSC52_RAW_BYTES);
    (
        format!("\x1b]52;c;{}\x07", base64_encode(slice.as_bytes())),
        truncated,
    )
}

fn truncate_utf8_prefix(text: &str, max_bytes: usize) -> (&str, bool) {
    if text.len() <= max_bytes {
        return (text, false);
    }
    let mut end = max_bytes;
    while end > 0 && !text.is_char_boundary(end) {
        end -= 1;
    }
    (&text[..end], true)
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
    use crate::api::validate_loopback_base_url;
    use crate::models::{DiffLine, RunnerCatalogEntry, Verdict};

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

    fn sample_review(id: &str, findings: Vec<Finding>) -> ReviewRecord {
        ReviewRecord {
            id: id.to_string(),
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
            findings,
            snippets: std::collections::HashMap::new(),
            hint_answers: vec![],
            takeaways: vec![],
            failures: vec![],
            chats: std::collections::HashMap::new(),
        }
    }

    #[test]
    fn sanitizes_terminal_escape_sequences_control_chars_and_tabs() {
        let hostile =
            "ok\x1b[31mRED\x1b[0m \x1b]52;c;cHdu\x07\u{009b}2J\r\x08\u{202E}bidi\tindented";
        let clean = sanitize_terminal_text(hostile);
        assert_eq!(clean, "okRED bidi    indented");
        assert!(!clean.contains('\x1b'));
        assert!(!clean.contains('\r'));
        assert!(!clean.contains('\x07'));
        assert!(!clean.contains('\t'));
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
    fn filters_consensus_and_settled_findings() {
        let mut app = App::new("http://127.0.0.1:4800".to_string());
        let mut settled = sample_finding("f2", "performance", false);
        settled.status = "dismissed".to_string();
        app.active_review = Some(sample_review(
            "rev-1",
            vec![sample_finding("f1", "security", true), settled],
        ));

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
    fn apply_event_enforces_load_seq_and_stream_id_isolation() {
        let mut app = App::new("http://127.0.0.1:4800".to_string());
        let seq1 = app.next_seq();
        let seq2 = app.next_seq();

        // Stale seq1 ReviewLoaded is ignored
        let action = app.apply_event(BackendEvent::ReviewLoaded {
            seq: seq1,
            review: Box::new(sample_review("rev-old", vec![])),
        });
        assert_eq!(action, None);
        assert!(app.active_review.is_none());

        // Current seq2 succeeds and requests SSE subscribe
        let action = app.apply_event(BackendEvent::ReviewLoaded {
            seq: seq2,
            review: Box::new(sample_review("rev-new", vec![])),
        });
        assert_eq!(action, Some(SseAction::Subscribe("rev-new".to_string())));

        let sid = app.next_stream_id();
        app.apply_event(BackendEvent::SseConnected {
            stream_id: sid,
            connected: true,
        });
        assert!(app.sse_connected);

        // Cancelled earlier stream cannot clobber sse_connected
        app.apply_event(BackendEvent::SseConnected {
            stream_id: sid - 1,
            connected: false,
        });
        assert!(app.sse_connected);

        // StatusUpdateFailed does not clear unrelated launcher_busy
        app.launcher_busy = true;
        app.status_busy = true;
        app.apply_event(BackendEvent::StatusUpdateFailed {
            message: "404".to_string(),
        });
        assert!(!app.status_busy);
        assert!(app.launcher_busy);
    }

    #[test]
    fn launcher_validates_selection_and_defaults_blank_base_ref() {
        let cfg = ConfigResponse {
            default_bar: "standard".to_string(),
            default_facets: vec!["security".to_string()],
            default_hints: vec!["Standing hint".to_string()],
            available_facets: vec!["security".to_string(), "performance".to_string()],
            quality_bars: vec![
                "lenient".to_string(),
                "standard".to_string(),
                "strict".to_string(),
            ],
            runners: vec![RunnerCatalogEntry {
                spec: "claude".to_string(),
                configured: true,
            }],
        };
        let mut launcher = LauncherState::from_config(&cfg);
        launcher.base_ref = "   ".to_string();
        let payload = launcher.build_payload(vec!["f1".to_string()]).unwrap();
        assert_eq!(payload.base_ref, "main");
        assert_eq!(payload.pr, None);
        assert_eq!(payload.bar, "standard");
        assert_eq!(payload.facets, vec!["security"]);
        assert_eq!(payload.runners, vec!["claude"]);
        assert!(payload.hints.is_empty());

        launcher.pr_ref = "  #15  ".to_string();
        let pr_payload = launcher.build_payload(vec![]).unwrap();
        assert_eq!(pr_payload.pr, Some("#15".to_string()));

        launcher.selected_facets = vec![false, false];
        assert!(launcher.build_payload(vec![]).is_err());
    }

    #[test]
    fn post_merge_events_update_report_error_and_reset_scroll() {
        let mut app = App::new("http://127.0.0.1:4800".to_string());
        app.post_merge_busy = true;
        app.post_merge_scroll = 7;

        let report = PostMergeReport {
            target: "#14".to_string(),
            commit_sha: Some("2621738".to_string()),
            status: "failed".to_string(),
            summary: "CI failed".to_string(),
            failing_run_name: Some("CI".to_string()),
            failing_run_url: Some(
                "https://github.com/HerrLapsus/buenzli/actions/runs/1".to_string(),
            ),
            error_excerpt: Some("error: test failed".to_string()),
        };
        app.apply_event(BackendEvent::PostMergeChecked {
            report: Box::new(report),
        });
        assert!(!app.post_merge_busy);
        assert_eq!(app.post_merge_scroll, 0);
        assert!(app.post_merge_error.is_none());
        let saved = app.post_merge_report.as_ref().unwrap();
        assert_eq!(
            saved.failing_run_url.as_deref(),
            Some("https://github.com/HerrLapsus/buenzli/actions/runs/1")
        );

        app.post_merge_busy = true;
        app.post_merge_scroll = 4;
        app.apply_event(BackendEvent::PostMergeFailed {
            message: "gh not authenticated".to_string(),
        });
        assert!(!app.post_merge_busy);
        assert_eq!(app.post_merge_scroll, 0);
        assert!(app.post_merge_report.is_none());
        assert_eq!(
            app.post_merge_error.as_deref(),
            Some("gh not authenticated")
        );
    }

    #[test]
    fn formats_agent_prompt_base64_padding_and_osc52_cap() {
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

        assert_eq!(base64_encode(b""), "");
        assert_eq!(base64_encode(b"a"), "YQ==");
        assert_eq!(base64_encode(b"hi"), "aGk=");
        assert_eq!(base64_encode(b"abc"), "YWJj");

        let (small_seq, small_trunc) = osc52_clipboard_sequence("hi");
        assert_eq!(small_seq, "\x1b]52;c;aGk=\x07");
        assert!(!small_trunc);

        let huge = "x".repeat(MAX_OSC52_RAW_BYTES + 500);
        let (_big_seq, big_trunc) = osc52_clipboard_sequence(&huge);
        assert!(big_trunc);
    }
}
