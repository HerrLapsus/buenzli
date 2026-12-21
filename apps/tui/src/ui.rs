use ratatui::layout::{Constraint, Direction, Layout, Rect};
use ratatui::style::{Color, Modifier, Style};
use ratatui::text::{Line, Span};
use ratatui::widgets::{Block, Borders, Clear, List, ListItem, Paragraph, Wrap};
use ratatui::Frame;

use crate::app::{
    distinct_model_count, sanitize_terminal_text, source_model_key, unique_model_keys, App,
    InputMode,
};
use crate::models::{CodeSnippet, Finding};

const SWISS_RED: Color = Color::Rgb(213, 43, 30);

pub fn render(frame: &mut Frame, app: &mut App) {
    let root = Layout::default()
        .direction(Direction::Vertical)
        .constraints([
            Constraint::Length(3),
            Constraint::Length(2),
            Constraint::Min(8),
            Constraint::Length(if app.input_mode == InputMode::ChatInput {
                5
            } else {
                2
            }),
        ])
        .split(frame.area());

    let filtered_ids: Vec<String> = app
        .filtered_findings()
        .into_iter()
        .map(|f| f.id.clone())
        .collect();
    let shown_count = filtered_ids.len();

    render_header(frame, app, root[0]);
    render_filter_bar(frame, app, shown_count, root[1]);

    if let Some(err) = app.connect_error.clone() {
        render_offline_view(frame, app, &err, root[2]);
    } else {
        render_split_workbench(frame, app, &filtered_ids, root[2]);
    }

    render_footer(frame, app, root[3]);

    if app.input_mode == InputMode::Launcher {
        render_launcher_modal(frame, app);
    } else if app.input_mode == InputMode::PostMergeModal {
        render_post_merge_modal(frame, app);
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
            format!("{} ", sanitize_terminal_text(&health.repo)),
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
            format!(
                " {} ",
                sanitize_terminal_text(&rev.verdict.status).to_uppercase()
            ),
            Style::default()
                .bg(verdict_color)
                .fg(Color::Black)
                .add_modifier(Modifier::BOLD),
        ));
        spans.push(Span::raw(format!(
            "  {} · base:{} · bar:{} · {} file(s) · {} finding(s)",
            sanitize_terminal_text(&rev.id),
            sanitize_terminal_text(&rev.base_ref),
            sanitize_terminal_text(&rev.bar),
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

fn render_filter_bar(frame: &mut Frame, app: &App, shown: usize, area: Rect) {
    let facet = app
        .facet_filter
        .as_deref()
        .map(sanitize_terminal_text)
        .unwrap_or_else(|| "all".to_string());
    let model = app
        .model_filter
        .as_deref()
        .map(sanitize_terminal_text)
        .unwrap_or_else(|| "all".to_string());
    let settled = if app.hide_settled { "hidden" } else { "shown" };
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
        Line::from(format!(
            "Endpoint: {}",
            sanitize_terminal_text(&app.api_base)
        )),
        Line::from(format!("Error:    {}", sanitize_terminal_text(err))),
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

fn render_split_workbench(frame: &mut Frame, app: &mut App, filtered_ids: &[String], area: Rect) {
    let panes = Layout::default()
        .direction(Direction::Horizontal)
        .constraints([Constraint::Percentage(38), Constraint::Percentage(62)])
        .split(area);

    render_finding_list(frame, app, filtered_ids, panes[0]);
    render_finding_detail(frame, app, filtered_ids, panes[1]);
}

fn render_finding_list(frame: &mut Frame, app: &mut App, filtered_ids: &[String], area: Rect) {
    if filtered_ids.is_empty() {
        let mut lines: Vec<Line> = Vec::new();
        match &app.active_review {
            None => {
                lines.push(Line::from("No review loaded."));
                lines.push(Line::from(""));
                lines.push(Line::from("Press 'n' to launch a multi-facet review."));
            }
            Some(rev) if rev.status == "running" => {
                lines.push(Line::from("Specialist agents are reviewing your diff..."));
                lines.push(Line::from("Progress streams live over SSE:"));
                lines.push(Line::from(""));
                for item in rev.progress.iter().rev().take(6).rev() {
                    lines.push(Line::from(Span::styled(
                        format!(
                            "• {} ({}): {}",
                            sanitize_terminal_text(&item.source.facet),
                            sanitize_terminal_text(&source_model_key(&item.source)),
                            sanitize_terminal_text(&item.detail)
                        ),
                        Style::default().fg(Color::DarkGray),
                    )));
                }
            }
            Some(rev) if rev.status == "failed" => {
                lines.push(Line::from(Span::styled(
                    "Review failed:",
                    Style::default().fg(Color::Red).add_modifier(Modifier::BOLD),
                )));
                if let Some(err) = &rev.error {
                    lines.push(Line::from(sanitize_terminal_text(err)));
                }
            }
            Some(_) => {
                lines.push(Line::from("No findings match the active filters."));
            }
        }
        let empty = Paragraph::new(lines).wrap(Wrap { trim: false }).block(
            Block::default()
                .title(" Findings ")
                .borders(Borders::ALL)
                .border_style(Style::default().fg(Color::DarkGray)),
        );
        frame.render_widget(empty, area);
        return;
    }

    let Some(rev) = &app.active_review else {
        return;
    };
    let items: Vec<ListItem> = filtered_ids
        .iter()
        .filter_map(|id| rev.findings.iter().find(|f| &f.id == id))
        .map(|f| {
            let sev_style = severity_style(&f.severity);
            let model_count = distinct_model_count(&f.sources);
            let consensus = if model_count > 1 {
                format!(" ×{model_count}")
            } else {
                String::new()
            };
            let status_tag = if f.status == "open" {
                String::new()
            } else {
                format!(" [{}]", sanitize_terminal_text(&f.status).to_uppercase())
            };
            let line1 = Line::from(vec![
                Span::styled(format!(" {} ", short_severity(&f.severity)), sev_style),
                Span::raw(format!(
                    " {}{}{}",
                    sanitize_terminal_text(&f.facet),
                    consensus,
                    status_tag
                )),
            ]);
            let line2 = Line::from(Span::styled(
                sanitize_terminal_text(&f.title),
                Style::default().add_modifier(Modifier::BOLD),
            ));
            let line3 = Line::from(Span::styled(
                format!(
                    "{}:{}-{}",
                    sanitize_terminal_text(&f.path),
                    f.start_line,
                    f.end_line
                ),
                Style::default().fg(Color::DarkGray),
            ));
            ListItem::new(vec![line1, line2, line3])
        })
        .collect();

    app.list_state.select(Some(app.selected_index));

    let list = List::new(items)
        .block(
            Block::default()
                .title(format!(" Findings ({}) ", filtered_ids.len()))
                .borders(Borders::ALL)
                .border_style(Style::default().fg(Color::DarkGray)),
        )
        .highlight_style(
            Style::default()
                .add_modifier(Modifier::REVERSED)
                .add_modifier(Modifier::BOLD),
        )
        .highlight_symbol("▶ ");

    frame.render_stateful_widget(list, area, &mut app.list_state);
}

fn render_finding_detail(frame: &mut Frame, app: &mut App, filtered_ids: &[String], area: Rect) {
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

    let selected = filtered_ids
        .get(app.selected_index)
        .and_then(|id| rev.findings.iter().find(|f| &f.id == id));

    let Some(finding) = selected else {
        let mut lines = Vec::new();
        if let Some(err) = &rev.error {
            lines.push(Line::from(Span::styled(
                format!("Review Error: {}", sanitize_terminal_text(err)),
                Style::default().fg(Color::Red).add_modifier(Modifier::BOLD),
            )));
            lines.push(Line::from(""));
        }
        if !rev.verdict.reasons.is_empty() {
            lines.push(Line::from(Span::styled(
                "Verdict Reasons:",
                Style::default()
                    .fg(Color::Yellow)
                    .add_modifier(Modifier::BOLD),
            )));
            for reason in &rev.verdict.reasons {
                lines.push(Line::from(format!("- {}", sanitize_terminal_text(reason))));
            }
            lines.push(Line::from(""));
        }
        if !rev.failures.is_empty() {
            lines.push(Line::from(Span::styled(
                "Runner / Facet Failures:",
                Style::default().fg(Color::Red).add_modifier(Modifier::BOLD),
            )));
            for fail in &rev.failures {
                lines.push(Line::from(format!(
                    "- {} ({}): {}",
                    sanitize_terminal_text(&source_model_key(&fail.source)),
                    sanitize_terminal_text(&fail.source.facet),
                    sanitize_terminal_text(&fail.reason)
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
                lines.push(Line::from(format!(
                    "- {}: {}",
                    sanitize_terminal_text(&ha.hint),
                    sanitize_terminal_text(&ha.answer)
                )));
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
                lines.push(Line::from(format!("- {}", sanitize_terminal_text(t))));
            }
        }
        if lines.is_empty() {
            lines.push(Line::from("No finding selected."));
        }
        let max_scroll = lines.len().saturating_sub(1) as u16;
        app.detail_scroll = app.detail_scroll.min(max_scroll);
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
    let max_scroll = lines.len().saturating_sub(1) as u16;
    app.detail_scroll = app.detail_scroll.min(max_scroll);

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

fn build_detail_lines(
    finding: &Finding,
    snippet: Option<&CodeSnippet>,
    chat: &[crate::models::ChatTurn],
) -> Vec<Line<'static>> {
    let mut lines: Vec<Line<'static>> = Vec::new();
    let models: Vec<String> = unique_model_keys(&finding.sources)
        .into_iter()
        .map(|m| sanitize_terminal_text(&m))
        .collect();

    lines.push(Line::from(vec![
        Span::styled(
            format!(
                " {} ",
                sanitize_terminal_text(&finding.severity).to_uppercase()
            ),
            severity_style(&finding.severity),
        ),
        Span::raw(format!(
            "  {}  [{}]",
            sanitize_terminal_text(&finding.facet),
            sanitize_terminal_text(&finding.status).to_uppercase()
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
        sanitize_terminal_text(&finding.title),
        Style::default()
            .fg(Color::White)
            .add_modifier(Modifier::BOLD),
    )));
    lines.push(Line::from(Span::styled(
        format!(
            "{}:{}-{}  |  impact:{}  likelihood:{}",
            sanitize_terminal_text(&finding.path),
            finding.start_line,
            finding.end_line,
            sanitize_terminal_text(&finding.impact),
            sanitize_terminal_text(&finding.likelihood)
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
            lines.push(Line::from(sanitize_terminal_text(row)));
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
                    sanitize_terminal_text(&snip.path),
                    snip.start_line,
                    snip.end_line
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
                    Span::styled(
                        format!("{marker}{}", sanitize_terminal_text(&diff_line.content)),
                        style,
                    ),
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
                    format!("  {}", sanitize_terminal_text(row)),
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
                lines.push(Line::from(format!("  {}", sanitize_terminal_text(row))));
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
            " Chat (runner: {} · Tab switch · Enter send · Esc cancel){status} ",
            sanitize_terminal_text(runner_label)
        );
        let input = Paragraph::new(sanitize_terminal_text(&app.chat_input))
            .wrap(Wrap { trim: false })
            .block(
                Block::default()
                    .title(title)
                    .borders(Borders::ALL)
                    .border_style(Style::default().fg(Color::Cyan)),
            );
        frame.render_widget(input, area);
        return;
    }

    let notice = app
        .notice
        .as_deref()
        .map(sanitize_terminal_text)
        .unwrap_or_default();
    let lines = vec![
        Line::from(Span::styled(
            " j/k:select  J/K:scroll  f:facet  m:model  g:agree  h:settled  a/d/x/o:status  c:chat  y:copy  n:new  p:post-merge  r:review  R:reload  q:quit",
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
        Span::raw(sanitize_terminal_text(&launcher.base_ref)),
    ]));
    lines.push(Line::from(vec![
        focus_mark(1),
        Span::styled(
            "GitHub PR (optional, #14 or URL): ",
            Style::default().fg(Color::Yellow),
        ),
        Span::raw(sanitize_terminal_text(&launcher.pr_ref)),
    ]));
    lines.push(Line::from(vec![
        focus_mark(2),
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
        focus_mark(3),
        Span::styled("Quality Bar (Space): ", Style::default().fg(Color::Yellow)),
        Span::raw(sanitize_terminal_text(launcher.current_bar())),
    ]));

    let facet_summary: Vec<String> = launcher
        .available_facets
        .iter()
        .enumerate()
        .map(|(i, f)| {
            let on = launcher.selected_facets.get(i).copied().unwrap_or(false);
            let cur = if launcher.focused_field == 4 && launcher.facet_cursor == i {
                ">"
            } else {
                ""
            };
            format!(
                "{cur}[{}]{}",
                if on { "x" } else { " " },
                sanitize_terminal_text(f)
            )
        })
        .collect();
    lines.push(Line::from(vec![
        focus_mark(4),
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
            let cur = if launcher.focused_field == 5 && launcher.runner_cursor == i {
                ">"
            } else {
                ""
            };
            let warn = if configured { "" } else { "(!)" };
            format!(
                "{cur}[{}]{}{warn}",
                if on { "x" } else { " " },
                sanitize_terminal_text(r)
            )
        })
        .collect();
    lines.push(Line::from(vec![
        focus_mark(5),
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
        focus_mark(6),
        Span::styled("Extra Hint: ", Style::default().fg(Color::Yellow)),
        Span::raw(sanitize_terminal_text(&launcher.extra_hint)),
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

fn render_post_merge_modal(frame: &mut Frame, app: &mut App) {
    let area = centered_rect(74, 65, frame.area());
    frame.render_widget(Clear, area);

    let mut lines: Vec<Line> = vec![
        Line::from(vec![
            Span::styled(
                "Target (merged PR # / URL / SHA): ",
                Style::default().fg(Color::Yellow),
            ),
            Span::raw(sanitize_terminal_text(&app.post_merge_input)),
        ]),
        Line::from(Span::styled(
            "Enter: run check  |  ↑/↓: scroll  |  Esc: close",
            Style::default().fg(Color::DarkGray),
        )),
        Line::from(""),
    ];

    if app.post_merge_busy {
        lines.push(Line::from(Span::styled(
            "Checking GitHub Actions status via gh CLI...",
            Style::default().fg(Color::Cyan),
        )));
    } else if let Some(err) = &app.post_merge_error {
        lines.push(Line::from(Span::styled(
            format!("Error: {}", sanitize_terminal_text(err)),
            Style::default().fg(Color::Red),
        )));
    } else if let Some(rep) = &app.post_merge_report {
        let color = match rep.status.as_str() {
            "passed" => Color::Green,
            "failed" => Color::Red,
            _ => Color::Yellow,
        };
        lines.push(Line::from(vec![
            Span::styled(
                format!(" {} ", sanitize_terminal_text(&rep.status).to_uppercase()),
                Style::default()
                    .bg(color)
                    .fg(Color::Black)
                    .add_modifier(Modifier::BOLD),
            ),
            Span::raw(format!(
                "  {} — {}",
                sanitize_terminal_text(&rep.target),
                sanitize_terminal_text(&rep.summary)
            )),
        ]));
        if let Some(sha) = &rep.commit_sha {
            lines.push(Line::from(format!(
                "Commit: {}",
                sanitize_terminal_text(sha)
            )));
        }
        if let Some(name) = &rep.failing_run_name {
            lines.push(Line::from(Span::styled(
                format!("Failing workflow: {}", sanitize_terminal_text(name)),
                Style::default().fg(Color::Red),
            )));
        }
        if let Some(url) = &rep.failing_run_url {
            lines.push(Line::from(Span::styled(
                format!("Run URL: {}", sanitize_terminal_text(url)),
                Style::default().fg(Color::Cyan),
            )));
        }
        if let Some(excerpt) = &rep.error_excerpt {
            lines.push(Line::from(""));
            lines.push(Line::from(Span::styled(
                "First Error Excerpt:",
                Style::default()
                    .fg(Color::Yellow)
                    .add_modifier(Modifier::BOLD),
            )));
            for row in excerpt.lines() {
                lines.push(Line::from(Span::styled(
                    sanitize_terminal_text(row),
                    Style::default().fg(Color::Red),
                )));
            }
        }
    }

    let max_scroll = lines.len().saturating_sub(1) as u16;
    app.post_merge_scroll = app.post_merge_scroll.min(max_scroll);

    let modal = Paragraph::new(lines)
        .wrap(Wrap { trim: false })
        .scroll((app.post_merge_scroll, 0))
        .block(
            Block::default()
                .title(" Basic Post-Merge Check ")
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
