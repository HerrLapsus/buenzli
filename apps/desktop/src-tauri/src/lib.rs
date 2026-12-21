use std::net::{SocketAddr, TcpStream};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use serde::Serialize;
use tauri::Manager;

pub const DEFAULT_BACKEND_PORT: u16 = 4800;
const PROBE_TIMEOUT: Duration = Duration::from_millis(150);
const STARTUP_WAIT_TIMEOUT: Duration = Duration::from_secs(8);
const STARTUP_POLL_INTERVAL: Duration = Duration::from_millis(150);
const MAX_ANCESTOR_SEARCH_DEPTH: usize = 6;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum BackendLaunchSpec {
    /// Portable `gleam export erlang-shipment` directory invoked directly via `erl` (zero shell).
    ErlangShipment {
        shipment_dir: PathBuf,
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
            Self::ErlangShipment { .. } => "erlang_shipment",
            Self::GleamDev { .. } => "gleam_dev",
        }
    }

    pub fn repo_dir(&self) -> &Path {
        match self {
            Self::ErlangShipment { repo_dir, .. } | Self::GleamDev { repo_dir, .. } => repo_dir,
        }
    }

    /// Builds a direct argv-only `Command` with zero shell invocation and null stdio.
    pub fn build_command(&self) -> Result<Command, String> {
        let mut cmd = match self {
            Self::ErlangShipment {
                shipment_dir,
                repo_dir,
                port,
            } => {
                let ebin_dirs = collect_shipment_ebin_dirs(shipment_dir)?;
                let mut c = Command::new("erl");
                c.arg("-pa");
                for dir in ebin_dirs {
                    c.arg(dir);
                }
                c.arg("-eval")
                    .arg("buenzli@@main:run(buenzli)")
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
    pub launch_mode: Option<String>,
    pub repo_dir: Option<String>,
    pub last_error: Option<String>,
}

struct BackendState {
    child: Option<Child>,
    starting: bool,
    launch_mode: Option<String>,
    repo_dir: Option<PathBuf>,
    last_error: Option<String>,
}

struct BackendInner {
    port: u16,
    repo_override: Option<PathBuf>,
    state: Mutex<BackendState>,
}

#[derive(Clone)]
pub struct BackendManager {
    inner: Arc<BackendInner>,
}

struct StartingResetGuard<'a> {
    state: &'a Mutex<BackendState>,
}

impl Drop for StartingResetGuard<'_> {
    fn drop(&mut self) {
        let mut guard = self.state.lock().unwrap_or_else(|e| e.into_inner());
        guard.starting = false;
    }
}

impl BackendManager {
    pub fn from_env() -> Self {
        let port = parse_port(std::env::var("BUENZLI_BACKEND_PORT").ok().as_deref());
        let repo_override = std::env::var("BUENZLI_REPO_DIR")
            .ok()
            .map(|v| v.trim().to_string())
            .filter(|v| !v.is_empty())
            .map(PathBuf::from);
        Self::new(port, repo_override)
    }

    pub fn new(port: u16, repo_override: Option<PathBuf>) -> Self {
        Self {
            inner: Arc::new(BackendInner {
                port,
                repo_override,
                state: Mutex::new(BackendState {
                    child: None,
                    starting: false,
                    launch_mode: None,
                    repo_dir: None,
                    last_error: None,
                }),
            }),
        }
    }

    pub fn status(&self) -> BackendStatus {
        let reachable = is_loopback_port_open(self.inner.port, PROBE_TIMEOUT);
        let mut guard = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
        let managed_running = poll_managed_child(&mut guard);
        BackendStatus {
            api_url: api_url_for_port(self.inner.port),
            port: self.inner.port,
            reachable,
            managed_running,
            launch_mode: guard.launch_mode.clone(),
            repo_dir: guard
                .repo_dir
                .as_ref()
                .map(|p| p.to_string_lossy().into_owned()),
            last_error: guard.last_error.clone(),
        }
    }

    /// Ensures a local loopback Gleam backend is reachable, spawning a managed child only when
    /// no server is already listening on `127.0.0.1:<port>`.
    pub fn ensure_started(&self) -> Result<BackendStatus, String> {
        if is_loopback_port_open(self.inner.port, PROBE_TIMEOUT) {
            let mut guard = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
            guard.last_error = None;
            drop(guard);
            return Ok(self.status());
        }

        let already_in_progress = {
            let mut guard = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
            let running = poll_managed_child(&mut guard);
            if running || guard.starting {
                true
            } else {
                guard.starting = true;
                guard.last_error = None;
                false
            }
        };

        if already_in_progress {
            let _ = self.wait_until_ready(STARTUP_WAIT_TIMEOUT);
            return Ok(self.status());
        }

        let _reset_guard = StartingResetGuard {
            state: &self.inner.state,
        };

        let exe_dir = std::env::current_exe()
            .ok()
            .and_then(|p| p.parent().map(Path::to_path_buf));
        let cwd = std::env::current_dir().ok();
        let spec = discover_launch_spec(
            exe_dir.as_deref(),
            cwd.as_deref(),
            self.inner.repo_override.as_deref(),
            self.inner.port,
        )
        .ok_or_else(|| {
            let msg = "No local backend-shipment or backend/gleam.toml found. Start the server manually with `make serve`.".to_string();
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

        let child = cmd.spawn().map_err(|err| {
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
            guard.child = Some(child);
            guard.launch_mode = Some(spec.mode_label().to_string());
            guard.repo_dir = Some(spec.repo_dir().to_path_buf());
            guard.last_error = None;
        }

        if let Err(err) = self.wait_until_ready(STARTUP_WAIT_TIMEOUT) {
            let mut guard = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
            guard.last_error = Some(err.clone());
            return Err(err);
        }

        Ok(self.status())
    }

    /// Stops ONLY the child process spawned by this desktop shell; never touches external servers.
    pub fn stop(&self) -> BackendStatus {
        let mut child_to_stop = {
            let mut guard = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
            guard.child.take()
        };
        if let Some(ref mut child) = child_to_stop {
            let _ = child.kill();
            let _ = child.wait();
        }
        self.status()
    }

    fn wait_until_ready(&self, timeout: Duration) -> Result<(), String> {
        let deadline = Instant::now() + timeout;
        while Instant::now() < deadline {
            if is_loopback_port_open(self.inner.port, PROBE_TIMEOUT) {
                return Ok(());
            }
            {
                let mut guard = self.inner.state.lock().unwrap_or_else(|e| e.into_inner());
                if !poll_managed_child(&mut guard) && guard.child.is_none() {
                    return Err(
                        "Local backend exited before listening on 127.0.0.1. Ensure Erlang/Gleam is installed or run `make serve`."
                            .to_string(),
                    );
                }
            }
            std::thread::sleep(STARTUP_POLL_INTERVAL);
        }
        Err(format!(
            "Timed out waiting for local backend on 127.0.0.1:{}",
            self.inner.port
        ))
    }
}

impl Drop for BackendInner {
    fn drop(&mut self) {
        let mut guard = self.state.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(ref mut child) = guard.child.take() {
            let _ = child.kill();
            let _ = child.wait();
        }
    }
}

fn poll_managed_child(state: &mut BackendState) -> bool {
    let Some(child) = state.child.as_mut() else {
        return false;
    };
    match child.try_wait() {
        Ok(None) => true,
        Ok(Some(_)) | Err(_) => {
            state.child = None;
            false
        }
    }
}

pub fn parse_port(raw: Option<&str>) -> u16 {
    raw.and_then(|v| v.trim().parse::<u16>().ok())
        .filter(|&p| p >= 1)
        .unwrap_or(DEFAULT_BACKEND_PORT)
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

pub fn is_loopback_port_open(port: u16, timeout: Duration) -> bool {
    let addr = SocketAddr::from(([127, 0, 0, 1], port));
    TcpStream::connect_timeout(&addr, timeout).is_ok()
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

/// Discovers a bundled `backend-shipment` or a workspace `backend/gleam.toml`.
pub fn discover_launch_spec(
    exe_dir: Option<&Path>,
    cwd: Option<&Path>,
    repo_override: Option<&Path>,
    port: u16,
) -> Option<BackendLaunchSpec> {
    if let Some(dir) = exe_dir {
        let candidates = [
            dir.join("backend-shipment"),
            dir.join("resources").join("backend-shipment"),
            dir.join("..").join("Resources").join("backend-shipment"),
        ];
        for shipment in candidates {
            if shipment.join("buenzli").join("ebin").is_dir() {
                let repo_dir = repo_override
                    .map(Path::to_path_buf)
                    .or_else(|| cwd.map(Path::to_path_buf))
                    .unwrap_or_else(|| PathBuf::from("."));
                return Some(BackendLaunchSpec::ErlangShipment {
                    shipment_dir: shipment,
                    repo_dir,
                    port,
                });
            }
        }
    }

    if let Some(start) = cwd {
        let mut cursor = Some(start);
        for _ in 0..=MAX_ANCESTOR_SEARCH_DEPTH {
            let Some(dir) = cursor else { break };
            let backend_dir = dir.join("backend");
            if backend_dir.join("gleam.toml").is_file() {
                let repo_dir = repo_override
                    .map(Path::to_path_buf)
                    .unwrap_or_else(|| dir.to_path_buf());
                return Some(BackendLaunchSpec::GleamDev {
                    backend_dir,
                    repo_dir,
                    port,
                });
            }
            let dev_shipment = backend_dir.join("build").join("erlang-shipment");
            if dev_shipment.join("buenzli").join("ebin").is_dir() {
                let repo_dir = repo_override
                    .map(Path::to_path_buf)
                    .unwrap_or_else(|| dir.to_path_buf());
                return Some(BackendLaunchSpec::ErlangShipment {
                    shipment_dir: dev_shipment,
                    repo_dir,
                    port,
                });
            }
            cursor = dir.parent();
        }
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

#[tauri::command]
async fn stop_backend(state: tauri::State<'_, BackendManager>) -> Result<BackendStatus, String> {
    let mgr = state.inner().clone();
    tauri::async_runtime::spawn_blocking(move || mgr.stop())
        .await
        .map_err(|err| format!("Failed to stop backend: {err}"))
}

#[cfg_attr(mobile, tauri::mobile_entry_point)]
pub fn run() {
    let manager = BackendManager::from_env();
    let auto_start = parse_bool_flag(std::env::var("BUENZLI_AUTO_START").ok().as_deref(), true);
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
            ensure_backend,
            stop_backend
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
            let _ = app_handle.state::<BackendManager>().stop();
        }
    });
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::net::TcpListener;

    #[test]
    fn app_info_returns_buenzli() {
        assert_eq!(app_info(), "buenzli");
    }

    #[test]
    fn parses_ports_and_bool_flags_safely() {
        assert_eq!(parse_port(None), DEFAULT_BACKEND_PORT);
        assert_eq!(parse_port(Some("")), DEFAULT_BACKEND_PORT);
        assert_eq!(parse_port(Some("0")), DEFAULT_BACKEND_PORT);
        assert_eq!(parse_port(Some("99999")), DEFAULT_BACKEND_PORT);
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
    fn discovers_bundled_shipment_and_workspace_gleam_dev() {
        let base = std::env::temp_dir().join(format!("buenzli-tauri-test-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&base);

        // 1. Bundled erlang-shipment next to exe
        let exe_dir = base.join("bin");
        let ship_ebin = exe_dir
            .join("backend-shipment")
            .join("buenzli")
            .join("ebin");
        std::fs::create_dir_all(&ship_ebin).unwrap();
        let repo = base.join("my-repo");
        std::fs::create_dir_all(&repo).unwrap();

        let spec = discover_launch_spec(Some(&exe_dir), Some(&repo), None, 4800).unwrap();
        assert_eq!(
            spec,
            BackendLaunchSpec::ErlangShipment {
                shipment_dir: exe_dir.join("backend-shipment"),
                repo_dir: repo.clone(),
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
        assert!(args.contains(&"-noshell".to_string()));
        assert!(args.contains(&"serve".to_string()));
        assert!(args.contains(&"4800".to_string()));

        // 2. Workspace backend/gleam.toml fallback
        let ws = base.join("workspace");
        let nested = ws.join("apps").join("desktop");
        std::fs::create_dir_all(ws.join("backend")).unwrap();
        std::fs::create_dir_all(&nested).unwrap();
        std::fs::write(
            ws.join("backend").join("gleam.toml"),
            "name = \"buenzli\"\n",
        )
        .unwrap();

        let dev_spec = discover_launch_spec(None, Some(&nested), None, 4801).unwrap();
        assert_eq!(
            dev_spec,
            BackendLaunchSpec::GleamDev {
                backend_dir: ws.join("backend"),
                repo_dir: ws.clone(),
                port: 4801,
            }
        );
        let dev_cmd = dev_spec.build_command().unwrap();
        assert_eq!(dev_cmd.get_program(), "gleam");

        let _ = std::fs::remove_dir_all(&base);
    }

    #[test]
    fn detects_loopback_listener_without_spawning_duplicate() {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        assert!(is_loopback_port_open(port, Duration::from_millis(200)));

        let mgr = BackendManager::new(port, None);
        let status = mgr.ensure_started().unwrap();
        assert!(status.reachable);
        assert!(!status.managed_running);
        assert_eq!(status.port, port);
        drop(listener);
    }
}
