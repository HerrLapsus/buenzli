mod api;
mod app;
mod models;
mod ui;

use std::io::{self, Write};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{self, Receiver, Sender};
use std::sync::Arc;
use std::thread;
use std::time::Duration;

use crossterm::cursor::Show;
use crossterm::event::{self, Event, KeyCode, KeyEvent, KeyEventKind, KeyModifiers};
use crossterm::execute;
use crossterm::terminal::{
    disable_raw_mode, enable_raw_mode, EnterAlternateScreen, LeaveAlternateScreen,
};
use ratatui::backend::CrosstermBackend;
use ratatui::Terminal;

use crate::api::{ApiClient, BackendEvent, DEFAULT_API_BASE};
use crate::app::{format_finding_for_agent, osc52_clipboard_sequence, App, InputMode, SseAction};

const APP_VERSION: &str = env!("CARGO_PKG_VERSION");

#[derive(Debug, PartialEq, Eq)]
enum CliAction {
    Run(String),
    Help,
    Version,
}

/// Owns the `ratatui::Terminal` and guarantees raw mode, alternate screen, and cursor visibility
/// are restored in the correct order on normal exit, initialization error, or panic.
struct TerminalGuard {
    terminal: Option<Terminal<CrosstermBackend<io::Stdout>>>,
    entered_alt_screen: bool,
}

impl TerminalGuard {
    fn enter() -> io::Result<Self> {
        enable_raw_mode()?;
        let mut guard = Self {
            terminal: None,
            entered_alt_screen: false,
        };
        let mut stdout = io::stdout();
        execute!(stdout, EnterAlternateScreen)?;
        guard.entered_alt_screen = true;
        let backend = CrosstermBackend::new(stdout);
        guard.terminal = Some(Terminal::new(backend)?);
        Ok(guard)
    }

    fn draw<F>(&mut self, f: F) -> io::Result<()>
    where
        F: FnOnce(&mut ratatui::Frame),
    {
        if let Some(terminal) = self.terminal.as_mut() {
            terminal.draw(f)?;
        }
        Ok(())
    }
}

impl Drop for TerminalGuard {
    fn drop(&mut self) {
        // Drop ratatui Terminal first so its cleanup writes happen before leaving alt screen.
        let _ = self.terminal.take();
        restore_terminal(self.entered_alt_screen);
    }
}

fn restore_terminal(leave_alt_screen: bool) {
    let mut stdout = io::stdout();
    if leave_alt_screen {
        let _ = execute!(stdout, Show, LeaveAlternateScreen);
    } else {
        let _ = execute!(stdout, Show);
    }
    let _ = stdout.flush();
    let _ = disable_raw_mode();
}

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let env_url = std::env::var("BUENZLI_API_URL").ok();
    match parse_args(&args, env_url.as_deref()) {
        Err(msg) => {
            eprintln!("buenzli-tui: {msg}");
            std::process::exit(1);
        }
        Ok(CliAction::Help) => {
            println!(
                "buenzli-tui {APP_VERSION} — Keyboard-first ratatui client for buenzli\n\n\
                 Usage:\n  buenzli-tui [--url http://127.0.0.1:4800]\n\n\
                 Options:\n  --url <url>    Loopback Gleam backend URL (default: {DEFAULT_API_BASE})\n  -h, --help     Show help\n  -V, --version  Show version"
            );
        }
        Ok(CliAction::Version) => {
            println!("buenzli-tui {APP_VERSION}");
        }
        Ok(CliAction::Run(url)) => {
            let client = match ApiClient::new(&url) {
                Ok(c) => c,
                Err(err) => {
                    eprintln!("buenzli-tui: {err}");
                    std::process::exit(1);
                }
            };
            if let Err(err) = run_tui(client) {
                eprintln!("buenzli-tui: {err}");
                std::process::exit(1);
            }
        }
    }
}

fn parse_args(args: &[String], env_url: Option<&str>) -> Result<CliAction, String> {
    let mut url = env_url
        .filter(|v| !v.trim().is_empty())
        .unwrap_or(DEFAULT_API_BASE)
        .to_string();
    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "-h" | "--help" => return Ok(CliAction::Help),
            "-V" | "--version" => return Ok(CliAction::Version),
            "--url" => {
                let Some(val) = args.get(i + 1) else {
                    return Err("Missing value for --url".to_string());
                };
                url = val.clone();
                i += 2;
            }
            other => return Err(format!("Unknown option: {other}")),
        }
    }
    Ok(CliAction::Run(url))
}

fn is_printable_char_key(modifiers: KeyModifiers, ch: char) -> bool {
    if ch.is_control() {
        return false;
    }
    let ctrl = modifiers.contains(KeyModifiers::CONTROL);
    let alt = modifiers.contains(KeyModifiers::ALT);
    // Allow plain/Shift characters and Windows AltGr (reported as CONTROL | ALT).
    (!ctrl && !alt) || (ctrl && alt)
}

fn run_tui(client: ApiClient) -> io::Result<()> {
    let default_hook = std::panic::take_hook();
    std::panic::set_hook(Box::new(move |info| {
        restore_terminal(true);
        default_hook(info);
    }));

    let mut terminal = TerminalGuard::enter()?;

    let mut app = App::new(client.base_url().to_string());
    let (tx, rx): (Sender<BackendEvent>, Receiver<BackendEvent>) = mpsc::channel();
    let mut active_sse_stop: Option<Arc<AtomicBool>> = None;

    let initial_seq = app.next_seq();
    spawn_connect(&client, initial_seq, tx.clone());
    let mut dirty = true;

    while !app.should_quit {
        while let Ok(ev) = rx.try_recv() {
            dirty = true;
            if let Some(action) = app.apply_event(ev) {
                if let Some(old_stop) = active_sse_stop.take() {
                    old_stop.store(true, Ordering::Relaxed);
                }
                match action {
                    SseAction::Subscribe(rev_id) => {
                        let stream_id = app.next_stream_id();
                        active_sse_stop =
                            Some(client.spawn_sse_stream(rev_id, stream_id, tx.clone()));
                    }
                    SseAction::Stop => {
                        let _ = app.next_stream_id();
                    }
                }
            }
        }

        if dirty {
            terminal.draw(|frame| ui::render(frame, &mut app))?;
            dirty = false;
        }

        if event::poll(Duration::from_millis(50))? {
            loop {
                match event::read()? {
                    Event::Key(key) if key.kind != KeyEventKind::Release => {
                        handle_key(key, &mut app, &client, &tx);
                        dirty = true;
                    }
                    Event::Resize(_, _) => {
                        dirty = true;
                    }
                    _ => {}
                }
                if app.should_quit || !event::poll(Duration::ZERO)? {
                    break;
                }
            }
        }
    }

    if let Some(stop) = active_sse_stop.take() {
        stop.store(true, Ordering::Relaxed);
    }

    Ok(())
}

fn handle_key(key: KeyEvent, app: &mut App, client: &ApiClient, tx: &Sender<BackendEvent>) {
    if key.modifiers.contains(KeyModifiers::CONTROL)
        && !key.modifiers.contains(KeyModifiers::ALT)
        && key.code == KeyCode::Char('c')
    {
        app.should_quit = true;
        return;
    }

    match app.input_mode {
        InputMode::Normal => handle_normal_key(key, app, client, tx),
        InputMode::ChatInput => handle_chat_key(key, app, client, tx),
        InputMode::Launcher => handle_launcher_key(key, app, client, tx),
        InputMode::PostMergeModal => handle_post_merge_key(key, app, client, tx),
    }
}

fn handle_normal_key(key: KeyEvent, app: &mut App, client: &ApiClient, tx: &Sender<BackendEvent>) {
    if key.modifiers.contains(KeyModifiers::CONTROL) || key.modifiers.contains(KeyModifiers::ALT) {
        return;
    }
    match key.code {
        KeyCode::Char('q') => app.should_quit = true,
        KeyCode::Char('j') | KeyCode::Down => app.select_next(),
        KeyCode::Char('k') | KeyCode::Up => app.select_prev(),
        KeyCode::Char('J') | KeyCode::PageDown => {
            app.detail_scroll = app.detail_scroll.saturating_add(4);
        }
        KeyCode::Char('K') | KeyCode::PageUp => {
            app.detail_scroll = app.detail_scroll.saturating_sub(4);
        }
        KeyCode::Char('f') => app.cycle_facet_filter(),
        KeyCode::Char('m') => app.cycle_model_filter(),
        KeyCode::Char('g') => app.cycle_agreement_filter(),
        KeyCode::Char('h') => app.toggle_hide_settled(),
        KeyCode::Char('n') => app.open_launcher(),
        KeyCode::Char('p') => {
            if app.health.is_some() {
                app.input_mode = InputMode::PostMergeModal;
                app.post_merge_error = None;
                app.post_merge_scroll = 0;
            } else {
                app.notice = Some("Backend not connected — press R to retry".to_string());
            }
        }
        KeyCode::Char('R') => {
            let seq = app.next_seq();
            app.notice = Some("Reconnecting to backend...".to_string());
            spawn_connect(client, seq, tx.clone());
        }
        KeyCode::Char('r') => {
            if let Some(next_id) = app.next_review_id_to_cycle() {
                let seq = app.next_seq();
                app.notice = Some(format!("Loading review {next_id}..."));
                spawn_load_review(client, next_id, seq, tx.clone());
            }
        }
        KeyCode::Char('a') => trigger_status(app, client, tx, "accepted"),
        KeyCode::Char('d') => trigger_status(app, client, tx, "dismissed"),
        KeyCode::Char('x') => trigger_status(app, client, tx, "fixed"),
        KeyCode::Char('o') => trigger_status(app, client, tx, "open"),
        KeyCode::Char('c') => {
            if let (Some(rev_id), Some(finding_id)) = (
                app.active_review_id().map(str::to_string),
                app.selected_finding().map(|f| f.id.clone()),
            ) {
                app.chat_target = Some((rev_id, finding_id));
                app.input_mode = InputMode::ChatInput;
                app.chat_input.clear();
                app.chat_runner_idx = 0;
            }
        }
        KeyCode::Char('y') => {
            if let (Some(rev), Some(finding)) = (&app.active_review, app.selected_finding()) {
                let text = format_finding_for_agent(finding, rev.snippets.get(&finding.id));
                let (seq, truncated) = osc52_clipboard_sequence(&text);
                let mut stdout = io::stdout();
                match stdout
                    .write_all(seq.as_bytes())
                    .and_then(|()| stdout.flush())
                {
                    Ok(()) if truncated => {
                        app.notice = Some(
                            "Copied truncated finding (~75 KB OSC 52 terminal limit)".to_string(),
                        );
                    }
                    Ok(()) => {
                        app.notice =
                            Some("Copied finding + diff hunk via OSC 52 clipboard".to_string());
                    }
                    Err(err) => {
                        app.notice = Some(format!("OSC 52 clipboard write failed: {err}"));
                    }
                }
            }
        }
        _ => {}
    }
}

fn handle_chat_key(key: KeyEvent, app: &mut App, client: &ApiClient, tx: &Sender<BackendEvent>) {
    match key.code {
        KeyCode::Esc => {
            app.input_mode = InputMode::Normal;
            app.chat_input.clear();
            app.chat_target = None;
        }
        KeyCode::Tab => {
            let count = app.chat_runner_options().len();
            if count > 0 {
                app.chat_runner_idx = (app.chat_runner_idx + 1) % count;
            }
        }
        KeyCode::Backspace => {
            app.chat_input.pop();
        }
        KeyCode::Enter => {
            let msg = app.chat_input.trim().to_string();
            if msg.is_empty() || app.chat_busy {
                return;
            }
            if let Some((rev_id, finding_id)) = app.chat_target.take() {
                let runner = app.selected_chat_runner_override();
                app.chat_busy = true;
                app.chat_input.clear();
                app.input_mode = InputMode::Normal;
                app.notice = Some("Asking runner about finding...".to_string());
                let c = client.clone();
                let tx_c = tx.clone();
                thread::spawn(move || {
                    match c.send_finding_chat(&rev_id, &finding_id, &msg, runner.as_deref()) {
                        Ok(response) => {
                            let _ = tx_c.send(BackendEvent::ChatCompleted {
                                review_id: rev_id,
                                finding_id,
                                response,
                            });
                        }
                        Err(message) => {
                            let _ = tx_c.send(BackendEvent::ChatFailed {
                                review_id: rev_id,
                                finding_id,
                                message,
                            });
                        }
                    }
                });
            }
        }
        KeyCode::Char(ch) if is_printable_char_key(key.modifiers, ch) => {
            app.chat_input.push(ch);
        }
        _ => {}
    }
}

fn handle_launcher_key(
    key: KeyEvent,
    app: &mut App,
    client: &ApiClient,
    tx: &Sender<BackendEvent>,
) {
    if key.code == KeyCode::Esc {
        app.input_mode = InputMode::Normal;
        app.launcher = None;
        return;
    }
    if app.launcher_busy {
        return;
    }
    let Some(launcher) = &mut app.launcher else {
        app.input_mode = InputMode::Normal;
        return;
    };

    match key.code {
        KeyCode::Tab | KeyCode::Down => {
            launcher.focused_field = (launcher.focused_field + 1) % 7;
        }
        KeyCode::BackTab | KeyCode::Up => {
            launcher.focused_field = (launcher.focused_field + 6) % 7;
        }
        KeyCode::Left => match launcher.focused_field {
            4 if !launcher.available_facets.is_empty() => {
                launcher.facet_cursor = (launcher.facet_cursor + launcher.available_facets.len()
                    - 1)
                    % launcher.available_facets.len();
            }
            5 if !launcher.available_runners.is_empty() => {
                launcher.runner_cursor =
                    (launcher.runner_cursor + launcher.available_runners.len() - 1)
                        % launcher.available_runners.len();
            }
            _ => {}
        },
        KeyCode::Right => match launcher.focused_field {
            4 if !launcher.available_facets.is_empty() => {
                launcher.facet_cursor =
                    (launcher.facet_cursor + 1) % launcher.available_facets.len();
            }
            5 if !launcher.available_runners.is_empty() => {
                launcher.runner_cursor =
                    (launcher.runner_cursor + 1) % launcher.available_runners.len();
            }
            _ => {}
        },
        KeyCode::Char(' ') => match launcher.focused_field {
            2 => launcher.committed_only = !launcher.committed_only,
            3 if !launcher.available_bars.is_empty() => {
                launcher.bar_index = (launcher.bar_index + 1) % launcher.available_bars.len();
            }
            4 => {
                if let Some(flag) = launcher.selected_facets.get_mut(launcher.facet_cursor) {
                    *flag = !*flag;
                }
            }
            5 => {
                if let Some(flag) = launcher.selected_runners.get_mut(launcher.runner_cursor) {
                    *flag = !*flag;
                }
            }
            6 => launcher.extra_hint.push(' '),
            _ => {}
        },
        KeyCode::Backspace => match launcher.focused_field {
            0 => {
                launcher.base_ref.pop();
            }
            1 => {
                launcher.pr_ref.pop();
            }
            6 => {
                launcher.extra_hint.pop();
            }
            _ => {}
        },
        KeyCode::Enter => {
            let settled = app.carried_settled_ids();
            let payload_res = app
                .launcher
                .as_ref()
                .map(|l| l.build_payload(settled))
                .unwrap_or_else(|| Err("Launcher state missing".to_string()));
            match payload_res {
                Err(msg) => {
                    app.notice = Some(msg);
                }
                Ok(payload) => {
                    let seq = app.next_seq();
                    app.launcher_busy = true;
                    app.notice = Some("Starting review...".to_string());
                    let c = client.clone();
                    let tx_c = tx.clone();
                    thread::spawn(move || match c.start_review(&payload) {
                        Ok(review) => {
                            let reviews = c.list_reviews().ok();
                            let _ = tx_c.send(BackendEvent::ReviewStarted {
                                seq,
                                review: Box::new(review),
                                reviews,
                            });
                        }
                        Err(message) => {
                            let _ = tx_c.send(BackendEvent::StartReviewFailed { seq, message });
                        }
                    });
                }
            }
        }
        KeyCode::Char(ch) if is_printable_char_key(key.modifiers, ch) => {
            match launcher.focused_field {
                0 => launcher.base_ref.push(ch),
                1 => launcher.pr_ref.push(ch),
                6 => launcher.extra_hint.push(ch),
                _ => {}
            }
        }
        _ => {}
    }
}

fn handle_post_merge_key(
    key: KeyEvent,
    app: &mut App,
    client: &ApiClient,
    tx: &Sender<BackendEvent>,
) {
    match key.code {
        KeyCode::Esc => {
            app.input_mode = InputMode::Normal;
        }
        KeyCode::Down => {
            app.post_merge_scroll = app.post_merge_scroll.saturating_add(1);
        }
        KeyCode::Up => {
            app.post_merge_scroll = app.post_merge_scroll.saturating_sub(1);
        }
        KeyCode::PageDown => {
            app.post_merge_scroll = app.post_merge_scroll.saturating_add(6);
        }
        KeyCode::PageUp => {
            app.post_merge_scroll = app.post_merge_scroll.saturating_sub(6);
        }
        KeyCode::Backspace => {
            if !app.post_merge_busy {
                app.post_merge_input.pop();
            }
        }
        KeyCode::Enter => {
            let target = app.post_merge_input.trim().to_string();
            if target.is_empty() || app.post_merge_busy {
                return;
            }
            app.post_merge_busy = true;
            app.post_merge_error = None;
            let c = client.clone();
            let tx_c = tx.clone();
            thread::spawn(move || match c.check_post_merge(&target) {
                Ok(report) => {
                    let _ = tx_c.send(BackendEvent::PostMergeChecked {
                        report: Box::new(report),
                    });
                }
                Err(message) => {
                    let _ = tx_c.send(BackendEvent::PostMergeFailed { message });
                }
            });
        }
        KeyCode::Char(ch) if is_printable_char_key(key.modifiers, ch) && !app.post_merge_busy => {
            app.post_merge_input.push(ch);
        }
        _ => {}
    }
}

fn trigger_status(app: &mut App, client: &ApiClient, tx: &Sender<BackendEvent>, status: &str) {
    if app.status_busy {
        return;
    }
    let Some(rev_id) = app.active_review_id().map(str::to_string) else {
        return;
    };
    let Some(finding_id) = app.selected_finding().map(|f| f.id.clone()) else {
        return;
    };
    app.status_busy = true;
    app.notice = Some(format!("Marking finding as {status}..."));
    let c = client.clone();
    let tx_c = tx.clone();
    let status_owned = status.to_string();
    thread::spawn(
        move || match c.update_finding_status(&rev_id, &finding_id, &status_owned) {
            Ok(response) => {
                let _ = tx_c.send(BackendEvent::StatusUpdated {
                    review_id: rev_id,
                    response: Box::new(response),
                });
            }
            Err(message) => {
                let _ = tx_c.send(BackendEvent::StatusUpdateFailed { message });
            }
        },
    );
}

fn spawn_connect(client: &ApiClient, seq: u64, tx: Sender<BackendEvent>) {
    let c = client.clone();
    thread::spawn(move || {
        let health = match c.health() {
            Ok(h) => h,
            Err(message) => {
                let _ = tx.send(BackendEvent::ConnectionFailed { seq, message });
                return;
            }
        };
        let config = match c.config() {
            Ok(cfg) => cfg,
            Err(message) => {
                let _ = tx.send(BackendEvent::ConnectionFailed { seq, message });
                return;
            }
        };
        let reviews = c.list_reviews().unwrap_or_default();
        let initial_review = reviews
            .first()
            .and_then(|r| c.get_review(&r.id).ok())
            .map(Box::new);
        let _ = tx.send(BackendEvent::Connected {
            seq,
            health,
            config: Box::new(config),
            reviews,
            initial_review,
        });
    });
}

fn spawn_load_review(client: &ApiClient, review_id: String, seq: u64, tx: Sender<BackendEvent>) {
    let c = client.clone();
    thread::spawn(move || match c.get_review(&review_id) {
        Ok(review) => {
            let _ = tx.send(BackendEvent::ReviewLoaded {
                seq,
                review: Box::new(review),
            });
        }
        Err(message) => {
            let _ = tx.send(BackendEvent::LoadReviewFailed { seq, message });
        }
    });
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_cli_args_and_env_fallback() {
        assert_eq!(
            parse_args(&[], None),
            Ok(CliAction::Run(DEFAULT_API_BASE.to_string()))
        );
        assert_eq!(
            parse_args(&[], Some("http://127.0.0.1:4900")),
            Ok(CliAction::Run("http://127.0.0.1:4900".to_string()))
        );
        assert_eq!(
            parse_args(
                &["--url".to_string(), "http://localhost:5000".to_string()],
                Some("http://127.0.0.1:4900")
            ),
            Ok(CliAction::Run("http://localhost:5000".to_string()))
        );
        assert_eq!(parse_args(&["-h".to_string()], None), Ok(CliAction::Help));
        assert_eq!(
            parse_args(&["--version".to_string()], None),
            Ok(CliAction::Version)
        );
        assert!(parse_args(&["--url".to_string()], None).is_err());
        assert!(parse_args(&["--bogus".to_string()], None).is_err());
    }

    #[test]
    fn printable_key_filter_allows_windows_altgr_and_rejects_ctrl_shortcuts() {
        assert!(is_printable_char_key(KeyModifiers::NONE, 'a'));
        assert!(is_printable_char_key(KeyModifiers::SHIFT, 'A'));
        // Windows AltGr (e.g. `~` for `HEAD~1`, `{`, `@`) arrives as CONTROL | ALT
        assert!(is_printable_char_key(
            KeyModifiers::CONTROL | KeyModifiers::ALT,
            '~'
        ));
        assert!(!is_printable_char_key(KeyModifiers::CONTROL, 'c'));
        assert!(!is_printable_char_key(KeyModifiers::ALT, 'x'));
        assert!(!is_printable_char_key(KeyModifiers::NONE, '\x1b'));
    }
}
