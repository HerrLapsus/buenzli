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
    HealthResponse, PostMergeReport, ProgressEventPayload, ReviewErrorEventPayload, ReviewRecord,
    ReviewSummary, ReviewsListResponse, StartReviewPayload, StatusUpdateResponse,
};

pub const DEFAULT_API_BASE: &str = "http://127.0.0.1:4800";

const MAX_RESPONSE_BYTES: u64 = 4 * 1024 * 1024;
pub const MAX_SSE_EVENT_BYTES: usize = 4 * 1024 * 1024;
const MAX_SSE_DISCARD_BYTES: usize = 16 * 1024 * 1024;

// RFC 3986 unreserved characters (excluding `.` handled explicitly to prevent dot-segment traversal).
const PATH_SEGMENT_ENCODE_SET: &AsciiSet = &NON_ALPHANUMERIC
    .remove(b'-')
    .remove(b'_')
    .remove(b'.')
    .remove(b'~');

#[derive(Debug)]
pub enum BackendEvent {
    Connected {
        seq: u64,
        health: HealthResponse,
        config: Box<ConfigResponse>,
        reviews: Vec<ReviewSummary>,
        initial_review: Option<Box<ReviewRecord>>,
    },
    ConnectionFailed {
        seq: u64,
        message: String,
    },
    ReviewLoaded {
        seq: u64,
        review: Box<ReviewRecord>,
    },
    LoadReviewFailed {
        seq: u64,
        message: String,
    },
    ReviewStarted {
        seq: u64,
        review: Box<ReviewRecord>,
        reviews: Option<Vec<ReviewSummary>>,
    },
    StartReviewFailed {
        seq: u64,
        message: String,
    },
    StatusUpdated {
        review_id: String,
        response: Box<StatusUpdateResponse>,
    },
    StatusUpdateFailed {
        message: String,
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
    SseConnected {
        stream_id: u64,
        connected: bool,
    },
    SseSnapshot {
        stream_id: u64,
        review: Box<ReviewRecord>,
    },
    SseProgress {
        stream_id: u64,
        payload: ProgressEventPayload,
    },
    SseCompleted {
        stream_id: u64,
        review: Box<ReviewRecord>,
        reviews: Option<Vec<ReviewSummary>>,
    },
    SseFindingStatus {
        stream_id: u64,
        payload: Box<FindingStatusEventPayload>,
    },
    SseChat {
        stream_id: u64,
        payload: ChatEventPayload,
    },
    SseReviewError {
        stream_id: u64,
        payload: ReviewErrorEventPayload,
    },
    PostMergeChecked {
        report: Box<PostMergeReport>,
    },
    PostMergeFailed {
        message: String,
    },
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
        // Short read timeout so cancelled SSE threads exit cleanly within <=500ms.
        let sse_agent = ureq::AgentBuilder::new()
            .timeout_connect(Duration::from_secs(3))
            .timeout_read(Duration::from_millis(500))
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

    pub fn check_post_merge(&self, target: &str) -> Result<PostMergeReport, String> {
        let path = format!("/api/post-merge/{}", encode_path_segment(target.trim()));
        self.get_json(&path)
    }

    pub fn spawn_sse_stream(
        &self,
        review_id: String,
        stream_id: u64,
        tx: Sender<BackendEvent>,
    ) -> Arc<AtomicBool> {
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
                        if !stop_flag.load(Ordering::Relaxed) {
                            let _ = tx.send(BackendEvent::SseConnected {
                                stream_id,
                                connected: true,
                            });
                        }
                        let mut reader = BufReader::new(resp.into_reader());
                        stream_sse_frames(&mut reader, &stop_flag, |frame| {
                            if !stop_flag.load(Ordering::Relaxed) {
                                dispatch_sse_frame(&client, stream_id, frame, &tx);
                            }
                        });
                        if !stop_flag.load(Ordering::Relaxed) {
                            let _ = tx.send(BackendEvent::SseConnected {
                                stream_id,
                                connected: false,
                            });
                        }
                    }
                    Err(ureq::Error::Status(404, _)) => {
                        // Permanent review-not-found (e.g. evicted or backend restarted); stop retrying.
                        if !stop_flag.load(Ordering::Relaxed) {
                            let _ = tx.send(BackendEvent::SseConnected {
                                stream_id,
                                connected: false,
                            });
                        }
                        break;
                    }
                    Err(_) => {
                        if !stop_flag.load(Ordering::Relaxed) {
                            let _ = tx.send(BackendEvent::SseConnected {
                                stream_id,
                                connected: false,
                            });
                        }
                    }
                }
                if stop_flag.load(Ordering::Relaxed) {
                    break;
                }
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
    match segment {
        "." => "%2E".to_string(),
        ".." => "%2E%2E".to_string(),
        other => utf8_percent_encode(other, PATH_SEGMENT_ENCODE_SET).to_string(),
    }
}

/// Incrementally parses SSE frames from `reader` with persistent partial-line buffering across
/// read timeouts, strict 4 MB event caps, and clean discard of oversized lines/events.
pub fn stream_sse_frames<R: BufRead, F: FnMut(SseFrame)>(
    reader: &mut R,
    stop: &AtomicBool,
    mut on_frame: F,
) {
    let mut raw_line = Vec::<u8>::new();
    let mut line_oversized = false;
    let mut discarded_line_bytes: usize = 0;

    let mut event_name = String::from("message");
    let mut data_buf = String::new();
    let mut has_data = false;
    let mut event_oversized = false;

    while !stop.load(Ordering::Relaxed) {
        match reader.fill_buf() {
            Ok(&[]) => {
                // EOF: flush any complete buffered line or trailing frame
                if !raw_line.is_empty() {
                    process_sse_line(
                        &raw_line,
                        line_oversized,
                        &mut event_name,
                        &mut data_buf,
                        &mut has_data,
                        &mut event_oversized,
                    );
                    raw_line.clear();
                }
                if has_data && !event_oversized {
                    on_frame(SseFrame {
                        event: std::mem::take(&mut event_name),
                        data: std::mem::take(&mut data_buf),
                    });
                }
                break;
            }
            Ok(chunk) => {
                if let Some(pos) = chunk.iter().position(|&b| b == b'\n') {
                    let take = pos + 1;
                    if !line_oversized {
                        if raw_line.len().saturating_add(pos) <= MAX_SSE_EVENT_BYTES {
                            raw_line.extend_from_slice(&chunk[..pos]);
                        } else {
                            line_oversized = true;
                            raw_line.clear();
                        }
                    }
                    reader.consume(take);

                    // Strip optional trailing `\r`
                    if !line_oversized && raw_line.last() == Some(&b'\r') {
                        raw_line.pop();
                    }

                    if !line_oversized && raw_line.is_empty() {
                        if has_data && !event_oversized {
                            on_frame(SseFrame {
                                event: std::mem::replace(&mut event_name, "message".to_string()),
                                data: std::mem::take(&mut data_buf),
                            });
                        } else {
                            event_name.clear();
                            event_name.push_str("message");
                            data_buf.clear();
                        }
                        has_data = false;
                        event_oversized = false;
                    } else {
                        process_sse_line(
                            &raw_line,
                            line_oversized,
                            &mut event_name,
                            &mut data_buf,
                            &mut has_data,
                            &mut event_oversized,
                        );
                    }
                    raw_line.clear();
                    line_oversized = false;
                    discarded_line_bytes = 0;
                } else {
                    let len = chunk.len();
                    if !line_oversized {
                        if raw_line.len().saturating_add(len) <= MAX_SSE_EVENT_BYTES {
                            raw_line.extend_from_slice(chunk);
                        } else {
                            line_oversized = true;
                            raw_line.clear();
                            discarded_line_bytes = discarded_line_bytes.saturating_add(len);
                        }
                    } else {
                        discarded_line_bytes = discarded_line_bytes.saturating_add(len);
                    }
                    reader.consume(len);
                    if discarded_line_bytes > MAX_SSE_DISCARD_BYTES {
                        // Malformed newline-less stream exceeding safety bound; disconnect cleanly.
                        break;
                    }
                }
            }
            Err(err)
                if err.kind() == std::io::ErrorKind::TimedOut
                    || err.kind() == std::io::ErrorKind::WouldBlock
                    || err.kind() == std::io::ErrorKind::Interrupted =>
            {
                // Preserve `raw_line` across timeouts/EINTR and re-check `stop` flag.
                continue;
            }
            Err(_) => break,
        }
    }
}

fn process_sse_line(
    raw_line: &[u8],
    line_oversized: bool,
    event_name: &mut String,
    data_buf: &mut String,
    has_data: &mut bool,
    event_oversized: &mut bool,
) {
    if line_oversized {
        *event_oversized = true;
        data_buf.clear();
        return;
    }
    if raw_line.starts_with(b":") || *event_oversized {
        return;
    }
    let line = String::from_utf8_lossy(raw_line);
    if let Some(rest) = line.strip_prefix("event:") {
        let trimmed = rest.trim();
        if !trimmed.is_empty() && trimmed.len() <= 128 {
            event_name.clear();
            event_name.push_str(trimmed);
        }
    } else if let Some(rest) = line.strip_prefix("data:") {
        let value = rest.strip_prefix(' ').unwrap_or(rest);
        let extra = value.len() + usize::from(*has_data);
        if data_buf.len().saturating_add(extra) > MAX_SSE_EVENT_BYTES {
            *event_oversized = true;
            data_buf.clear();
            return;
        }
        if *has_data {
            data_buf.push('\n');
        }
        data_buf.push_str(value);
        *has_data = true;
    }
}

fn dispatch_sse_frame(
    client: &ApiClient,
    stream_id: u64,
    frame: SseFrame,
    tx: &Sender<BackendEvent>,
) {
    match frame.event.as_str() {
        "snapshot" => {
            if let Ok(record) = serde_json::from_str::<ReviewRecord>(&frame.data) {
                let _ = tx.send(BackendEvent::SseSnapshot {
                    stream_id,
                    review: Box::new(record),
                });
            }
        }
        "progress" => {
            if let Ok(payload) = serde_json::from_str::<ProgressEventPayload>(&frame.data) {
                let _ = tx.send(BackendEvent::SseProgress { stream_id, payload });
            }
        }
        "completed" => {
            if let Ok(record) = serde_json::from_str::<ReviewRecord>(&frame.data) {
                let reviews = client.list_reviews().ok();
                let _ = tx.send(BackendEvent::SseCompleted {
                    stream_id,
                    review: Box::new(record),
                    reviews,
                });
            }
        }
        "finding_status" => {
            if let Ok(payload) = serde_json::from_str::<FindingStatusEventPayload>(&frame.data) {
                let _ = tx.send(BackendEvent::SseFindingStatus {
                    stream_id,
                    payload: Box::new(payload),
                });
            }
        }
        "chat" => {
            if let Ok(payload) = serde_json::from_str::<ChatEventPayload>(&frame.data) {
                let _ = tx.send(BackendEvent::SseChat { stream_id, payload });
            }
        }
        "error" => {
            if let Ok(payload) = serde_json::from_str::<ReviewErrorEventPayload>(&frame.data) {
                let _ = tx.send(BackendEvent::SseReviewError { stream_id, payload });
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

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::{self, Cursor};

    struct ChunkedTimeoutReader {
        chunks: Vec<io::Result<Vec<u8>>>,
        idx: usize,
        pos: usize,
    }

    impl Read for ChunkedTimeoutReader {
        fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
            while self.idx < self.chunks.len() {
                match &self.chunks[self.idx] {
                    Err(err) => {
                        let kind = err.kind();
                        self.idx += 1;
                        return Err(io::Error::new(kind, "simulated transient error"));
                    }
                    Ok(bytes) => {
                        if self.pos >= bytes.len() {
                            self.idx += 1;
                            self.pos = 0;
                            continue;
                        }
                        let n = (bytes.len() - self.pos).min(buf.len());
                        buf[..n].copy_from_slice(&bytes[self.pos..self.pos + n]);
                        self.pos += n;
                        return Ok(n);
                    }
                }
            }
            Ok(0)
        }
    }

    #[test]
    fn streams_multiline_sse_and_preserves_partial_lines_across_timeouts() {
        let reader_inner = ChunkedTimeoutReader {
            chunks: vec![
                Ok(b": heartbeat comment\n".to_vec()),
                Ok(b"event: progress\ndata: {\"part".to_vec()),
                Err(io::Error::new(io::ErrorKind::TimedOut, "timeout")),
                Err(io::Error::new(io::ErrorKind::Interrupted, "eintr")),
                Ok(b"\":1}\ndata: line2\n\n".to_vec()),
                Ok(b"data: default-event\n\n".to_vec()),
            ],
            idx: 0,
            pos: 0,
        };
        let mut reader = BufReader::new(reader_inner);
        let stop = AtomicBool::new(false);
        let mut frames = Vec::new();
        stream_sse_frames(&mut reader, &stop, |f| frames.push(f));

        assert_eq!(frames.len(), 2);
        assert_eq!(frames[0].event, "progress");
        assert_eq!(frames[0].data, "{\"part\":1}\nline2");
        assert_eq!(frames[1].event, "message");
        assert_eq!(frames[1].data, "default-event");
    }

    #[test]
    fn discards_oversized_sse_event_without_dispatching_truncated_payload() {
        let huge = "a".repeat(MAX_SSE_EVENT_BYTES + 128);
        let stream = format!("event: snapshot\ndata: {huge}\n\nevent: progress\ndata: ok\n\n");
        let mut reader = BufReader::new(Cursor::new(stream.into_bytes()));
        let stop = AtomicBool::new(false);
        let mut frames = Vec::new();
        stream_sse_frames(&mut reader, &stop, |f| frames.push(f));

        assert_eq!(frames.len(), 1);
        assert_eq!(frames[0].event, "progress");
        assert_eq!(frames[0].data, "ok");
    }

    #[test]
    fn encodes_dot_segments_and_reserved_characters() {
        assert_eq!(encode_path_segment("."), "%2E");
        assert_eq!(encode_path_segment(".."), "%2E%2E");
        let encoded = encode_path_segment("src/auth.gleam:10:security:token-leak");
        assert!(encoded.contains("%2F"));
        assert!(encoded.contains("%3A"));
        assert!(!encoded.contains('/'));
    }
}
