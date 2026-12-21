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

use crossterm::event::{self, Event, KeyCode, KeyEvent, KeyEventKind, KeyModifiers};
use crossterm::execute;
use crossterm::terminal::{
    disable_raw_mode, enable_raw_mode, EnterAlternateScreen, LeaveAlternateScreen,
};
use ratatui::backend::CrosstermBackend;
use ratatui::Terminal;

use crate::api::{ApiClient, BackendEvent, DEFAULT_API_BASE};
use crate::app::{format_finding_for_agent, osc52_clipboard_sequence, App, InputMode};

const APP_VERSION: &str = env!("CARGO_PKG_VERSION");

enum CliAction {
    Run(String),
    Help,
    Version,
}

struct TerminalGuard;

impl TerminalGuard {
    fn enter() -> io::Result<Terminal<CrosstermBackend<io::Stdout>>> {
        enable_raw_mode()?;
        let mut stdout = io::stdout();
        execute!(stdout, EnterAlternateScreen)?;
        let backend = CrosstermBackend::new(stdout);
        Terminal::new(backend)
    }
}

impl Drop for TerminalGuard {
    fn drop(&mut self) {
        let _ = disable_raw_mode();
        let _ = execute!(io::stdout(), LeaveAlternateScreen);
    }
}

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    match parse_args(&args) {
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

fn parse_args(args: &[String]) -> Result<CliAction, String> {
    let mut url = std::env::var("BUENZLI_API_URL").unwrap_or_else(|_| DEFAULT_API_BASE.to_string());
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

fn run_tui(client: ApiClient) -> io::Result<()> {
    let default_hook = std::panic::take_hook();
    std::panic::set_hook(Box::new(move |info| {
        let _ = disable_raw_mode();
        let _ = execute!(io::stdout(), LeaveAlternateScreen);
        default_hook(info);
    }));

    let mut terminal = TerminalGuard::enter()?;
    let _guard = TerminalGuard;

    let mut app = App::new(client.base_url().to_string());
    let (tx, rx): (Sender<BackendEvent>, Receiver<BackendEvent>) = mpsc::channel();
    let mut active_sse_stop: Option<Arc<AtomicBool>> = None;

    spawn_connect(&client, tx.clone());

    while !app.should_quit {
        while let Ok(ev) = rx.try_recv() {
            if let Some(new_rev_id) = app.apply_event(ev) {
                if let Some(old_stop) = active_sse_stop.take() {
                    old_stop.store(true, Ordering::Relaxed);
                }
                active_sse_stop = Some(client.spawn_sse_stream(new_rev_id, tx.clone()));
            }
        }

        terminal.draw(|frame| ui::render(frame, &app))?;

        if event::poll(Duration::from_millis(50))? {
            if let Event::Key(key) = event::read()? {
                // Filter out Windows key-release duplicate events
                if key.kind == KeyEventKind::Press {
                    handle_key(key, &mut app, &client, &tx);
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
    if key.modifiers.contains(KeyModifiers::CONTROL) && key.code == KeyCode::Char('c') {
        app.should_quit = true;
        return;
    }

    match app.input_mode {
        InputMode::Normal => handle_normal_key(key, app, client, tx),
        InputMode::ChatInput => handle_chat_key(key, app, client, tx),
        InputMode::Launcher => handle_launcher_key(key, app, client, tx),
    }
}

fn handle_normal_key(key: KeyEvent, app: &mut App, client: &ApiClient, tx: &Sender<BackendEvent>) {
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
        KeyCode::Char('R') => {
            app.notice = Some("Reconnecting to backend...".to_string());
            spawn_connect(client, tx.clone());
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
            if app.selected_finding().is_some() {
                app.input_mode = InputMode::ChatInput;
                app.chat_input.clear();
                app.chat_runner_idx = 0;
            }
        }
        KeyCode::Char('y') => {
            if let (Some(rev), Some(finding)) = (&app.active_review, app.selected_finding()) {
                let text = format_finding_for_agent(finding, rev.snippets.get(&finding.id));
                let seq = osc52_clipboard_sequence(&text);
                let mut stdout = io::stdout();
                let _ = stdout.write_all(seq.as_bytes());
                let _ = stdout.flush();
                app.notice = Some("Copied finding + diff hunk via OSC 52 clipboard".to_string());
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
            if let (Some(rev_id), Some(finding_id)) = (
                app.active_review_id().map(str::to_string),
                app.selected_finding().map(|f| f.id.clone()),
            ) {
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
        KeyCode::Char(ch)
            if !key.modifiers.contains(KeyModifiers::CONTROL)
                && !key.modifiers.contains(KeyModifiers::ALT) =>
        {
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
            launcher.focused_field = (launcher.focused_field + 1) % 6;
        }
        KeyCode::BackTab | KeyCode::Up => {
            launcher.focused_field = (launcher.focused_field + 5) % 6;
        }
        KeyCode::Left => match launcher.focused_field {
            3 if !launcher.available_facets.is_empty() => {
                launcher.facet_cursor = (launcher.facet_cursor + launcher.available_facets.len()
                    - 1)
                    % launcher.available_facets.len();
            }
            4 if !launcher.available_runners.is_empty() => {
                launcher.runner_cursor =
                    (launcher.runner_cursor + launcher.available_runners.len() - 1)
                        % launcher.available_runners.len();
            }
            _ => {}
        },
        KeyCode::Right => match launcher.focused_field {
            3 if !launcher.available_facets.is_empty() => {
                launcher.facet_cursor =
                    (launcher.facet_cursor + 1) % launcher.available_facets.len();
            }
            4 if !launcher.available_runners.is_empty() => {
                launcher.runner_cursor =
                    (launcher.runner_cursor + 1) % launcher.available_runners.len();
            }
            _ => {}
        },
        KeyCode::Char(' ') => match launcher.focused_field {
            1 => launcher.committed_only = !launcher.committed_only,
            2 if !launcher.available_bars.is_empty() => {
                launcher.bar_index = (launcher.bar_index + 1) % launcher.available_bars.len();
            }
            3 => {
                if let Some(flag) = launcher.selected_facets.get_mut(launcher.facet_cursor) {
                    *flag = !*flag;
                }
            }
            4 => {
                if let Some(flag) = launcher.selected_runners.get_mut(launcher.runner_cursor) {
                    *flag = !*flag;
                }
            }
            5 => launcher.extra_hint.push(' '),
            _ => {}
        },
        KeyCode::Backspace => match launcher.focused_field {
            0 => {
                launcher.base_ref.pop();
            }
            5 => {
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
                            let reviews = c.list_reviews().unwrap_or_default();
                            let _ = tx_c.send(BackendEvent::ReviewStarted {
                                seq,
                                review: Box::new(review),
                                reviews,
                            });
                        }
                        Err(message) => {
                            let _ = tx_c.send(BackendEvent::ActionError {
                                context: "Start review failed".to_string(),
                                message,
                            });
                        }
                    });
                }
            }
        }
        KeyCode::Char(ch)
            if !key.modifiers.contains(KeyModifiers::CONTROL)
                && !key.modifiers.contains(KeyModifiers::ALT) =>
        {
            match launcher.focused_field {
                0 => launcher.base_ref.push(ch),
                5 => launcher.extra_hint.push(ch),
                _ => {}
            }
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
                let _ = tx_c.send(BackendEvent::ActionError {
                    context: "Status update failed".to_string(),
                    message,
                });
            }
        },
    );
}

fn spawn_connect(client: &ApiClient, tx: Sender<BackendEvent>) {
    let c = client.clone();
    thread::spawn(move || {
        let health = match c.health() {
            Ok(h) => h,
            Err(err) => {
                let _ = tx.send(BackendEvent::ConnectionFailed(err));
                return;
            }
        };
        let config = match c.config() {
            Ok(cfg) => cfg,
            Err(err) => {
                let _ = tx.send(BackendEvent::ConnectionFailed(err));
                return;
            }
        };
        let reviews = c.list_reviews().unwrap_or_default();
        let initial_review = reviews
            .first()
            .and_then(|r| c.get_review(&r.id).ok())
            .map(Box::new);
        let _ = tx.send(BackendEvent::Connected {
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
            let _ = tx.send(BackendEvent::ActionError {
                context: "Load review failed".to_string(),
                message,
            });
        }
    });
}
