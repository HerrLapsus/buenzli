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
  )
}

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
        |> list.flat_map(fn(hunk) {
          select_hunk_lines(hunk, window_start, window_end)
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
  let budget = int.max(max_bytes, 0)
  let #(chunks_rev, _used, truncated) =
    list.fold(files, #([], 0, False), fn(acc, file) {
      let #(chunks, used, was_cut) = acc
      case was_cut || used >= budget {
        True -> #(chunks, used, True)
        False -> {
          let rendered = format_file_diff(file)
          let size = utf8_byte_size(rendered)
          case used + size <= budget {
            True -> #([rendered, ..chunks], used + size + 2, False)
            False -> {
              let remaining = int.max(budget - used, 0)
              let clipped = truncate_bytes(rendered, remaining)
              #([clipped, ..chunks], budget, True)
            }
          }
        }
      }
    })
  let joined =
    chunks_rev
    |> list.reverse
    |> string.join("\n\n")
  case truncated {
    True -> joined <> "\n\n... (diff truncated to byte budget)"
    False -> joined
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
      case string.starts_with(line, "@@ ") {
        True -> start_new_hunk(flush_hunk(state), line)
        False -> append_hunk_line(state, hunk, line)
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
          FileDiff(..file, previous_path: Some(clean_path(prev))),
        ),
      )
    "rename to " <> next ->
      ParserState(
        ..state,
        current_file: Some(FileDiff(..file, path: clean_path(next))),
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
        False -> state
      }
    }
    "+++ " <> new_raw -> {
      let cleaned = strip_diff_prefix(new_raw, "b/")
      case cleaned == "/dev/null" {
        True ->
          ParserState(
            ..state,
            current_file: Some(FileDiff(..file, is_deleted: True)),
          )
        False ->
          ParserState(
            ..state,
            current_file: Some(FileDiff(..file, path: cleaned)),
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
      )
    }
    "\\ No newline at end of file" -> state
    "" -> state
    _ -> flush_hunk(state)
  }
}

fn flush_hunk(state: ParserState) -> ParserState {
  case state.current_file, state.current_hunk {
    Some(file), Some(hunk) -> {
      let finalized = Hunk(..hunk, lines: list.reverse(hunk.lines))
      let updated_file = FileDiff(..file, hunks: [finalized, ..file.hunks])
      ParserState(..state, current_file: Some(updated_file), current_hunk: None)
    }
    _, _ -> ParserState(..state, current_hunk: None)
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
  let body = string.drop_start(line, 11)
  case string.split_once(body, " b/") {
    Ok(#(left, right)) -> #(strip_diff_prefix(left, "a/"), clean_path(right))
    Error(Nil) -> {
      let cleaned = clean_path(body)
      #(cleaned, cleaned)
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

fn select_hunk_lines(
  hunk: Hunk,
  window_start: Int,
  window_end: Int,
) -> List(DiffLine) {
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
        None ->
          case last_new + 1 >= window_start && last_new <= window_end {
            True -> #(last_new, [line, ..kept])
            False -> #(last_new, kept)
          }
      }
    })
  list.reverse(selected_rev)
}

fn format_file_diff(file: FileDiff) -> String {
  let header = "### " <> file.path
  case file.is_binary {
    True -> header <> "\n(binary file changed)"
    False -> {
      let body =
        file.hunks
        |> list.map(fn(hunk) {
          let rendered_lines =
            hunk.lines
            |> list.map(format_diff_line)
            |> string.join("\n")
          hunk.header <> "\n" <> rendered_lines
        })
        |> string.join("\n")
      header <> "\n```diff\n" <> body <> "\n```"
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
  let trimmed = string.trim(raw)
  case string.starts_with(trimmed, prefix) {
    True -> clean_path(string.drop_start(trimmed, string.length(prefix)))
    False -> clean_path(trimmed)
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
  case max_bytes <= 0 || utf8_byte_size(text) <= max_bytes {
    True ->
      case max_bytes <= 0 {
        True -> ""
        False -> text
      }
    False ->
      text
      |> string.to_graphemes
      |> take_within_bytes(max_bytes, 0, [])
      |> list.reverse
      |> string.concat
  }
}

fn take_within_bytes(
  graphemes: List(String),
  max_bytes: Int,
  used: Int,
  acc: List(String),
) -> List(String) {
  case graphemes {
    [] -> acc
    [g, ..rest] -> {
      let next_used = used + utf8_byte_size(g)
      case next_used <= max_bytes {
        True -> take_within_bytes(rest, max_bytes, next_used, [g, ..acc])
        False -> acc
      }
    }
  }
}
