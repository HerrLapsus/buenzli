use std::io::{BufRead, BufReader, Read};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::Sender;
use std::sync::Arc;
use std::thread;
use std::time::Duration;

use percent_encoding::{utf8_percent_encode, AsciiSet, NON_ALPHANUMERIC};
use serde::de::DeserializeOwned;
use url::{Host, Url};

use crate::models::{
    ApiErrorBody, ChatEventPayload, ChatResponse, ConfigResponse, FindingStatusEventPayload,
    HealthResponse, ProgressEventPayload, ReviewErrorEventPayload, ReviewRecord, ReviewSummary,
    ReviewsListResponse, StartReviewPayload, StatusUpdateResponse,
};

pub const DEFAULT_API_BASE: &str = "http://127.0.0.1:4800";

const MAX_RESPONSE_BYTES: u64 = 4 * 1024 * 1024;
const MAX_SSE_EVENT_BYTES: usize = 4 * 1024 * 1024;
const MAX_SSE_LINE_BYTES: usize = 512 * 1024;

// RFC 3986 unreserved characters are left unencoded; everything else (including `/` and `:`) is percent-encoded.
const PATH_SEGMENT_ENCODE_SET: &AsciiSet = &NON_ALPHANUMERIC
    .remove(b'-')
    .remove(b'_')
    .remove(b'.')
    .remove(b'~');

#[derive(Debug)]
pub enum BackendEvent {
    Connected {
        health: HealthResponse,
        config: Box<ConfigResponse>,
        reviews: Vec<ReviewSummary>,
        initial_review: Option<Box<ReviewRecord>>,
    },
    ConnectionFailed(String),
    ReviewLoaded {
        seq: u64,
        review: Box<ReviewRecord>,
    },
    ReviewStarted {
        seq: u64,
        review: Box<ReviewRecord>,
        reviews: Vec<ReviewSummary>,
    },
    ActionError {
        context: String,
        message: String,
    },
    StatusUpdated {
        review_id: String,
        response: Box<StatusUpdateResponse>,
    },
    ChatCompleted {
        review_id: String,
        finding_id: String,
        response: ChatResponse,
    },
    ChatFailed {
        review_id: String,
        finding_id: String,
        message: String,
    },
    SseConnected(bool),
    SseSnapshot(Box<ReviewRecord>),
    SseProgress(ProgressEventPayload),
    SseCompleted {
        review: Box<ReviewRecord>,
        reviews: Option<Vec<ReviewSummary>>,
    },
    SseFindingStatus(Box<FindingStatusEventPayload>),
    SseChat(ChatEventPayload),
    SseReviewError(ReviewErrorEventPayload),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SseFrame {
    pub event: String,
    pub data: String,
}

#[derive(Clone)]
pub struct ApiClient {
    base_url: String,
    agent: ureq::Agent,
    sse_agent: ureq::Agent,
}

impl ApiClient {
    pub fn new(raw_base: &str) -> Result<Self, String> {
        let base_url = validate_loopback_base_url(raw_base)?;
        let agent = ureq::AgentBuilder::new()
            .timeout_connect(Duration::from_secs(3))
            .timeout(Duration::from_secs(120))
            .redirects(0)
            .build();
        let sse_agent = ureq::AgentBuilder::new()
            .timeout_connect(Duration::from_secs(3))
            .timeout_read(Duration::from_secs(30))
            .redirects(0)
            .build();
        Ok(Self {
            base_url,
            agent,
            sse_agent,
        })
    }

    pub fn base_url(&self) -> &str {
        &self.base_url
    }

    pub fn health(&self) -> Result<HealthResponse, String> {
        self.get_json("/api/health")
    }

    pub fn config(&self) -> Result<ConfigResponse, String> {
        self.get_json("/api/config")
    }

    pub fn list_reviews(&self) -> Result<Vec<ReviewSummary>, String> {
        let res: ReviewsListResponse = self.get_json("/api/reviews")?;
        Ok(res.reviews)
    }

    pub fn get_review(&self, review_id: &str) -> Result<ReviewRecord, String> {
        let path = format!("/api/reviews/{}", encode_path_segment(review_id));
        self.get_json(&path)
    }

    pub fn start_review(&self, payload: &StartReviewPayload) -> Result<ReviewRecord, String> {
        self.post_json("/api/reviews", payload)
    }

    pub fn update_finding_status(
        &self,
        review_id: &str,
        finding_id: &str,
        status: &str,
    ) -> Result<StatusUpdateResponse, String> {
        let path = format!(
            "/api/reviews/{}/findings/{}/status",
            encode_path_segment(review_id),
            encode_path_segment(finding_id)
        );
        self.post_json(&path, &serde_json::json!({ "status": status }))
    }

    pub fn send_finding_chat(
        &self,
        review_id: &str,
        finding_id: &str,
        message: &str,
        runner: Option<&str>,
    ) -> Result<ChatResponse, String> {
        let path = format!(
            "/api/reviews/{}/findings/{}/chat",
            encode_path_segment(review_id),
            encode_path_segment(finding_id)
        );
        let body = match runner.filter(|r| !r.trim().is_empty()) {
            Some(r) => serde_json::json!({ "message": message, "runner": r.trim() }),
            None => serde_json::json!({ "message": message }),
        };
        self.post_json(&path, &body)
    }

    pub fn spawn_sse_stream(&self, review_id: String, tx: Sender<BackendEvent>) -> Arc<AtomicBool> {
        let stop = Arc::new(AtomicBool::new(false));
        let stop_flag = Arc::clone(&stop);
        let client = self.clone();

        thread::spawn(move || {
            let url = format!(
                "{}/api/reviews/{}/events",
                client.base_url,
                encode_path_segment(&review_id)
            );
            while !stop_flag.load(Ordering::Relaxed) {
                match client.sse_agent.get(&url).call() {
                    Ok(resp) => {
                        let _ = tx.send(BackendEvent::SseConnected(true));
                        let mut reader = BufReader::new(resp.into_reader());
                        stream_sse_frames(&client, &mut reader, &stop_flag, &tx);
                        let _ = tx.send(BackendEvent::SseConnected(false));
                    }
                    Err(_) => {
                        let _ = tx.send(BackendEvent::SseConnected(false));
                    }
                }
                if stop_flag.load(Ordering::Relaxed) {
                    break;
                }
                // Brief reconnect backoff while still polling stop_flag
                for _ in 0..10 {
                    if stop_flag.load(Ordering::Relaxed) {
                        break;
                    }
                    thread::sleep(Duration::from_millis(150));
                }
            }
        });

        stop
    }

    fn get_json<T: DeserializeOwned>(&self, path: &str) -> Result<T, String> {
        let url = format!("{}{}", self.base_url, path);
        let resp = self.agent.get(&url).call();
        parse_ureq_json(resp)
    }

    fn post_json<B: serde::Serialize, T: DeserializeOwned>(
        &self,
        path: &str,
        body: &B,
    ) -> Result<T, String> {
        let url = format!("{}{}", self.base_url, path);
        let payload = serde_json::to_string(body)
            .map_err(|e| format!("Failed to serialize request JSON: {e}"))?;
        let resp = self
            .agent
            .post(&url)
            .set("content-type", "application/json")
            .send_string(&payload);
        parse_ureq_json(resp)
    }
}

pub fn validate_loopback_base_url(raw: &str) -> Result<String, String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Ok(DEFAULT_API_BASE.to_string());
    }
    let parsed = Url::parse(trimmed).map_err(|_| "Invalid backend URL".to_string())?;
    if parsed.scheme() != "http" {
        return Err("Backend URL must use loopback http://".to_string());
    }
    if !parsed.username().is_empty() || parsed.password().is_some() {
        return Err("Backend URL must not contain embedded credentials".to_string());
    }
    if parsed.query().is_some() || parsed.fragment().is_some() {
        return Err("Backend URL must not contain query parameters or fragments".to_string());
    }
    let host_allowed = match parsed.host() {
        Some(Host::Domain(domain)) => domain.eq_ignore_ascii_case("localhost"),
        Some(Host::Ipv4(ip)) => ip.is_loopback(),
        Some(Host::Ipv6(ip)) => ip.is_loopback(),
        None => false,
    };
    if !host_allowed {
        return Err(
            "Refusing to connect to non-loopback backend host (use 127.0.0.1, localhost, or [::1])"
                .to_string(),
        );
    }
    let host_str = parsed
        .host_str()
        .ok_or_else(|| "Backend URL missing host".to_string())?;
    let port_part = match parsed.port() {
        Some(p) => format!(":{p}"),
        None => String::new(),
    };
    Ok(format!("http://{host_str}{port_part}"))
}

pub fn encode_path_segment(segment: &str) -> String {
    utf8_percent_encode(segment, PATH_SEGMENT_ENCODE_SET).to_string()
}

pub fn parse_sse_block(lines: &[String]) -> Option<SseFrame> {
    let mut event_name = String::from("message");
    let mut data_lines: Vec<&str> = Vec::new();
    let mut total_bytes: usize = 0;

    for raw in lines {
        let line = raw.trim_end_matches(['\r', '\n']);
        if line.is_empty() || line.starts_with(':') {
            continue;
        }
        if let Some(rest) = line.strip_prefix("event:") {
            let trimmed = rest.trim();
            if !trimmed.is_empty() {
                event_name = trimmed.to_string();
            }
        } else if let Some(rest) = line.strip_prefix("data:") {
            let value = rest.strip_prefix(' ').unwrap_or(rest);
            total_bytes = total_bytes.saturating_add(value.len());
            if total_bytes > MAX_SSE_EVENT_BYTES {
                return None;
            }
            data_lines.push(value);
        }
    }

    if data_lines.is_empty() {
        None
    } else {
        Some(SseFrame {
            event: event_name,
            data: data_lines.join("\n"),
        })
    }
}

fn stream_sse_frames<R: Read>(
    client: &ApiClient,
    reader: &mut BufReader<R>,
    stop: &AtomicBool,
    tx: &Sender<BackendEvent>,
) {
    let mut block_lines: Vec<String> = Vec::new();
    let mut block_bytes: usize = 0;
    let mut line_buf = String::new();

    while !stop.load(Ordering::Relaxed) {
        line_buf.clear();
        match read_bounded_line(reader, &mut line_buf, MAX_SSE_LINE_BYTES) {
            Ok(0) => break,
            Ok(_) => {
                let clean = line_buf.trim_end_matches(['\r', '\n']);
                if clean.is_empty() {
                    if let Some(frame) = parse_sse_block(&block_lines) {
                        dispatch_sse_frame(client, frame, tx);
                    }
                    block_lines.clear();
                    block_bytes = 0;
                } else {
                    block_bytes = block_bytes.saturating_add(clean.len());
                    if block_bytes <= MAX_SSE_EVENT_BYTES {
                        block_lines.push(clean.to_string());
                    }
                }
            }
            Err(err)
                if err.kind() == std::io::ErrorKind::TimedOut
                    || err.kind() == std::io::ErrorKind::WouldBlock =>
            {
                // Heartbeat/read timeout: re-check stop flag and continue waiting
                continue;
            }
            Err(_) => break,
        }
    }
}

fn read_bounded_line<R: BufRead>(
    reader: &mut R,
    out: &mut String,
    max_bytes: usize,
) -> std::io::Result<usize> {
    let mut raw = Vec::new();
    let mut total = 0usize;
    loop {
        let buf = reader.fill_buf()?;
        if buf.is_empty() {
            break;
        }
        if let Some(pos) = buf.iter().position(|&b| b == b'\n') {
            let take = pos + 1;
            let room = max_bytes.saturating_sub(raw.len());
            let copy_len = take.min(room);
            raw.extend_from_slice(&buf[..copy_len]);
            reader.consume(take);
            total += take;
            break;
        } else {
            let len = buf.len();
            let room = max_bytes.saturating_sub(raw.len());
            let copy_len = len.min(room);
            raw.extend_from_slice(&buf[..copy_len]);
            reader.consume(len);
            total += len;
        }
    }
    *out = String::from_utf8_lossy(&raw).into_owned();
    Ok(total)
}

fn dispatch_sse_frame(client: &ApiClient, frame: SseFrame, tx: &Sender<BackendEvent>) {
    match frame.event.as_str() {
        "snapshot" => {
            if let Ok(record) = serde_json::from_str::<ReviewRecord>(&frame.data) {
                let _ = tx.send(BackendEvent::SseSnapshot(Box::new(record)));
            }
        }
        "progress" => {
            if let Ok(ev) = serde_json::from_str::<ProgressEventPayload>(&frame.data) {
                let _ = tx.send(BackendEvent::SseProgress(ev));
            }
        }
        "completed" => {
            if let Ok(record) = serde_json::from_str::<ReviewRecord>(&frame.data) {
                let reviews = client.list_reviews().ok();
                let _ = tx.send(BackendEvent::SseCompleted {
                    review: Box::new(record),
                    reviews,
                });
            }
        }
        "finding_status" => {
            if let Ok(ev) = serde_json::from_str::<FindingStatusEventPayload>(&frame.data) {
                let _ = tx.send(BackendEvent::SseFindingStatus(Box::new(ev)));
            }
        }
        "chat" => {
            if let Ok(ev) = serde_json::from_str::<ChatEventPayload>(&frame.data) {
                let _ = tx.send(BackendEvent::SseChat(ev));
            }
        }
        "error" => {
            if let Ok(ev) = serde_json::from_str::<ReviewErrorEventPayload>(&frame.data) {
                let _ = tx.send(BackendEvent::SseReviewError(ev));
            }
        }
        _ => {}
    }
}

fn parse_ureq_json<T: DeserializeOwned>(
    result: Result<ureq::Response, ureq::Error>,
) -> Result<T, String> {
    match result {
        Ok(resp) => {
            let body = read_bounded_body(resp)?;
            serde_json::from_str::<T>(&body)
                .map_err(|e| format!("Invalid JSON response from backend: {e}"))
        }
        Err(ureq::Error::Status(code, resp)) => {
            let body = read_bounded_body(resp).unwrap_or_default();
            if let Ok(parsed) = serde_json::from_str::<ApiErrorBody>(&body) {
                Err(parsed.error)
            } else {
                Err(format!("Backend returned HTTP {code}"))
            }
        }
        Err(ureq::Error::Transport(err)) => Err(format!("Connection error: {err}")),
    }
}

fn read_bounded_body(resp: ureq::Response) -> Result<String, String> {
    let mut reader = resp.into_reader().take(MAX_RESPONSE_BYTES + 1);
    let mut buf = Vec::new();
    reader
        .read_to_end(&mut buf)
        .map_err(|e| format!("Failed reading backend response: {e}"))?;
    if buf.len() as u64 > MAX_RESPONSE_BYTES {
        return Err("Backend response exceeded 4 MB safety limit".to_string());
    }
    String::from_utf8(buf).map_err(|_| "Backend response was not valid UTF-8".to_string())
}
