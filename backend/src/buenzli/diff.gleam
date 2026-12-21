import buenzli/review.{type CodeLocation}
import gleam/bit_array
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string

pub type LineKind {
  Context
  Added
  Removed
}

pub type DiffLine {
  DiffLine(
    kind: LineKind,
    old_line: Option(Int),
    new_line: Option(Int),
    content: String,
  )
}

pub type Hunk {
  Hunk(
    old_start: Int,
    old_count: Int,
    new_start: Int,
    new_count: Int,
    header: String,
    lines: List(DiffLine),
  )
}

pub type FileDiff {
  FileDiff(
    path: String,
    previous_path: Option(String),
    is_new: Bool,
    is_deleted: Bool,
    is_binary: Bool,
    hunks: List(Hunk),
  )
}

pub type CodeSnippet {
  CodeSnippet(
    path: String,
    start_line: Int,
    end_line: Int,
    lines: List(DiffLine),
  )
}

type ParserState {
  ParserState(
    files: List(FileDiff),
    current_file: Option(FileDiff),
    current_hunk: Option(Hunk),
    old_cursor: Int,
    new_cursor: Int,
    old_remaining: Int,
    new_remaining: Int,
  )
}

const truncation_marker = "\n\n... (diff truncated to byte budget)"

pub fn parse(raw_diff: String) -> List(FileDiff) {
  let normalized = string.replace(raw_diff, "\r\n", "\n")
  let lines = string.split(normalized, "\n")
  let init =
    ParserState(
      files: [],
      current_file: None,
      current_hunk: None,
      old_cursor: 0,
      new_cursor: 0,
      old_remaining: 0,
      new_remaining: 0,
    )
  let final_state = list.fold(lines, init, step_line)
  let flushed = flush_file(final_state)
  list.reverse(flushed.files)
}

pub fn extract_snippet(
  files: List(FileDiff),
  location: CodeLocation,
  context_lines: Int,
) -> Option(CodeSnippet) {
  let target_path = clean_path(location.path)
  let radius = int.max(context_lines, 0)
  let window_start = int.max(location.start_line - radius, 1)
  let window_end = location.end_line + radius

  case list.find(files, fn(file) { clean_path(file.path) == target_path }) {
    Error(Nil) -> None
    Ok(file) -> {
      let matched =
        file.hunks
        |> list.filter(fn(hunk) {
          hunk_overlaps_window(hunk, file.is_deleted, window_start, window_end)
        })
        |> list.flat_map(fn(hunk) {
          select_hunk_lines(hunk, file.is_deleted, window_start, window_end)
        })
      case matched {
        [] -> None
        lines ->
          Some(CodeSnippet(
            path: file.path,
            start_line: location.start_line,
            end_line: location.end_line,
            lines: lines,
          ))
      }
    }
  }
}

pub fn format_snippet(snippet: CodeSnippet) -> String {
  let header =
    "### "
    <> snippet.path
    <> ":"
    <> int.to_string(snippet.start_line)
    <> "-"
    <> int.to_string(snippet.end_line)
  let body =
    snippet.lines
    |> list.map(format_diff_line)
    |> string.join("\n")
  header <> "\n```diff\n" <> body <> "\n```"
}

pub fn format_excerpt(files: List(FileDiff), max_bytes: Int) -> String {
  case max_bytes <= 0 || files == [] {
    True -> ""
    False -> {
      let #(full_chunks, _used, overflowed) =
        render_files_within(files, max_bytes, [], 0)
      case overflowed {
        False ->
          full_chunks
          |> list.reverse
          |> string.concat
        True -> {
          let marker_bytes = utf8_byte_size(truncation_marker)
          case max_bytes <= marker_bytes {
            True -> truncate_bytes(string.trim(truncation_marker), max_bytes)
            False -> {
              let content_budget = max_bytes - marker_bytes
              let #(clipped_chunks, _used2, _cut) =
                render_files_within(files, content_budget, [], 0)
              let body =
                clipped_chunks
                |> list.reverse
                |> string.concat
              body <> truncation_marker
            }
          }
        }
      }
    }
  }
}

fn render_files_within(
  files: List(FileDiff),
  budget: Int,
  acc: List(String),
  used: Int,
) -> #(List(String), Int, Bool) {
  case files {
    [] -> #(acc, used, False)
    [file, ..rest] -> {
      let sep = case acc {
        [] -> ""
        _ -> "\n\n"
      }
      case append_piece(sep, budget, acc, used) {
        #(next_acc, next_used, True) -> #(next_acc, next_used, True)
        #(next_acc, next_used, False) ->
          case render_single_file_within(file, budget, next_acc, next_used) {
            #(file_acc, file_used, True) -> #(file_acc, file_used, True)
            #(file_acc, file_used, False) ->
              render_files_within(rest, budget, file_acc, file_used)
          }
      }
    }
  }
}

fn render_single_file_within(
  file: FileDiff,
  budget: Int,
  acc: List(String),
  used: Int,
) -> #(List(String), Int, Bool) {
  case file.is_binary {
    True ->
      append_piece(
        "### " <> file.path <> "\n(binary file changed)",
        budget,
        acc,
        used,
      )
    False ->
      case append_piece("### " <> file.path <> "\n```diff", budget, acc, used) {
        #(acc1, used1, True) -> #(acc1, used1, True)
        #(acc1, used1, False) ->
          case render_hunks_within(file.hunks, budget, acc1, used1) {
            #(acc2, used2, True) -> #(acc2, used2, True)
            #(acc2, used2, False) -> append_piece("\n```", budget, acc2, used2)
          }
      }
  }
}

fn render_hunks_within(
  hunks: List(Hunk),
  budget: Int,
  acc: List(String),
  used: Int,
) -> #(List(String), Int, Bool) {
  case hunks {
    [] -> #(acc, used, False)
    [hunk, ..rest] ->
      case append_piece("\n" <> hunk.header, budget, acc, used) {
        #(acc1, used1, True) -> #(acc1, used1, True)
        #(acc1, used1, False) ->
          case render_lines_within(hunk.lines, budget, acc1, used1) {
            #(acc2, used2, True) -> #(acc2, used2, True)
            #(acc2, used2, False) ->
              render_hunks_within(rest, budget, acc2, used2)
          }
      }
  }
}

fn render_lines_within(
  lines: List(DiffLine),
  budget: Int,
  acc: List(String),
  used: Int,
) -> #(List(String), Int, Bool) {
  case lines {
    [] -> #(acc, used, False)
    [line, ..rest] ->
      case append_piece("\n" <> format_diff_line(line), budget, acc, used) {
        #(acc1, used1, True) -> #(acc1, used1, True)
        #(acc1, used1, False) -> render_lines_within(rest, budget, acc1, used1)
      }
  }
}

fn append_piece(
  piece: String,
  budget: Int,
  acc: List(String),
  used: Int,
) -> #(List(String), Int, Bool) {
  let size = utf8_byte_size(piece)
  case used + size <= budget {
    True -> #([piece, ..acc], used + size, False)
    False -> {
      let remaining = int.max(budget - used, 0)
      let clipped = truncate_bytes(piece, remaining)
      #([clipped, ..acc], used + utf8_byte_size(clipped), True)
    }
  }
}

fn step_line(state: ParserState, line: String) -> ParserState {
  case string.starts_with(line, "diff --git ") {
    True -> {
      let flushed = flush_file(state)
      let #(old_path, new_path) = parse_diff_git_header(line)
      let file =
        FileDiff(
          path: new_path,
          previous_path: case old_path == new_path {
            True -> None
            False -> Some(old_path)
          },
          is_new: False,
          is_deleted: False,
          is_binary: False,
          hunks: [],
        )
      ParserState(..flushed, current_file: Some(file))
    }
    False ->
      case state.current_file {
        None -> state
        Some(file) -> step_file_line(state, file, line)
      }
  }
}

fn step_file_line(
  state: ParserState,
  file: FileDiff,
  line: String,
) -> ParserState {
  case state.current_hunk {
    Some(hunk) ->
      case state.old_remaining == 0 && state.new_remaining == 0 {
        True ->
          case line {
            "\\ No newline at end of file" -> state
            "@@ " <> _ -> start_new_hunk(flush_hunk(state), line)
            _ -> step_file_header(flush_hunk(state), file, line)
          }
        False ->
          case string.starts_with(line, "@@ ") {
            True -> start_new_hunk(flush_hunk(state), line)
            False -> append_hunk_line(state, hunk, line)
          }
      }
    None -> step_file_header(state, file, line)
  }
}

fn step_file_header(
  state: ParserState,
  file: FileDiff,
  line: String,
) -> ParserState {
  case line {
    "new file mode " <> _ ->
      ParserState(..state, current_file: Some(FileDiff(..file, is_new: True)))
    "deleted file mode " <> _ ->
      ParserState(
        ..state,
        current_file: Some(FileDiff(..file, is_deleted: True)),
      )
    "rename from " <> prev ->
      ParserState(
        ..state,
        current_file: Some(
          FileDiff(
            ..file,
            previous_path: Some(clean_path(unquote_git_path(prev))),
          ),
        ),
      )
    "rename to " <> next ->
      ParserState(
        ..state,
        current_file: Some(
          FileDiff(..file, path: clean_path(unquote_git_path(next))),
        ),
      )
    "Binary files " <> _ | "GIT binary patch" ->
      ParserState(
        ..state,
        current_file: Some(FileDiff(..file, is_binary: True)),
      )
    "--- " <> old_raw -> {
      let cleaned = strip_diff_prefix(old_raw, "a/")
      case cleaned == "/dev/null" {
        True ->
          ParserState(
            ..state,
            current_file: Some(FileDiff(..file, is_new: True)),
          )
        False ->
          ParserState(
            ..state,
            current_file: Some(
              FileDiff(
                ..file,
                path: case file.is_deleted {
                  True -> cleaned
                  False -> file.path
                },
                previous_path: case cleaned == file.path {
                  True -> None
                  False -> Some(cleaned)
                },
              ),
            ),
          )
      }
    }
    "+++ " <> new_raw -> {
      let cleaned = strip_diff_prefix(new_raw, "b/")
      case cleaned == "/dev/null" {
        True -> {
          let deleted_path = case file.previous_path {
            Some(prev) -> prev
            None -> file.path
          }
          ParserState(
            ..state,
            current_file: Some(
              FileDiff(..file, path: deleted_path, is_deleted: True),
            ),
          )
        }
        False ->
          ParserState(
            ..state,
            current_file: Some(
              FileDiff(
                ..file,
                path: cleaned,
                previous_path: case file.previous_path {
                  Some(prev) if prev == cleaned -> None
                  other -> other
                },
              ),
            ),
          )
      }
    }
    "@@ " <> _ -> start_new_hunk(state, line)
    _ -> state
  }
}

fn start_new_hunk(state: ParserState, line: String) -> ParserState {
  case parse_hunk_header(line) {
    Ok(#(old_start, old_count, new_start, new_count)) -> {
      let hunk =
        Hunk(
          old_start: old_start,
          old_count: old_count,
          new_start: new_start,
          new_count: new_count,
          header: line,
          lines: [],
        )
      ParserState(
        ..state,
        current_hunk: Some(hunk),
        old_cursor: old_start,
        new_cursor: new_start,
        old_remaining: old_count,
        new_remaining: new_count,
      )
    }
    Error(Nil) -> state
  }
}

fn append_hunk_line(
  state: ParserState,
  hunk: Hunk,
  line: String,
) -> ParserState {
  case line {
    "+" <> rest -> {
      let item =
        DiffLine(
          kind: Added,
          old_line: None,
          new_line: Some(state.new_cursor),
          content: rest,
        )
      ParserState(
        ..state,
        current_hunk: Some(Hunk(..hunk, lines: [item, ..hunk.lines])),
        new_cursor: state.new_cursor + 1,
        new_remaining: int.max(state.new_remaining - 1, 0),
      )
    }
    "-" <> rest -> {
      let item =
        DiffLine(
          kind: Removed,
          old_line: Some(state.old_cursor),
          new_line: None,
          content: rest,
        )
      ParserState(
        ..state,
        current_hunk: Some(Hunk(..hunk, lines: [item, ..hunk.lines])),
        old_cursor: state.old_cursor + 1,
        old_remaining: int.max(state.old_remaining - 1, 0),
      )
    }
    " " <> rest -> {
      let item =
        DiffLine(
          kind: Context,
          old_line: Some(state.old_cursor),
          new_line: Some(state.new_cursor),
          content: rest,
        )
      ParserState(
        ..state,
        current_hunk: Some(Hunk(..hunk, lines: [item, ..hunk.lines])),
        old_cursor: state.old_cursor + 1,
        new_cursor: state.new_cursor + 1,
        old_remaining: int.max(state.old_remaining - 1, 0),
        new_remaining: int.max(state.new_remaining - 1, 0),
      )
    }
    "" -> {
      let item =
        DiffLine(
          kind: Context,
          old_line: Some(state.old_cursor),
          new_line: Some(state.new_cursor),
          content: "",
        )
      ParserState(
        ..state,
        current_hunk: Some(Hunk(..hunk, lines: [item, ..hunk.lines])),
        old_cursor: state.old_cursor + 1,
        new_cursor: state.new_cursor + 1,
        old_remaining: int.max(state.old_remaining - 1, 0),
        new_remaining: int.max(state.new_remaining - 1, 0),
      )
    }
    "\\ No newline at end of file" -> state
    _ -> flush_hunk(state)
  }
}

fn flush_hunk(state: ParserState) -> ParserState {
  case state.current_file, state.current_hunk {
    Some(file), Some(hunk) -> {
      let finalized = Hunk(..hunk, lines: list.reverse(hunk.lines))
      let updated_file = FileDiff(..file, hunks: [finalized, ..file.hunks])
      ParserState(
        ..state,
        current_file: Some(updated_file),
        current_hunk: None,
        old_remaining: 0,
        new_remaining: 0,
      )
    }
    _, _ ->
      ParserState(
        ..state,
        current_hunk: None,
        old_remaining: 0,
        new_remaining: 0,
      )
  }
}

fn flush_file(state: ParserState) -> ParserState {
  let state = flush_hunk(state)
  case state.current_file {
    None -> state
    Some(file) -> {
      let finalized = FileDiff(..file, hunks: list.reverse(file.hunks))
      ParserState(
        ..state,
        files: [finalized, ..state.files],
        current_file: None,
      )
    }
  }
}

fn parse_diff_git_header(line: String) -> #(String, String) {
  let body = string.trim(string.drop_start(line, 11))
  case parse_quoted_pair(body) {
    Ok(#(left, right)) -> #(
      strip_diff_prefix(left, "a/"),
      strip_diff_prefix(right, "b/"),
    )
    Error(Nil) ->
      case split_symmetric_git_paths(body) {
        Ok(same_path) -> #(same_path, same_path)
        Error(Nil) ->
          case string.split_once(body, " b/") {
            Ok(#(left, right)) -> #(
              strip_diff_prefix(left, "a/"),
              clean_path(right),
            )
            Error(Nil) -> {
              let cleaned = clean_path(body)
              #(cleaned, cleaned)
            }
          }
      }
  }
}

fn split_symmetric_git_paths(body: String) -> Result(String, Nil) {
  let len = string.length(body)
  case len >= 5 && len % 2 == 1 {
    False -> Error(Nil)
    True -> {
      let half = len / 2
      let left = string.slice(body, 0, half)
      let sep = string.slice(body, half, 1)
      let right = string.slice(body, half + 1, half)
      case sep == " " {
        False -> Error(Nil)
        True -> {
          let norm_left = strip_diff_prefix(left, "a/")
          let norm_right = strip_diff_prefix(right, "b/")
          case norm_left == norm_right && norm_left != "" {
            True -> Ok(norm_left)
            False -> Error(Nil)
          }
        }
      }
    }
  }
}

fn parse_quoted_pair(body: String) -> Result(#(String, String), Nil) {
  case string.starts_with(body, "\"") {
    False -> Error(Nil)
    True ->
      case take_quoted_token(string.drop_start(body, 1), []) {
        Ok(#(first, rest)) -> {
          let trimmed_rest = string.trim_start(rest)
          case string.starts_with(trimmed_rest, "\"") {
            True ->
              case take_quoted_token(string.drop_start(trimmed_rest, 1), []) {
                Ok(#(second, _)) -> Ok(#(first, second))
                Error(Nil) -> Error(Nil)
              }
            False -> Ok(#(first, trimmed_rest))
          }
        }
        Error(Nil) -> Error(Nil)
      }
  }
}

fn take_quoted_token(
  rest: String,
  acc: List(String),
) -> Result(#(String, String), Nil) {
  case string.pop_grapheme(rest) {
    Error(Nil) -> Error(Nil)
    Ok(#("\"", tail)) -> Ok(#(acc |> list.reverse |> string.concat, tail))
    Ok(#("\\", tail)) ->
      case string.pop_grapheme(tail) {
        Error(Nil) -> Error(Nil)
        Ok(#(escaped, tail2)) -> take_quoted_token(tail2, [escaped, ..acc])
      }
    Ok(#(ch, tail)) -> take_quoted_token(tail, [ch, ..acc])
  }
}

fn unquote_git_path(raw: String) -> String {
  let trimmed = string.trim(raw)
  case string.starts_with(trimmed, "\"") {
    False -> trimmed
    True ->
      case take_quoted_token(string.drop_start(trimmed, 1), []) {
        Ok(#(unquoted, "")) -> unquoted
        _ -> trimmed
      }
  }
}

fn parse_hunk_header(line: String) -> Result(#(Int, Int, Int, Int), Nil) {
  let trimmed = string.drop_start(line, 3)
  case string.split_once(trimmed, " @@") {
    Error(Nil) -> Error(Nil)
    Ok(#(ranges, _)) ->
      case string.split_once(string.trim(ranges), " ") {
        Error(Nil) -> Error(Nil)
        Ok(#(old_part, new_part)) ->
          case parse_range(old_part, "-"), parse_range(new_part, "+") {
            Ok(#(old_start, old_count)), Ok(#(new_start, new_count)) ->
              Ok(#(old_start, old_count, new_start, new_count))
            _, _ -> Error(Nil)
          }
      }
  }
}

fn parse_range(raw: String, prefix: String) -> Result(#(Int, Int), Nil) {
  case string.starts_with(raw, prefix) {
    False -> Error(Nil)
    True -> {
      let body = string.drop_start(raw, 1)
      case string.split_once(body, ",") {
        Ok(#(start_str, count_str)) ->
          case int.parse(start_str), int.parse(count_str) {
            Ok(start), Ok(count) -> Ok(#(start, count))
            _, _ -> Error(Nil)
          }
        Error(Nil) ->
          case int.parse(body) {
            Ok(start) -> Ok(#(start, 1))
            Error(Nil) -> Error(Nil)
          }
      }
    }
  }
}

fn hunk_overlaps_window(
  hunk: Hunk,
  is_deleted: Bool,
  window_start: Int,
  window_end: Int,
) -> Bool {
  case is_deleted {
    True -> {
      let hunk_end = hunk.old_start + int.max(hunk.old_count - 1, 0)
      hunk.old_start <= window_end && hunk_end >= window_start
    }
    False ->
      case hunk.new_count == 0 {
        True -> {
          let anchor = hunk.new_start + 1
          anchor >= window_start && anchor <= window_end
        }
        False -> {
          let hunk_end = hunk.new_start + hunk.new_count - 1
          hunk.new_start <= window_end && hunk_end >= window_start
        }
      }
  }
}

fn select_hunk_lines(
  hunk: Hunk,
  is_deleted: Bool,
  window_start: Int,
  window_end: Int,
) -> List(DiffLine) {
  case is_deleted {
    True ->
      list.filter(hunk.lines, fn(line) {
        case line.old_line {
          Some(o) -> o >= window_start && o <= window_end
          None -> False
        }
      })
    False ->
      case hunk.new_count == 0 {
        True -> {
          let anchor = hunk.new_start + 1
          case anchor >= window_start && anchor <= window_end {
            True -> hunk.lines
            False -> []
          }
        }
        False -> {
          let initial_new = int.max(hunk.new_start - 1, 0)
          let #(_last_new, selected_rev) =
            list.fold(hunk.lines, #(initial_new, []), fn(acc, line) {
              let #(last_new, kept) = acc
              case line.new_line {
                Some(n) ->
                  case n >= window_start && n <= window_end {
                    True -> #(n, [line, ..kept])
                    False -> #(n, kept)
                  }
                None -> {
                  let next_new = last_new + 1
                  case next_new >= window_start && next_new <= window_end {
                    True -> #(last_new, [line, ..kept])
                    False -> #(last_new, kept)
                  }
                }
              }
            })
          list.reverse(selected_rev)
        }
      }
  }
}

fn format_diff_line(line: DiffLine) -> String {
  let prefix = case line.kind {
    Added -> "+"
    Removed -> "-"
    Context -> " "
  }
  prefix <> line.content
}

fn strip_diff_prefix(raw: String, prefix: String) -> String {
  let normalized =
    raw
    |> unquote_git_path
    |> string.trim
    |> string.replace("\\", "/")
  case string.starts_with(normalized, prefix) {
    True -> clean_path(string.drop_start(normalized, string.length(prefix)))
    False -> clean_path(normalized)
  }
}

fn clean_path(path: String) -> String {
  path
  |> string.trim
  |> string.replace("\\", "/")
  |> strip_leading_dot_slash
}

fn strip_leading_dot_slash(path: String) -> String {
  case string.starts_with(path, "./") {
    True -> strip_leading_dot_slash(string.drop_start(path, 2))
    False -> path
  }
}

fn utf8_byte_size(text: String) -> Int {
  text
  |> bit_array.from_string
  |> bit_array.byte_size
}

fn truncate_bytes(text: String, max_bytes: Int) -> String {
  case max_bytes <= 0 {
    True -> ""
    False ->
      case utf8_byte_size(text) <= max_bytes {
        True -> text
        False ->
          take_within_bytes(text, max_bytes, 0, [])
          |> list.reverse
          |> string.concat
      }
  }
}

fn take_within_bytes(
  rest: String,
  max_bytes: Int,
  used: Int,
  acc: List(String),
) -> List(String) {
  case string.pop_grapheme(rest) {
    Error(Nil) -> acc
    Ok(#(g, tail)) -> {
      let next_used = used + utf8_byte_size(g)
      case next_used <= max_bytes {
        True -> take_within_bytes(tail, max_bytes, next_used, [g, ..acc])
        False -> acc
      }
    }
  }
}
