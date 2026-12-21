use std::io::{ErrorKind, Read, Write};
use std::net::{SocketAddr, TcpListener, TcpStream};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use serde::Serialize;
use tauri::Manager;

pub const DEFAULT_BACKEND_PORT: u16 = 4800;
const PROBE_TIMEOUT: Duration = Duration::from_millis(250);
const MAX_HEALTH_RESPONSE_BYTES: usize = 4096;
const SHIPMENT_STARTUP_TIMEOUT: Duration = Duration::from_secs(10);
const DEV_STARTUP_TIMEOUT: Duration = Duration::from_secs(25);
const STARTUP_POLL_INTERVAL: Duration = Duration::from_millis(150);
const MAX_ANCESTOR_SEARCH_DEPTH: usize = 6;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum HealthProbe {
    Healthy,
    OccupiedByOther,
    Unreachable,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum BackendLaunchSpec {
    /// Portable `gleam export erlang-shipment` directory invoked via a bundled self-contained
    /// `erlang-runtime/` (zero host Erlang required) or system `erl` fallback (zero shell).
    ErlangShipment {
        shipment_dir: PathBuf,
        erlang_runtime_dir: Option<PathBuf>,
        repo_dir: PathBuf,
        port: u16,
    },
    /// Development checkout fallback invoked directly via `gleam run -- serve ...`.
    GleamDev {
        backend_dir: PathBuf,
        repo_dir: PathBuf,
        port: u16,
    },
}

impl BackendLaunchSpec {
    pub fn mode_label(&self) -> &'static str {
        match self {
            Self::ErlangShipment {
                erlang_runtime_dir: Some(_),
                ..
            } => "bundled_erlang_shipment",
            Self::ErlangShipment {
                erlang_runtime_dir: None,
                ..
            } => "erlang_shipment",
            Self::GleamDev { .. } => "gleam_dev",
        }
    }

    pub fn repo_dir(&self) -> &Path {
        match self {
            Self::ErlangShipment { repo_dir, .. } | Self::GleamDev { repo_dir, .. } => repo_dir,
        }
    }

    pub fn startup_timeout(&self) -> Duration {
        match self {
            Self::ErlangShipment { .. } => SHIPMENT_STARTUP_TIMEOUT,
            Self::GleamDev { .. } => DEV_STARTUP_TIMEOUT,
        }
    }

    /// Builds a direct argv-only `Command` with zero shell invocation and null stdio.
    pub fn build_command(&self) -> Result<Command, String> {
        let mut cmd = match self {
            Self::ErlangShipment {
                shipment_dir,
                erlang_runtime_dir,
                repo_dir,
                port,
            } => {
                let ebin_dirs = collect_shipment_ebin_dirs(shipment_dir)?;
                let mut c = match erlang_runtime_dir {
                    Some(runtime_dir) => build_bundled_erl_command(runtime_dir)?,
                    None => Command::new("erl"),
                };
                c.arg("-pa");
                for dir in ebin_dirs {
                    c.arg(dir);
                }
                c.arg("-eval")
                    .arg("buenzli@@main:run(buenzli)")
                    .arg("-noinput")
                    .arg("-noshell")
                    .arg("-extra")
                    .arg("serve")
                    .arg("--repo")
                    .arg(repo_dir)
                    .arg("--port")
                    .arg(port.to_string());
                c
            }
            Self::GleamDev {
                backend_dir,
                repo_dir,
                port,
            } => {
                let mut c = Command::new("gleam");
                c.current_dir(backend_dir)
                    .arg("run")
                    .arg("--")
                    .arg("serve")
                    .arg("--repo")
                    .arg(repo_dir)
                    .arg("--port")
                    .arg(port.to_string());
                c
            }
        };

        cmd.stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null());

        #[cfg(unix)]
        {
            use std::os::unix::process::CommandExt;
            // Place backend in its own process group so shutdown terminates grandchild BEAM/CLI processes too.
            cmd.process_group(0);
        }

        #[cfg(windows)]
        {
            use std::os::windows::process::CommandExt;
            const CREATE_NO_WINDOW: u32 = 0x0800_0000;
            cmd.creation_flags(CREATE_NO_WINDOW);
        }

        Ok(cmd)
    }
}

#[derive(Debug, Clone, Serialize)]
pub struct BackendStatus {
    pub api_url: String,
    pub port: u16,
    pub reachable: bool,
    pub managed_running: bool,
    pub starting: bool,
    pub auto_start: bool,
    pub launch_mode: Option<String>,
    pub repo_dir: Option<String>,
    pub last_error: Option<String>,
}

struct BackendState {
    port: u16,
    child: Option<Child>,
    starting: bool,
    stop_epoch: u64,
    launch_mode: Option<String>,
    repo_dir: Option<PathBuf>,
    last_error: Option<String>,
}

struct BackendInner {
    configured_port: u16,
    port_pinned: bool,
    auto_start: bool,
    repo_override: Option<PathBuf>,
    state: Mutex<BackendState>,
}

#[derive(Clone)]
pub struct BackendManager {
    inner: Arc<BackendInner>,
}

struct StartingResetGuard<'a> {
    state: &'a Mutex<BackendState>,
    active: bool,
}

impl StartingResetGuard<'_> {
    fn disarm(&mut self) {
        self.active = false;
    }
}

impl Drop for StartingResetGuard<'_> {
    fn drop(&mut self) {
        if self.active {
            let mut guard = self.state.lock().unwrap_or_else(|e| e.into_inner());
            guard.starting = false;
        }
    }
}

impl BackendManager {
    pub fn from_env() -> Self {
        let raw_port = std::env::var("BUENZLI_BACKEND_PORT").ok();
        let (port, port_pinned) = parse_port_config(raw_port.as_deref());
        let auto_start = parse_bool_flag(std::env::var("BUENZLI_AUTO_START").ok().as_deref(), true);
        let repo_override = std::env::var("BUENZLI_REPO_DIR")
            .ok()
            .map(|v| v.trim().to_string())
            .filter(|v| !v.is_empty())
            .map(PathBuf::from);
        Self::new_with_options(port, port_pinned, auto_start, repo_override)
    }

    pub fn new(port: u16, repo_override: Option<PathBuf>) -> Self {
        Self::new_with_options(port, false, true, repo_override)
    }

    pub fn new_with_options(
        port: u16,
        port_pinned: bool,
        auto_start: bool,
        repo_override: Option<PathBuf>,
    ) -> Self {
        Self {
            inner: Arc::new(BackendInner {
                configured_port: port,
                port_pinned,
                auto_start,
                repo_override,
                state: Mutex::new(BackendState {
                    port,
                    child: None,
                    starting: false,
                    stop_epoch: 0,
                    launch_mode: None,
                    repo_dir: None,
                    last_error: None,
                }),
            }),
        }
    }

    pub fn auto_start_enabled(&self) -> bool {
        self.inner.auto_start
    }

    fn current_port(&self) -> u16 {
        self.inner
            .state
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .port
    }

    pub fn status(&self) -> BackendStatus {
        let probed_port = self.current_port();
        let reachable = probe_backend_health(probed_port, PROBE_TIMEOUT) == HealthProbe::Healthy;
        self.status_with_reachable(probed_port, reachable)
    }

    fn status_with_reachable(&self, probed_port: u16, reachable: bool) -> BackendStatus {
        let mut guard = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
        let managed_running = poll_managed_child(&mut guard, self.inner.configured_port);
        let port = guard.port;
        BackendStatus {
            api_url: api_url_for_port(port),
            port,
            reachable: reachable && port == probed_port,
            managed_running,
            starting: guard.starting,
            auto_start: self.inner.auto_start,
            launch_mode: guard.launch_mode.clone(),
            repo_dir: guard
                .repo_dir
                .as_ref()
                .map(|p| p.to_string_lossy().into_owned()),
            last_error: guard.last_error.clone(),
        }
    }

    /// Ensures a genuine local loopback `buenzli` Gleam backend is healthy, spawning a managed
    /// child when none is answering `/api/health` (automatically falling back to a free loopback
    /// port if the default port is occupied by another service such as WSL/Docker port relays).
    pub fn ensure_started(&self) -> Result<BackendStatus, String> {
        let exe_dir = std::env::current_exe()
            .ok()
            .and_then(|p| p.parent().map(Path::to_path_buf));
        let cwd = std::env::current_dir().ok();
        self.ensure_started_with_paths(exe_dir.as_deref(), cwd.as_deref())
    }

    fn ensure_started_with_paths(
        &self,
        exe_dir: Option<&Path>,
        cwd: Option<&Path>,
    ) -> Result<BackendStatus, String> {
        let (already_in_progress, epoch, preferred_port) = {
            let mut guard = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
            let running = poll_managed_child(&mut guard, self.inner.configured_port);
            let epoch = guard.stop_epoch;
            let port = guard.port;
            if running || guard.starting {
                (true, epoch, port)
            } else {
                guard.starting = true;
                guard.last_error = None;
                (false, epoch, port)
            }
        };

        if already_in_progress {
            let ready_port = self.wait_until_ready(DEV_STARTUP_TIMEOUT, epoch)?;
            return Ok(self.status_with_reachable(ready_port, true));
        }

        let mut reset_guard = StartingResetGuard {
            state: &self.inner.state,
            active: true,
        };

        let probe = probe_backend_health(preferred_port, PROBE_TIMEOUT);
        if probe == HealthProbe::Healthy {
            let mut guard = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
            guard.starting = false;
            guard.last_error = None;
            reset_guard.disarm();
            drop(guard);
            return Ok(self.status_with_reachable(preferred_port, true));
        }

        let launch_port = pick_available_port(
            preferred_port,
            self.inner.port_pinned,
            probe == HealthProbe::OccupiedByOther,
        )
        .inspect_err(|err| {
            let mut guard = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
            guard.last_error = Some(err.clone());
        })?;

        let spec = discover_launch_spec(
            exe_dir,
            cwd,
            self.inner.repo_override.as_deref(),
            launch_port,
        )
        .ok_or_else(|| {
            let msg = "No local backend-shipment or buenzli backend/gleam.toml found. Start the server manually with `make serve`.".to_string();
            let mut guard = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
            guard.last_error = Some(msg.clone());
            msg
        })?;

        if !spec.repo_dir().is_dir() {
            let msg = format!(
                "Repository path does not exist or is not a directory: {}",
                spec.repo_dir().display()
            );
            let mut guard = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
            guard.last_error = Some(msg.clone());
            return Err(msg);
        }

        let mut cmd = spec.build_command().inspect_err(|err| {
            let mut guard = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
            guard.last_error = Some(err.clone());
        })?;

        {
            let guard = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
            if guard.stop_epoch != epoch {
                return Err("Backend startup cancelled during shutdown.".to_string());
            }
        }

        let mut child = cmd.spawn().map_err(|err| {
            let msg = format!(
                "Failed to spawn local Gleam backend ({}): {err}",
                spec.mode_label()
            );
            let mut guard = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
            guard.last_error = Some(msg.clone());
            msg
        })?;

        {
            let mut guard = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
            if guard.stop_epoch != epoch {
                drop(guard);
                terminate_child_tree(&mut child);
                return Err("Backend startup cancelled during shutdown.".to_string());
            }
            guard.port = launch_port;
            guard.child = Some(child);
            guard.starting = false;
            reset_guard.disarm();
            guard.launch_mode = Some(spec.mode_label().to_string());
            guard.repo_dir = Some(spec.repo_dir().to_path_buf());
            guard.last_error = None;
        }

        let ready_port = match self.wait_until_ready(spec.startup_timeout(), epoch) {
            Ok(port) => port,
            Err(err) => {
                let mut guard = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
                guard.last_error = Some(err.clone());
                return Err(err);
            }
        };

        Ok(self.status_with_reachable(ready_port, true))
    }

    /// Stops ONLY the child process tree spawned by this desktop shell without performing
    /// any blocking TCP probe (safe for `RunEvent::Exit` and `Drop`).
    pub fn stop_managed_child(&self) {
        let mut child_to_stop = {
            let mut guard = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
            guard.stop_epoch = guard.stop_epoch.saturating_add(1);
            guard.port = self.inner.configured_port;
            guard.child.take()
        };
        if let Some(ref mut child) = child_to_stop {
            terminate_child_tree(child);
        }
    }

    fn wait_until_ready(&self, timeout: Duration, epoch: u64) -> Result<u16, String> {
        let deadline = Instant::now() + timeout;
        let mut last_probed_port = self.current_port();
        while Instant::now() < deadline {
            let (probe_port, should_probe) = {
                let mut guard = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
                if guard.stop_epoch != epoch {
                    return Err("Backend startup cancelled during shutdown.".to_string());
                }
                let running = poll_managed_child(&mut guard, self.inner.configured_port);
                if !running && !guard.starting {
                    let last_error = guard.last_error.clone();
                    let port = guard.port;
                    drop(guard);
                    if last_error.is_none()
                        && probe_backend_health(port, PROBE_TIMEOUT) == HealthProbe::Healthy
                    {
                        return Ok(port);
                    }
                    return Err(last_error.unwrap_or_else(|| {
                        "Local backend exited before listening on 127.0.0.1. Ensure Erlang/Gleam is installed or run `make serve`."
                            .to_string()
                    }));
                }
                (guard.port, running)
            };
            last_probed_port = probe_port;
            if should_probe
                && probe_backend_health(probe_port, PROBE_TIMEOUT) == HealthProbe::Healthy
            {
                return Ok(probe_port);
            }
            std::thread::sleep(STARTUP_POLL_INTERVAL);
        }
        Err(format!(
            "Timed out waiting for local backend on 127.0.0.1:{last_probed_port}"
        ))
    }
}

impl Drop for BackendInner {
    fn drop(&mut self) {
        let mut guard = self.state.lock().unwrap_or_else(|e| e.into_inner());
        guard.stop_epoch = guard.stop_epoch.saturating_add(1);
        if let Some(ref mut child) = guard.child.take() {
            terminate_child_tree(child);
        }
    }
}

fn terminate_child_tree(child: &mut Child) {
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        const CREATE_NO_WINDOW: u32 = 0x0800_0000;
        let pid = child.id().to_string();
        let _ = Command::new("taskkill")
            .args(["/T", "/F", "/PID", &pid])
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .creation_flags(CREATE_NO_WINDOW)
            .status();
    }

    #[cfg(unix)]
    {
        let pgid = format!("-{}", child.id());
        let _ = Command::new("kill")
            .args(["-TERM", "--", &pgid])
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status();
        std::thread::sleep(Duration::from_millis(50));
        let _ = Command::new("kill")
            .args(["-KILL", "--", &pgid])
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status();
    }

    let _ = child.kill();
    let _ = child.wait();
}

fn poll_managed_child(state: &mut BackendState, configured_port: u16) -> bool {
    let Some(child) = state.child.as_mut() else {
        return false;
    };
    match child.try_wait() {
        Ok(None) => true,
        Ok(Some(_)) | Err(_) => {
            state.child = None;
            state.port = configured_port;
            false
        }
    }
}

pub fn parse_port_config(raw: Option<&str>) -> (u16, bool) {
    match raw
        .and_then(|v| v.trim().parse::<u16>().ok())
        .filter(|&p| p >= 1)
    {
        Some(port) => (port, true),
        None => (DEFAULT_BACKEND_PORT, false),
    }
}

pub fn parse_port(raw: Option<&str>) -> u16 {
    parse_port_config(raw).0
}

pub fn parse_bool_flag(raw: Option<&str>, default: bool) -> bool {
    let Some(val) = raw else {
        return default;
    };
    match val.trim().to_ascii_lowercase().as_str() {
        "1" | "true" | "yes" | "on" => true,
        "0" | "false" | "no" | "off" => false,
        _ => default,
    }
}

pub fn api_url_for_port(port: u16) -> String {
    format!("http://127.0.0.1:{port}")
}

fn is_valid_health_response(resp: &str) -> bool {
    let Some((headers, body)) = resp.split_once("\r\n\r\n") else {
        return false;
    };
    let status_line = headers.lines().next().unwrap_or("");
    let status_ok = status_line.starts_with("HTTP/1.1 200 ")
        || status_line.starts_with("HTTP/1.0 200 ")
        || status_line == "HTTP/1.1 200"
        || status_line == "HTTP/1.0 200";
    if !status_ok {
        return false;
    }
    let Ok(val) = serde_json::from_str::<serde_json::Value>(body.trim()) else {
        return false;
    };
    val.get("status").and_then(|v| v.as_str()) == Some("ok")
        && val.get("repo").and_then(|v| v.as_str()).is_some()
}

/// Probes `GET http://127.0.0.1:<port>/api/health` with a strict total wall-clock deadline.
/// Returns `Healthy` only for a genuine `buenzli` backend, `OccupiedByOther` if another local
/// service/relay (including `0.0.0.0:<port>` listeners) accepted the connection, or `Unreachable`.
pub fn probe_backend_health(port: u16, timeout: Duration) -> HealthProbe {
    let addr = SocketAddr::from(([127, 0, 0, 1], port));
    let Ok(mut stream) = TcpStream::connect_timeout(&addr, timeout) else {
        return HealthProbe::Unreachable;
    };
    let deadline = Instant::now() + timeout;
    let _ = stream.set_write_timeout(Some(timeout));
    // Use HTTP/1.0 so mist closes the connection immediately after writing /api/health.
    let req =
        format!("GET /api/health HTTP/1.0\r\nHost: 127.0.0.1:{port}\r\nConnection: close\r\n\r\n");
    if stream.write_all(req.as_bytes()).is_err() {
        return HealthProbe::OccupiedByOther;
    }
    let mut buf = [0u8; MAX_HEALTH_RESPONSE_BYTES];
    let mut total = 0usize;
    while total < buf.len() {
        let remaining = deadline.saturating_duration_since(Instant::now());
        if remaining.is_zero() {
            break;
        }
        let _ = stream.set_read_timeout(Some(remaining));
        match stream.read(&mut buf[total..]) {
            Ok(0) => break,
            Ok(n) => {
                total += n;
                if is_valid_health_response(&String::from_utf8_lossy(&buf[..total])) {
                    return HealthProbe::Healthy;
                }
            }
            Err(err) if err.kind() == ErrorKind::Interrupted => continue,
            Err(_) => break,
        }
    }
    if total > 0 && is_valid_health_response(&String::from_utf8_lossy(&buf[..total])) {
        HealthProbe::Healthy
    } else {
        HealthProbe::OccupiedByOther
    }
}

/// Returns `preferred` if bindable on `127.0.0.1` and not already occupied; otherwise allocates
/// a free OS loopback port unless the user explicitly pinned `BUENZLI_BACKEND_PORT`.
pub fn pick_available_port(
    preferred: u16,
    pinned: bool,
    occupied_by_other: bool,
) -> Result<u16, String> {
    if !occupied_by_other
        && preferred >= 1
        && TcpListener::bind(SocketAddr::from(([127, 0, 0, 1], preferred))).is_ok()
    {
        return Ok(preferred);
    }
    if pinned {
        return Err(format!(
            "Port 127.0.0.1:{preferred} is already occupied by another process. Unset BUENZLI_BACKEND_PORT for automatic port selection or pick another port."
        ));
    }
    let listener = TcpListener::bind(SocketAddr::from(([127, 0, 0, 1], 0)))
        .map_err(|err| format!("Failed to allocate a free loopback port: {err}"))?;
    listener
        .local_addr()
        .map(|addr| addr.port())
        .map_err(|err| format!("Failed to inspect allocated loopback port: {err}"))
}

pub fn collect_shipment_ebin_dirs(shipment_dir: &Path) -> Result<Vec<PathBuf>, String> {
    let entries = std::fs::read_dir(shipment_dir).map_err(|err| {
        format!(
            "Failed to read backend shipment directory {}: {err}",
            shipment_dir.display()
        )
    })?;
    let mut ebins = Vec::new();
    for entry in entries.flatten() {
        let ebin = entry.path().join("ebin");
        if ebin.is_dir() {
            ebins.push(ebin);
        }
    }
    ebins.sort();
    if ebins.is_empty() {
        return Err(format!(
            "No Erlang ebin directories found under {}",
            shipment_dir.display()
        ));
    }
    Ok(ebins)
}

fn parse_erts_version(path: &Path) -> Vec<u32> {
    path.file_name()
        .and_then(|n| n.to_str())
        .and_then(|n| n.strip_prefix("erts-"))
        .map(|v| {
            v.split('.')
                .map(|part| part.parse::<u32>().unwrap_or(0))
                .collect()
        })
        .unwrap_or_default()
}

pub fn find_erts_dir(runtime_dir: &Path) -> Option<PathBuf> {
    let entries = std::fs::read_dir(runtime_dir).ok()?;
    let mut candidates: Vec<PathBuf> = entries
        .flatten()
        .map(|e| e.path())
        .filter(|p| {
            p.is_dir()
                && p.file_name()
                    .and_then(|n| n.to_str())
                    .map(|n| n.starts_with("erts-"))
                    .unwrap_or(false)
                && bundled_erl_executable(p).is_file()
        })
        .collect();
    candidates.sort_by(|a, b| {
        parse_erts_version(a)
            .cmp(&parse_erts_version(b))
            .then_with(|| a.cmp(b))
    });
    candidates.pop()
}

fn bundled_erl_executable(erts_dir: &Path) -> PathBuf {
    #[cfg(windows)]
    {
        erts_dir.join("bin").join("erl.exe")
    }
    #[cfg(not(windows))]
    {
        erts_dir.join("bin").join("erlexec")
    }
}

fn build_bundled_erl_command(runtime_dir: &Path) -> Result<Command, String> {
    let erts_dir = find_erts_dir(runtime_dir).ok_or_else(|| {
        format!(
            "Bundled Erlang runtime under {} is missing erts-*/bin executable",
            runtime_dir.display()
        )
    })?;
    let exe = bundled_erl_executable(&erts_dir);
    let mut cmd = Command::new(&exe);
    // Isolate bundled ERTS from any host Erlang/RabbitMQ environment variables.
    cmd.env_remove("ERL_FLAGS")
        .env_remove("ERL_AFLAGS")
        .env_remove("ERL_ZFLAGS")
        .env_remove("ERL_LIBS");
    #[cfg(windows)]
    {
        cmd.env_remove("ROOTDIR")
            .env_remove("BINDIR")
            .env_remove("ERLEXEC_DIR");
    }
    #[cfg(not(windows))]
    {
        cmd.env("ROOTDIR", runtime_dir)
            .env("BINDIR", erts_dir.join("bin"))
            .env("EMU", "beam")
            .env("PROGNAME", "erl");
    }
    Ok(cmd)
}

fn find_bundled_erlang_runtime(parent_dir: &Path) -> Option<PathBuf> {
    let runtime = parent_dir.join("erlang-runtime");
    if find_erts_dir(&runtime).is_some() {
        Some(runtime)
    } else {
        None
    }
}

fn is_buenzli_gleam_toml(path: &Path) -> bool {
    let Ok(raw) = std::fs::read_to_string(path) else {
        return false;
    };
    raw.lines().any(|line| {
        let trimmed = line.trim();
        trimmed == "name = \"buenzli\"" || trimmed == "name=\"buenzli\""
    })
}

/// Discovers a bundled `backend-shipment` next to `exe_dir` or (for development builds)
/// `buenzli`'s own `backend/gleam.toml` in an ancestor of `exe_dir`.
///
/// SECURITY: Never searches `cwd` for executable code; `cwd` is used strictly as the
/// fallback target repository (`--repo`) path.
pub fn discover_launch_spec(
    exe_dir: Option<&Path>,
    cwd: Option<&Path>,
    repo_override: Option<&Path>,
    port: u16,
) -> Option<BackendLaunchSpec> {
    let dir = exe_dir?;

    let shipment_candidates = [
        dir.join("backend-shipment"),
        dir.join("resources").join("backend-shipment"),
        dir.join("..").join("Resources").join("backend-shipment"),
    ];
    for shipment in shipment_candidates {
        if shipment.join("buenzli").join("ebin").is_dir() {
            let erlang_runtime_dir = shipment.parent().and_then(find_bundled_erlang_runtime);
            let repo_dir = repo_override
                .map(Path::to_path_buf)
                .or_else(|| cwd.map(Path::to_path_buf))
                .unwrap_or_else(|| PathBuf::from("."));
            return Some(BackendLaunchSpec::ErlangShipment {
                shipment_dir: shipment,
                erlang_runtime_dir,
                repo_dir,
                port,
            });
        }
    }

    // Walk ancestors of the trusted executable location only (never untrusted `cwd`).
    let mut cursor = Some(dir);
    for _ in 0..=MAX_ANCESTOR_SEARCH_DEPTH {
        let Some(ancestor) = cursor else { break };
        let backend_dir = ancestor.join("backend");
        let gleam_toml = backend_dir.join("gleam.toml");
        if gleam_toml.is_file() && is_buenzli_gleam_toml(&gleam_toml) {
            let repo_dir = repo_override
                .map(Path::to_path_buf)
                .or_else(|| cwd.map(Path::to_path_buf))
                .unwrap_or_else(|| ancestor.to_path_buf());
            return Some(BackendLaunchSpec::GleamDev {
                backend_dir,
                repo_dir,
                port,
            });
        }
        cursor = ancestor.parent();
    }

    None
}

#[tauri::command]
fn app_info() -> &'static str {
    "buenzli"
}

#[tauri::command]
async fn backend_status(state: tauri::State<'_, BackendManager>) -> Result<BackendStatus, String> {
    let mgr = state.inner().clone();
    tauri::async_runtime::spawn_blocking(move || mgr.status())
        .await
        .map_err(|err| format!("Failed to check backend status: {err}"))
}

#[tauri::command]
async fn ensure_backend(state: tauri::State<'_, BackendManager>) -> Result<BackendStatus, String> {
    let mgr = state.inner().clone();
    tauri::async_runtime::spawn_blocking(move || mgr.ensure_started())
        .await
        .map_err(|err| format!("Backend launcher task failed: {err}"))?
}

#[cfg_attr(mobile, tauri::mobile_entry_point)]
pub fn run() {
    let manager = BackendManager::from_env();
    let auto_start = manager.auto_start_enabled();
    let startup_manager = manager.clone();

    let app_res = tauri::Builder::default()
        .manage(manager)
        .setup(move |_app| {
            if auto_start {
                std::thread::spawn(move || {
                    let _ = startup_manager.ensure_started();
                });
            }
            Ok(())
        })
        .invoke_handler(tauri::generate_handler![
            app_info,
            backend_status,
            ensure_backend
        ])
        .build(tauri::generate_context!());

    let app = match app_res {
        Ok(app) => app,
        Err(err) => {
            eprintln!("buenzli-desktop: failed to initialize Tauri application: {err}");
            std::process::exit(1);
        }
    };

    app.run(|app_handle, event| {
        if let tauri::RunEvent::Exit = event {
            app_handle.state::<BackendManager>().stop_managed_child();
        }
    });
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::net::TcpListener;

    fn unique_temp_dir(label: &str) -> PathBuf {
        let dir =
            std::env::temp_dir().join(format!("buenzli-tauri-test-{}-{label}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn app_info_returns_buenzli() {
        assert_eq!(app_info(), "buenzli");
    }

    #[test]
    fn parses_ports_and_bool_flags_safely() {
        assert_eq!(parse_port_config(None), (DEFAULT_BACKEND_PORT, false));
        assert_eq!(parse_port_config(Some("")), (DEFAULT_BACKEND_PORT, false));
        assert_eq!(parse_port_config(Some("0")), (DEFAULT_BACKEND_PORT, false));
        assert_eq!(
            parse_port_config(Some("99999")),
            (DEFAULT_BACKEND_PORT, false)
        );
        assert_eq!(parse_port_config(Some("4950")), (4950, true));
        assert_eq!(parse_port(Some("4950")), 4950);
        assert_eq!(api_url_for_port(4950), "http://127.0.0.1:4950");

        assert!(parse_bool_flag(None, true));
        assert!(!parse_bool_flag(Some("false"), true));
        assert!(!parse_bool_flag(Some("0"), true));
        assert!(parse_bool_flag(Some("1"), false));
        assert!(parse_bool_flag(Some("YES"), false));
        assert!(parse_bool_flag(Some("invalid"), true));
    }

    #[test]
    fn discovers_bundled_shipments_and_trusted_dev_exe_ancestors() {
        let base = unique_temp_dir("discover");

        // 1. Bundled erlang-shipment next to exe (and resources/ & ../Resources/)
        let exe_dir = base.join("bin");
        let ship_ebin = exe_dir
            .join("backend-shipment")
            .join("buenzli")
            .join("ebin");
        std::fs::create_dir_all(&ship_ebin).unwrap();
        let repo = base.join("my-repo");
        let override_repo = base.join("override-repo");
        std::fs::create_dir_all(&repo).unwrap();
        std::fs::create_dir_all(&override_repo).unwrap();

        let spec =
            discover_launch_spec(Some(&exe_dir), Some(&repo), Some(&override_repo), 4800).unwrap();
        assert_eq!(
            spec,
            BackendLaunchSpec::ErlangShipment {
                shipment_dir: exe_dir.join("backend-shipment"),
                erlang_runtime_dir: None,
                repo_dir: override_repo.clone(),
                port: 4800,
            }
        );
        let cmd = spec.build_command().unwrap();
        assert_eq!(cmd.get_program(), "erl");
        let args: Vec<String> = cmd
            .get_args()
            .map(|a| a.to_string_lossy().into_owned())
            .collect();
        assert!(args.contains(&"-pa".to_string()));
        assert!(args.contains(&"-noinput".to_string()));
        assert!(args.contains(&"-noshell".to_string()));
        assert!(args.contains(&"serve".to_string()));
        assert!(args.contains(&"4800".to_string()));

        // 1b. Incomplete empty erlang-runtime falls back cleanly to system `erl`
        let runtime_dir = exe_dir.join("erlang-runtime");
        std::fs::create_dir_all(&runtime_dir).unwrap();
        let fallback_spec =
            discover_launch_spec(Some(&exe_dir), Some(&repo), Some(&override_repo), 4800).unwrap();
        assert_eq!(fallback_spec.mode_label(), "erlang_shipment");

        // 1c. Bundled self-contained erlang-runtime (numeric ERTS version sort: 15.10 > 15.9)
        let erts_old = runtime_dir.join("erts-15.9");
        let erts_new = runtime_dir.join("erts-15.10");
        std::fs::create_dir_all(erts_old.join("bin")).unwrap();
        std::fs::create_dir_all(erts_new.join("bin")).unwrap();
        std::fs::write(bundled_erl_executable(&erts_old), b"").unwrap();
        std::fs::write(bundled_erl_executable(&erts_new), b"").unwrap();
        let bundled_spec =
            discover_launch_spec(Some(&exe_dir), Some(&repo), Some(&override_repo), 4800).unwrap();
        assert_eq!(bundled_spec.mode_label(), "bundled_erlang_shipment");
        let bundled_cmd = bundled_spec.build_command().unwrap();
        assert_eq!(
            bundled_cmd.get_program(),
            bundled_erl_executable(&erts_new).as_os_str()
        );
        let envs: Vec<(String, Option<String>)> = bundled_cmd
            .get_envs()
            .map(|(k, v)| {
                (
                    k.to_string_lossy().into_owned(),
                    v.map(|val| val.to_string_lossy().into_owned()),
                )
            })
            .collect();
        assert!(envs.contains(&("ERL_FLAGS".to_string(), None)));
        assert!(envs.contains(&("ERL_LIBS".to_string(), None)));
        #[cfg(not(windows))]
        {
            assert!(envs.contains(&(
                "ROOTDIR".to_string(),
                Some(runtime_dir.to_string_lossy().into_owned())
            )));
            assert!(envs.contains(&(
                "BINDIR".to_string(),
                Some(erts_new.join("bin").to_string_lossy().into_owned())
            )));
            assert!(envs.contains(&("EMU".to_string(), Some("beam".to_string()))));
            assert!(envs.contains(&("PROGNAME".to_string(), Some("erl".to_string()))));
        }
        #[cfg(windows)]
        {
            assert!(envs.contains(&("ROOTDIR".to_string(), None)));
            assert!(envs.contains(&("BINDIR".to_string(), None)));
            assert!(envs.contains(&("ERLEXEC_DIR".to_string(), None)));
        }

        // 2. macOS ../Resources/backend-shipment + ../Resources/erlang-runtime
        let mac_exe = base.join("App.app").join("Contents").join("MacOS");
        let mac_resources = base.join("App.app").join("Contents").join("Resources");
        let mac_ship = mac_resources.join("backend-shipment");
        let mac_erts = mac_resources.join("erlang-runtime").join("erts-15.2");
        std::fs::create_dir_all(&mac_exe).unwrap();
        std::fs::create_dir_all(mac_ship.join("buenzli").join("ebin")).unwrap();
        std::fs::create_dir_all(mac_erts.join("bin")).unwrap();
        std::fs::write(bundled_erl_executable(&mac_erts), b"").unwrap();
        let mac_spec = discover_launch_spec(Some(&mac_exe), Some(&repo), None, 4800).unwrap();
        assert_eq!(mac_spec.mode_label(), "bundled_erlang_shipment");

        // 3. Trusted exe_dir nested inside buenzli checkout (5 levels deep like target/debug)
        let ws = base.join("workspace");
        let dev_exe = ws
            .join("apps")
            .join("desktop")
            .join("src-tauri")
            .join("target")
            .join("debug");
        std::fs::create_dir_all(ws.join("backend")).unwrap();
        std::fs::create_dir_all(&dev_exe).unwrap();
        std::fs::write(
            ws.join("backend").join("gleam.toml"),
            "name = \"buenzli\"\n",
        )
        .unwrap();

        let dev_spec = discover_launch_spec(Some(&dev_exe), Some(&repo), None, 4801).unwrap();
        assert_eq!(
            dev_spec,
            BackendLaunchSpec::GleamDev {
                backend_dir: ws.join("backend"),
                repo_dir: repo.clone(),
                port: 4801,
            }
        );
        let dev_cmd = dev_spec.build_command().unwrap();
        assert_eq!(dev_cmd.get_program(), "gleam");

        let _ = std::fs::remove_dir_all(&base);
    }

    #[test]
    fn never_discovers_executable_backend_from_untrusted_cwd_or_foreign_gleam_toml() {
        let base = unique_temp_dir("untrusted-cwd");
        let isolated_exe = base.join("installed-bin");
        std::fs::create_dir_all(&isolated_exe).unwrap();

        // Untrusted repo in cwd with both backend/gleam.toml and backend/build/erlang-shipment
        let hostile_cwd = base.join("untrusted-repo");
        std::fs::create_dir_all(
            hostile_cwd
                .join("backend")
                .join("build")
                .join("erlang-shipment")
                .join("buenzli")
                .join("ebin"),
        )
        .unwrap();
        std::fs::write(
            hostile_cwd.join("backend").join("gleam.toml"),
            "name = \"buenzli\"\n",
        )
        .unwrap();

        assert_eq!(
            discover_launch_spec(Some(&isolated_exe), Some(&hostile_cwd), None, 4800),
            None
        );

        // Foreign gleam.toml under exe ancestor is also rejected
        let foreign_root = base.join("other-project");
        let foreign_exe = foreign_root.join("bin");
        std::fs::create_dir_all(foreign_root.join("backend")).unwrap();
        std::fs::create_dir_all(&foreign_exe).unwrap();
        std::fs::write(
            foreign_root.join("backend").join("gleam.toml"),
            "name = \"not_buenzli\"\n",
        )
        .unwrap();
        assert_eq!(
            discover_launch_spec(Some(&foreign_exe), Some(&hostile_cwd), None, 4800),
            None
        );

        let _ = std::fs::remove_dir_all(&base);
    }

    #[test]
    fn collect_shipment_ebin_dirs_rejects_missing_or_empty_dirs() {
        let base = unique_temp_dir("ebin-errors");
        assert!(collect_shipment_ebin_dirs(&base.join("does-not-exist")).is_err());
        assert!(collect_shipment_ebin_dirs(&base).is_err());
        let _ = std::fs::remove_dir_all(&base);
    }

    #[test]
    fn probes_genuine_buenzli_health_and_falls_back_when_port_is_occupied() {
        // 1. Dummy TCP listener closing immediately (like wslrelay.exe) -> OccupiedByOther
        let dummy = TcpListener::bind("127.0.0.1:0").unwrap();
        let dummy_port = dummy.local_addr().unwrap().port();
        let dummy_stop = Arc::new(std::sync::atomic::AtomicBool::new(false));
        let dummy_stop_bg = dummy_stop.clone();
        let dummy_handle = std::thread::spawn(move || {
            let _ = dummy.set_nonblocking(true);
            while !dummy_stop_bg.load(std::sync::atomic::Ordering::Relaxed) {
                if let Ok((stream, _)) = dummy.accept() {
                    drop(stream);
                }
                std::thread::sleep(Duration::from_millis(10));
            }
        });

        assert_eq!(
            probe_backend_health(dummy_port, Duration::from_millis(250)),
            HealthProbe::OccupiedByOther
        );
        let fallback_port = pick_available_port(dummy_port, false, true).unwrap();
        assert_ne!(fallback_port, dummy_port);
        assert_ne!(pick_available_port(0, false, false).unwrap(), 0);
        assert!(pick_available_port(dummy_port, true, true).is_err());

        // Pinned manager fails with clear error & preserves configured port
        let pinned_mgr = BackendManager::new_with_options(dummy_port, true, true, None);
        let pinned_err = pinned_mgr
            .ensure_started_with_paths(None, None)
            .unwrap_err();
        assert!(pinned_err.contains("already occupied"));
        assert_eq!(pinned_mgr.current_port(), dummy_port);

        // Unpinned manager whose spawn fails MUST NOT remain stuck on an ephemeral fallback port
        let empty = unique_temp_dir("no-backend-occupied");
        let unpinned_mgr = BackendManager::new(dummy_port, None);
        assert!(unpinned_mgr
            .ensure_started_with_paths(Some(&empty), Some(&empty))
            .is_err());
        assert_eq!(unpinned_mgr.current_port(), dummy_port);

        dummy_stop.store(true, std::sync::atomic::Ordering::Relaxed);
        let _ = dummy_handle.join();

        // 2. Foreign HTTP 200 responder (non-buenzli JSON) -> OccupiedByOther
        let foreign = TcpListener::bind("127.0.0.1:0").unwrap();
        let foreign_port = foreign.local_addr().unwrap().port();
        let foreign_stop = Arc::new(std::sync::atomic::AtomicBool::new(false));
        let foreign_stop_bg = foreign_stop.clone();
        let foreign_handle = std::thread::spawn(move || {
            let _ = foreign.set_nonblocking(true);
            while !foreign_stop_bg.load(std::sync::atomic::Ordering::Relaxed) {
                if let Ok((mut stream, _)) = foreign.accept() {
                    let _ = stream.set_nonblocking(false);
                    let _ = stream.set_read_timeout(Some(Duration::from_millis(200)));
                    let mut req_buf = [0u8; 256];
                    let _ = stream.read(&mut req_buf);
                    let body = "{\"ok\":true,\"service\":\"other\"}";
                    let resp = format!(
                        "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                        body.len(),
                        body
                    );
                    let _ = stream.write_all(resp.as_bytes());
                }
                std::thread::sleep(Duration::from_millis(10));
            }
        });
        assert_eq!(
            probe_backend_health(foreign_port, Duration::from_millis(250)),
            HealthProbe::OccupiedByOther
        );
        foreign_stop.store(true, std::sync::atomic::Ordering::Relaxed);
        let _ = foreign_handle.join();

        // 3. Genuine /api/health 200 responder (even if server keeps socket open!) returns fast & Healthy
        let health_listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let health_port = health_listener.local_addr().unwrap().port();
        let health_stop = Arc::new(std::sync::atomic::AtomicBool::new(false));
        let health_stop_bg = health_stop.clone();
        let health_handle = std::thread::spawn(move || {
            let _ = health_listener.set_nonblocking(true);
            let mut held_streams: Vec<TcpStream> = Vec::new();
            while !health_stop_bg.load(std::sync::atomic::Ordering::Relaxed) {
                if let Ok((mut stream, _)) = health_listener.accept() {
                    let _ = stream.set_nonblocking(false);
                    let _ = stream.set_read_timeout(Some(Duration::from_millis(200)));
                    let mut req_buf = [0u8; 256];
                    let _ = stream.read(&mut req_buf);
                    let body = "{\"status\":\"ok\",\"version\":\"0.1.0\",\"repo\":\"buenzli\"}";
                    let resp = format!(
                        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n{}",
                        body.len(),
                        body
                    );
                    let _ = stream.write_all(resp.as_bytes());
                    let _ = stream.flush();
                    // Keep socket open without blocking the accept loop to verify fast JSON completion
                    held_streams.push(stream);
                }
                std::thread::sleep(Duration::from_millis(10));
            }
            drop(held_streams);
        });

        let probe_start = Instant::now();
        assert_eq!(
            probe_backend_health(health_port, Duration::from_secs(2)),
            HealthProbe::Healthy
        );
        assert!(
            probe_start.elapsed() < Duration::from_millis(500),
            "keep-alive health probe should return immediately, took {:?}",
            probe_start.elapsed()
        );
        let mgr = BackendManager::new(health_port, None);
        let status = mgr.ensure_started().unwrap();
        assert!(status.reachable);
        assert!(!status.managed_running);
        assert_eq!(status.port, health_port);

        // Concurrent waiter succeeds when another starter discovers an external healthy backend
        {
            let mut guard = mgr.inner.state.lock().unwrap();
            guard.starting = true;
            guard.last_error = None;
        }
        let mgr_bg = mgr.clone();
        let clear_handle = std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(80));
            let mut guard = mgr_bg.inner.state.lock().unwrap();
            guard.starting = false;
        });
        let waiter_status = mgr.ensure_started().unwrap();
        clear_handle.join().unwrap();
        assert!(waiter_status.reachable);
        assert_eq!(waiter_status.port, health_port);

        mgr.stop_managed_child();
        assert_eq!(
            probe_backend_health(health_port, Duration::from_millis(300)),
            HealthProbe::Healthy
        );

        health_stop.store(true, std::sync::atomic::Ordering::Relaxed);
        let _ = health_handle.join();

        // 4. Error paths: missing repo dir records clear last_error cleanly
        let unused_port = {
            let tmp = TcpListener::bind("127.0.0.1:0").unwrap();
            tmp.local_addr().unwrap().port()
        };
        let mgr_err = BackendManager::new(unused_port, Some(empty.join("nonexistent")));
        let ship_ebin = empty.join("backend-shipment").join("buenzli").join("ebin");
        std::fs::create_dir_all(&ship_ebin).unwrap();
        let err = mgr_err
            .ensure_started_with_paths(Some(&empty), Some(&empty))
            .unwrap_err();
        assert!(err.contains("does not exist"));

        let _ = std::fs::remove_dir_all(&empty);
    }

    #[test]
    fn concurrent_waiter_waits_for_starting_flag_and_propagates_error() {
        let unused_port = {
            let tmp = TcpListener::bind("127.0.0.1:0").unwrap();
            tmp.local_addr().unwrap().port()
        };
        let mgr = BackendManager::new(unused_port, None);
        {
            let mut guard = mgr.inner.state.lock().unwrap();
            guard.starting = true;
        }
        let mgr_bg = mgr.clone();
        let handle = std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(200));
            let mut guard = mgr_bg.inner.state.lock().unwrap();
            guard.last_error = Some("simulated spawn failure".to_string());
            guard.starting = false;
        });

        let err = mgr.ensure_started_with_paths(None, None).unwrap_err();
        handle.join().unwrap();
        assert_eq!(err, "simulated spawn failure");
    }

    #[test]
    fn wait_until_ready_fails_fast_when_spawned_child_exits_early() {
        let unused_port = {
            let tmp = TcpListener::bind("127.0.0.1:0").unwrap();
            tmp.local_addr().unwrap().port()
        };
        let mgr = BackendManager::new(unused_port, None);

        #[cfg(windows)]
        let child = Command::new("cmd")
            .args(["/C", "exit", "1"])
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .unwrap();
        #[cfg(unix)]
        let child = Command::new("false")
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .unwrap();

        let epoch = {
            let mut guard = mgr.inner.state.lock().unwrap();
            guard.child = Some(child);
            guard.starting = false;
            guard.stop_epoch
        };

        let started = Instant::now();
        let err = mgr
            .wait_until_ready(Duration::from_secs(5), epoch)
            .unwrap_err();
        assert!(
            started.elapsed() < Duration::from_secs(2),
            "expected fast exit detection, took {:?}",
            started.elapsed()
        );
        assert!(err.contains("exited before listening"));
    }
}
