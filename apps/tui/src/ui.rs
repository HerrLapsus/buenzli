use ratatui::layout::{Constraint, Direction, Layout, Rect};
use ratatui::style::{Color, Modifier, Style};
use ratatui::text::{Line, Span};
use ratatui::widgets::{Block, Borders, Clear, List, ListItem, ListState, Paragraph, Wrap};
use ratatui::Frame;

use crate::app::{source_model_key, unique_model_keys, App, InputMode};
use crate::models::{CodeSnippet, Finding};

const SWISS_RED: Color = Color::Rgb(213, 43, 30);

pub fn render(frame: &mut Frame, app: &App) {
    let root = Layout::default()
        .direction(Direction::Vertical)
        .constraints([
            Constraint::Length(3),
            Constraint::Length(2),
            Constraint::Min(8),
            Constraint::Length(if app.input_mode == InputMode::ChatInput {
                4
            } else {
                2
            }),
        ])
        .split(frame.area());

    render_header(frame, app, root[0]);
    render_filter_bar(frame, app, root[1]);

    if let Some(err) = &app.connect_error {
        render_offline_view(frame, app, err, root[2]);
    } else {
        render_split_workbench(frame, app, root[2]);
    }

    render_footer(frame, app, root[3]);

    if app.input_mode == InputMode::Launcher {
        render_launcher_modal(frame, app);
    }
}

fn render_header(frame: &mut Frame, app: &App, area: Rect) {
    let mut spans = vec![
        Span::styled(
            " buenzli ",
            Style::default()
                .bg(SWISS_RED)
                .fg(Color::White)
                .add_modifier(Modifier::BOLD),
        ),
        Span::raw(" "),
    ];

    if let Some(health) = &app.health {
        spans.push(Span::styled(
            format!("{} ", health.repo),
            Style::default().fg(Color::Cyan),
        ));
        let (conn_label, conn_color) = if app.sse_connected {
            ("[SSE LIVE]", Color::Green)
        } else {
            ("[CONNECTED]", Color::Blue)
        };
        spans.push(Span::styled(conn_label, Style::default().fg(conn_color)));
    } else {
        spans.push(Span::styled("[OFFLINE]", Style::default().fg(Color::Red)));
    }

    if let Some(rev) = &app.active_review {
        let verdict_color = match rev.verdict.status.as_str() {
            "ready" => Color::Green,
            "blocked" => Color::Red,
            _ => Color::Yellow,
        };
        spans.push(Span::raw("  "));
        spans.push(Span::styled(
            format!(" {} ", rev.verdict.status.to_uppercase()),
            Style::default()
                .bg(verdict_color)
                .fg(Color::Black)
                .add_modifier(Modifier::BOLD),
        ));
        spans.push(Span::raw(format!(
            "  {} · base:{} · bar:{} · {} file(s) · {} finding(s)",
            rev.id,
            rev.base_ref,
            rev.bar,
            rev.files_changed,
            rev.findings.len()
        )));
        if rev.status == "running" {
            spans.push(Span::styled(
                format!("  [RUNNING {}/{}]", rev.completed_tasks, rev.total_tasks),
                Style::default().fg(Color::Yellow),
            ));
        } else if rev.status == "failed" {
            spans.push(Span::styled("  [FAILED]", Style::default().fg(Color::Red)));
        }
        if rev.runners.len() > 1 {
            spans.push(Span::styled(
                format!("  [COMPARE {} MODELS]", rev.runners.len()),
                Style::default().fg(Color::Magenta),
            ));
        }
    }

    let header = Paragraph::new(Line::from(spans)).block(
        Block::default()
            .borders(Borders::ALL)
            .border_style(Style::default().fg(Color::DarkGray)),
    );
    frame.render_widget(header, area);
}

fn render_filter_bar(frame: &mut Frame, app: &App, area: Rect) {
    let facet = app.facet_filter.as_deref().unwrap_or("all");
    let model = app.model_filter.as_deref().unwrap_or("all");
    let settled = if app.hide_settled { "hidden" } else { "shown" };
    let shown = app.filtered_findings().len();
    let total = app
        .active_review
        .as_ref()
        .map(|r| r.findings.len())
        .unwrap_or(0);

    let line = Line::from(vec![
        Span::styled(" Filters: ", Style::default().fg(Color::DarkGray)),
        Span::styled(format!("facet={facet} "), Style::default().fg(Color::Cyan)),
        Span::styled(
            format!("model={model} "),
            Style::default().fg(Color::Magenta),
        ),
        Span::styled(
            format!("agreement={} ", app.agreement_filter.label()),
            Style::default().fg(Color::Yellow),
        ),
        Span::styled(
            format!("settled={settled} "),
            Style::default().fg(Color::Gray),
        ),
        Span::raw(format!("  ({shown}/{total} shown)")),
    ]);
    frame.render_widget(Paragraph::new(line), area);
}

fn render_offline_view(frame: &mut Frame, app: &App, err: &str, area: Rect) {
    let lines = vec![
        Line::from(Span::styled(
            "Gleam Backend Not Reachable",
            Style::default().fg(Color::Red).add_modifier(Modifier::BOLD),
        )),
        Line::from(""),
        Line::from(format!("Endpoint: {}", app.api_base)),
        Line::from(format!("Error:    {err}")),
        Line::from(""),
        Line::from("Start the local loopback server in your repository:"),
        Line::from(Span::styled(
            "  make serve",
            Style::default().fg(Color::Green),
        )),
        Line::from("  (or run `gleam run -- serve --repo .. --port 4800` inside `backend/`)"),
        Line::from(""),
        Line::from("Press 'R' to retry connection, or 'q' to quit."),
    ];
    let panel = Paragraph::new(lines)
        .wrap(Wrap { trim: false })
        .block(Block::default().title(" Connection ").borders(Borders::ALL));
    frame.render_widget(panel, area);
}

fn render_split_workbench(frame: &mut Frame, app: &App, area: Rect) {
    let panes = Layout::default()
        .direction(Direction::Horizontal)
        .constraints([Constraint::Percentage(38), Constraint::Percentage(62)])
        .split(area);

    render_finding_list(frame, app, panes[0]);
    render_finding_detail(frame, app, panes[1]);
}

fn render_finding_list(frame: &mut Frame, app: &App, area: Rect) {
    let findings = app.filtered_findings();
    if findings.is_empty() {
        let msg = match &app.active_review {
            None => "No review loaded.\n\nPress 'n' to launch a multi-facet review.",
            Some(rev) if rev.status == "running" => {
                "Specialist agents are reviewing your diff...\nProgress streams live over SSE."
            }
            Some(_) => "No findings match the active filters.",
        };
        let empty = Paragraph::new(msg).wrap(Wrap { trim: false }).block(
            Block::default()
                .title(" Findings ")
                .borders(Borders::ALL)
                .border_style(Style::default().fg(Color::DarkGray)),
        );
        frame.render_widget(empty, area);
        return;
    }

    let items: Vec<ListItem> = findings
        .iter()
        .map(|f| {
            let sev_style = severity_style(&f.severity);
            let models = unique_model_keys(&f.sources);
            let consensus = if models.len() > 1 {
                format!(" ×{}", models.len())
            } else {
                String::new()
            };
            let status_tag = if f.status == "open" {
                String::new()
            } else {
                format!(" [{}]", f.status.to_uppercase())
            };
            let line1 = Line::from(vec![
                Span::styled(format!(" {} ", short_severity(&f.severity)), sev_style),
                Span::raw(format!(" {}{}{}", f.facet, consensus, status_tag)),
            ]);
            let line2 = Line::from(Span::styled(
                f.title.clone(),
                Style::default().add_modifier(Modifier::BOLD),
            ));
            let line3 = Line::from(Span::styled(
                format!("{}:{}-{}", f.path, f.start_line, f.end_line),
                Style::default().fg(Color::DarkGray),
            ));
            ListItem::new(vec![line1, line2, line3])
        })
        .collect();

    let mut state = ListState::default();
    state.select(Some(app.selected_index));

    let list = List::new(items)
        .block(
            Block::default()
                .title(format!(" Findings ({}) ", findings.len()))
                .borders(Borders::ALL)
                .border_style(Style::default().fg(Color::DarkGray)),
        )
        .highlight_style(
            Style::default()
                .bg(Color::Rgb(42, 32, 36))
                .add_modifier(Modifier::BOLD),
        )
        .highlight_symbol("▶ ");

    frame.render_stateful_widget(list, area, &mut state);
}

fn render_finding_detail(frame: &mut Frame, app: &App, area: Rect) {
    let Some(rev) = &app.active_review else {
        let placeholder = Paragraph::new("Select or start a review ('n').").block(
            Block::default()
                .title(" Detail & Inline Hunk ")
                .borders(Borders::ALL)
                .border_style(Style::default().fg(Color::DarkGray)),
        );
        frame.render_widget(placeholder, area);
        return;
    };

    let Some(finding) = app.selected_finding() else {
        let mut lines = Vec::new();
        if !rev.failures.is_empty() {
            lines.push(Line::from(Span::styled(
                "Runner / Facet Failures:",
                Style::default().fg(Color::Red).add_modifier(Modifier::BOLD),
            )));
            for fail in &rev.failures {
                lines.push(Line::from(format!(
                    "- {} ({}): {}",
                    source_model_key(&fail.source),
                    fail.source.facet,
                    fail.reason
                )));
            }
            lines.push(Line::from(""));
        }
        if !rev.hint_answers.is_empty() {
            lines.push(Line::from(Span::styled(
                "Hint Answers:",
                Style::default()
                    .fg(Color::Cyan)
                    .add_modifier(Modifier::BOLD),
            )));
            for ha in &rev.hint_answers {
                lines.push(Line::from(format!("- {}: {}", ha.hint, ha.answer)));
            }
            lines.push(Line::from(""));
        }
        if !rev.takeaways.is_empty() {
            lines.push(Line::from(Span::styled(
                "Worth Remembering:",
                Style::default()
                    .fg(Color::Green)
                    .add_modifier(Modifier::BOLD),
            )));
            for t in &rev.takeaways {
                lines.push(Line::from(format!("- {t}")));
            }
        }
        if lines.is_empty() {
            lines.push(Line::from("No finding selected."));
        }
        let panel = Paragraph::new(lines)
            .wrap(Wrap { trim: false })
            .scroll((app.detail_scroll, 0))
            .block(
                Block::default()
                    .title(" Review Summary ")
                    .borders(Borders::ALL)
                    .border_style(Style::default().fg(Color::DarkGray)),
            );
        frame.render_widget(panel, area);
        return;
    };

    let snippet = rev.snippets.get(&finding.id);
    let chat = rev.chats.get(&finding.id).map(Vec::as_slice).unwrap_or(&[]);
    let lines = build_detail_lines(finding, snippet, chat);

    let panel = Paragraph::new(lines)
        .wrap(Wrap { trim: false })
        .scroll((app.detail_scroll, 0))
        .block(
            Block::default()
                .title(" Detail · Inline Hunk · Chat (J/K scroll) ")
                .borders(Borders::ALL)
                .border_style(Style::default().fg(Color::DarkGray)),
        );
    frame.render_widget(panel, area);
}

fn build_detail_lines<'a>(
    finding: &'a Finding,
    snippet: Option<&'a CodeSnippet>,
    chat: &'a [crate::models::ChatTurn],
) -> Vec<Line<'a>> {
    let mut lines: Vec<Line<'a>> = Vec::new();
    let models = unique_model_keys(&finding.sources);

    lines.push(Line::from(vec![
        Span::styled(
            format!(" {} ", finding.severity.to_uppercase()),
            severity_style(&finding.severity),
        ),
        Span::raw(format!(
            "  {}  [{}]",
            finding.facet,
            finding.status.to_uppercase()
        )),
        if models.len() > 1 {
            Span::styled(
                format!("  MULTI-MODEL CONSENSUS ({})", models.len()),
                Style::default()
                    .fg(Color::Magenta)
                    .add_modifier(Modifier::BOLD),
            )
        } else {
            Span::raw("")
        },
    ]));
    lines.push(Line::from(Span::styled(
        finding.title.as_str(),
        Style::default()
            .fg(Color::White)
            .add_modifier(Modifier::BOLD),
    )));
    lines.push(Line::from(Span::styled(
        format!(
            "{}:{}-{}  |  impact:{}  likelihood:{}",
            finding.path, finding.start_line, finding.end_line, finding.impact, finding.likelihood
        ),
        Style::default().fg(Color::Cyan),
    )));
    lines.push(Line::from(Span::styled(
        format!("Models: {}", models.join(", ")),
        Style::default().fg(Color::Gray),
    )));
    lines.push(Line::from(""));

    if !finding.rationale.is_empty() {
        lines.push(Line::from(Span::styled(
            "RATIONALE",
            Style::default()
                .fg(Color::Yellow)
                .add_modifier(Modifier::BOLD),
        )));
        for row in finding.rationale.lines() {
            lines.push(Line::from(row));
        }
        lines.push(Line::from(""));
    }

    lines.push(Line::from(Span::styled(
        "REFERENCED DIFF HUNK",
        Style::default()
            .fg(Color::Yellow)
            .add_modifier(Modifier::BOLD),
    )));
    match snippet {
        Some(snip) if !snip.lines.is_empty() => {
            lines.push(Line::from(Span::styled(
                format!(
                    "--- {} (L{}-L{}) ---",
                    snip.path, snip.start_line, snip.end_line
                ),
                Style::default().fg(Color::DarkGray),
            )));
            for diff_line in &snip.lines {
                let old_s = diff_line
                    .old_line
                    .map(|n| format!("{n:>4}"))
                    .unwrap_or_else(|| "    ".to_string());
                let new_s = diff_line
                    .new_line
                    .map(|n| format!("{n:>4}"))
                    .unwrap_or_else(|| "    ".to_string());
                let (marker, style) = match diff_line.kind.as_str() {
                    "added" => ("+", Style::default().fg(Color::Green)),
                    "removed" => ("-", Style::default().fg(Color::Red)),
                    _ => (" ", Style::default().fg(Color::Gray)),
                };
                lines.push(Line::from(vec![
                    Span::styled(
                        format!("{old_s} {new_s} "),
                        Style::default().fg(Color::DarkGray),
                    ),
                    Span::styled(format!("{marker}{}", diff_line.content), style),
                ]));
            }
        }
        _ => {
            lines.push(Line::from(Span::styled(
                "(No matching diff hunk available for this location)",
                Style::default().fg(Color::DarkGray),
            )));
        }
    }
    lines.push(Line::from(""));

    if let Some(suggestion) = &finding.suggestion {
        if !suggestion.trim().is_empty() {
            lines.push(Line::from(Span::styled(
                "SUGGESTED FIX",
                Style::default()
                    .fg(Color::Green)
                    .add_modifier(Modifier::BOLD),
            )));
            for row in suggestion.lines() {
                lines.push(Line::from(Span::styled(
                    format!("  {row}"),
                    Style::default().fg(Color::Green),
                )));
            }
            lines.push(Line::from(""));
        }
    }

    lines.push(Line::from(Span::styled(
        format!("FINDING CHAT ({} turns) — press 'c' to ask", chat.len()),
        Style::default()
            .fg(Color::Cyan)
            .add_modifier(Modifier::BOLD),
    )));
    if chat.is_empty() {
        lines.push(Line::from(Span::styled(
            "No questions yet. Press 'c' to drill into this finding with any runner.",
            Style::default().fg(Color::DarkGray),
        )));
    } else {
        for turn in chat {
            let (label, color) = if turn.role == "assistant" {
                ("Reviewer", Color::Cyan)
            } else {
                ("You", Color::Yellow)
            };
            lines.push(Line::from(Span::styled(
                format!("{label}:"),
                Style::default().fg(color).add_modifier(Modifier::BOLD),
            )));
            for row in turn.content.lines() {
                lines.push(Line::from(format!("  {row}")));
            }
        }
    }

    lines
}

fn render_footer(frame: &mut Frame, app: &App, area: Rect) {
    if app.input_mode == InputMode::ChatInput {
        let opts = app.chat_runner_options();
        let runner_label = opts
            .get(app.chat_runner_idx)
            .map(String::as_str)
            .unwrap_or("(finding default)");
        let status = if app.chat_busy { " [Asking...]" } else { "" };
        let title = format!(
            " Chat (runner: {runner_label} · Tab switch · Enter send · Esc cancel){status} "
        );
        let input = Paragraph::new(app.chat_input.as_str()).block(
            Block::default()
                .title(title)
                .borders(Borders::ALL)
                .border_style(Style::default().fg(Color::Cyan)),
        );
        frame.render_widget(input, area);
        return;
    }

    let notice = app.notice.as_deref().unwrap_or("");
    let lines = vec![
        Line::from(Span::styled(
            " j/k:select  J/K:scroll  f:facet  m:model  g:agree  h:settled  a/d/x/o:status  c:chat  y:copy  n:new  r:review  R:reload  q:quit",
            Style::default().fg(Color::DarkGray),
        )),
        Line::from(Span::styled(
            format!(" {notice}"),
            Style::default().fg(Color::Cyan),
        )),
    ];
    frame.render_widget(Paragraph::new(lines), area);
}

fn render_launcher_modal(frame: &mut Frame, app: &App) {
    let Some(launcher) = &app.launcher else {
        return;
    };
    let area = centered_rect(76, 78, frame.area());
    frame.render_widget(Clear, area);

    let mut lines: Vec<Line> = Vec::new();
    let focus_mark = |idx: usize| {
        if launcher.focused_field == idx {
            Span::styled(
                "▶ ",
                Style::default().fg(SWISS_RED).add_modifier(Modifier::BOLD),
            )
        } else {
            Span::raw("  ")
        }
    };

    lines.push(Line::from(vec![
        focus_mark(0),
        Span::styled("Base Ref: ", Style::default().fg(Color::Yellow)),
        Span::raw(launcher.base_ref.as_str()),
    ]));
    lines.push(Line::from(vec![
        focus_mark(1),
        Span::styled(
            "Committed Only (Space): ",
            Style::default().fg(Color::Yellow),
        ),
        Span::raw(if launcher.committed_only {
            "[x] base...HEAD"
        } else {
            "[ ] working tree"
        }),
    ]));
    lines.push(Line::from(vec![
        focus_mark(2),
        Span::styled("Quality Bar (Space): ", Style::default().fg(Color::Yellow)),
        Span::raw(launcher.current_bar()),
    ]));

    let facet_summary: Vec<String> = launcher
        .available_facets
        .iter()
        .enumerate()
        .map(|(i, f)| {
            let on = launcher.selected_facets.get(i).copied().unwrap_or(false);
            let cur = if launcher.focused_field == 3 && launcher.facet_cursor == i {
                ">"
            } else {
                ""
            };
            format!("{cur}[{}]{f}", if on { "x" } else { " " })
        })
        .collect();
    lines.push(Line::from(vec![
        focus_mark(3),
        Span::styled("Facets (←/→ + Space): ", Style::default().fg(Color::Yellow)),
        Span::raw(facet_summary.join(" ")),
    ]));

    let runner_summary: Vec<String> = launcher
        .available_runners
        .iter()
        .enumerate()
        .map(|(i, r)| {
            let on = launcher.selected_runners.get(i).copied().unwrap_or(false);
            let configured = app
                .config
                .as_ref()
                .and_then(|c| c.runners.iter().find(|entry| &entry.spec == r))
                .map(|entry| entry.configured)
                .unwrap_or(true);
            let cur = if launcher.focused_field == 4 && launcher.runner_cursor == i {
                ">"
            } else {
                ""
            };
            let warn = if configured { "" } else { "(!)" };
            format!("{cur}[{}]{r}{warn}", if on { "x" } else { " " })
        })
        .collect();
    lines.push(Line::from(vec![
        focus_mark(4),
        Span::styled(
            "Runners (←/→ + Space): ",
            Style::default().fg(Color::Yellow),
        ),
        Span::raw(runner_summary.join(" ")),
    ]));

    if let Some(cfg) = &app.config {
        if !cfg.default_hints.is_empty() {
            lines.push(Line::from(Span::styled(
                format!(
                    "  Standing .buenzli.yml hints ({} active automatically)",
                    cfg.default_hints.len()
                ),
                Style::default().fg(Color::DarkGray),
            )));
        }
    }

    lines.push(Line::from(vec![
        focus_mark(5),
        Span::styled("Extra Hint: ", Style::default().fg(Color::Yellow)),
        Span::raw(launcher.extra_hint.as_str()),
    ]));
    lines.push(Line::from(""));
    if app.launcher_busy {
        lines.push(Line::from(Span::styled(
            "  Starting review...",
            Style::default().fg(Color::Cyan),
        )));
    } else {
        lines.push(Line::from(Span::styled(
            "  Tab/Up/Down: field  |  Space: toggle  |  Enter: launch  |  Esc: cancel",
            Style::default().fg(Color::DarkGray),
        )));
    }

    let modal = Paragraph::new(lines).wrap(Wrap { trim: false }).block(
        Block::default()
            .title(" Start Multi-Facet Review ")
            .borders(Borders::ALL)
            .border_style(Style::default().fg(SWISS_RED)),
    );
    frame.render_widget(modal, area);
}

fn centered_rect(percent_x: u16, percent_y: u16, r: Rect) -> Rect {
    let popup_layout = Layout::default()
        .direction(Direction::Vertical)
        .constraints([
            Constraint::Percentage((100 - percent_y) / 2),
            Constraint::Percentage(percent_y),
            Constraint::Percentage((100 - percent_y) / 2),
        ])
        .split(r);

    Layout::default()
        .direction(Direction::Horizontal)
        .constraints([
            Constraint::Percentage((100 - percent_x) / 2),
            Constraint::Percentage(percent_x),
            Constraint::Percentage((100 - percent_x) / 2),
        ])
        .split(popup_layout[1])[1]
}

fn severity_style(severity: &str) -> Style {
    match severity {
        "critical" => Style::default()
            .bg(Color::Red)
            .fg(Color::White)
            .add_modifier(Modifier::BOLD),
        "major" => Style::default()
            .bg(Color::Rgb(180, 95, 20))
            .fg(Color::White)
            .add_modifier(Modifier::BOLD),
        "minor" => Style::default().bg(Color::Yellow).fg(Color::Black),
        _ => Style::default().bg(Color::DarkGray).fg(Color::White),
    }
}

fn short_severity(severity: &str) -> &'static str {
    match severity {
        "critical" => "CRIT",
        "major" => "MAJ",
        "minor" => "MIN",
        _ => "NIT",
    }
}
