import buenzli/diff.{type FileDiff}
import buenzli/review.{type Facet, type QualityBar, Strict}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string

pub type Config {
  Config(
    bar: QualityBar,
    facets: List(Facet),
    ignore: List(String),
    focus: List(String),
    published: List(String),
    hints: List(String),
  )
}

type ParseState {
  ParseState(config: Config, active_list: Option(String))
}

pub fn default() -> Config {
  Config(
    bar: Strict,
    facets: review.all_facets(),
    ignore: [],
    focus: [],
    published: [],
    hints: [],
  )
}

pub fn parse(raw: String) -> Result(Config, String) {
  let normalized = string.replace(raw, "\r\n", "\n")
  let lines = string.split(normalized, "\n")
  let init =
    ParseState(
      config: Config(..default(), facets: list.reverse(review.all_facets())),
      active_list: None,
    )

  case parse_lines(lines, 1, init) {
    Ok(state) ->
      Ok(
        Config(
          ..state.config,
          facets: list.reverse(state.config.facets),
          ignore: list.reverse(state.config.ignore),
          focus: list.reverse(state.config.focus),
          published: list.reverse(state.config.published),
          hints: list.reverse(state.config.hints),
        ),
      )
    Error(msg) -> Error(msg)
  }
}

pub fn filter_files(files: List(FileDiff), config: Config) -> List(FileDiff) {
  list.filter(files, fn(file) {
    !file.is_binary && !is_ignored(file.path, config.ignore)
  })
}

pub fn is_ignored(path: String, patterns: List(String)) -> Bool {
  list.any(patterns, fn(pattern) { matches_glob(pattern, path) })
}

pub fn matches_glob(pattern: String, path: String) -> Bool {
  let norm_pattern = normalize_path(pattern)
  let norm_path = normalize_path(path)
  let pattern_segments =
    norm_pattern
    |> string.split("/")
    |> list.filter(fn(s) { s != "" })
  let path_segments =
    norm_path
    |> string.split("/")
    |> list.filter(fn(s) { s != "" })
  match_segments(pattern_segments, path_segments)
}

fn parse_lines(
  lines: List(String),
  line_no: Int,
  state: ParseState,
) -> Result(ParseState, String) {
  case lines {
    [] -> Ok(state)
    [raw_line, ..rest] -> {
      let cleaned = strip_comment(raw_line)
      let trimmed = string.trim(cleaned)
      case trimmed {
        "" -> parse_lines(rest, line_no + 1, state)
        _ ->
          case parse_single_line(trimmed, line_no, state) {
            Ok(next_state) -> parse_lines(rest, line_no + 1, next_state)
            Error(err) -> Error(err)
          }
      }
    }
  }
}

fn parse_single_line(
  trimmed: String,
  line_no: Int,
  state: ParseState,
) -> Result(ParseState, String) {
  case string.starts_with(trimmed, "- ") {
    True -> {
      let item = unquote(string.trim(string.drop_start(trimmed, 2)))
      case state.active_list {
        Some(key) -> append_list_item(state, key, item, line_no)
        None -> Error("Unexpected list item on line " <> int_str(line_no))
      }
    }
    False ->
      case string.split_once(trimmed, ":") {
        Error(Nil) -> Error("Expected key: value on line " <> int_str(line_no))
        Ok(#(raw_key, raw_val)) -> {
          let key = string.lowercase(string.trim(raw_key))
          let val = string.trim(raw_val)
          apply_key_value(state, key, val, line_no)
        }
      }
  }
}

fn apply_key_value(
  state: ParseState,
  key: String,
  val: String,
  line_no: Int,
) -> Result(ParseState, String) {
  case key {
    "bar" ->
      case review.parse_bar(unquote(val)) {
        Ok(bar) ->
          Ok(ParseState(
            config: Config(..state.config, bar: bar),
            active_list: None,
          ))
        Error(Nil) ->
          Error(
            "Invalid quality bar '" <> val <> "' on line " <> int_str(line_no),
          )
      }
    "facets" ->
      case val {
        "" ->
          Ok(ParseState(
            config: Config(..state.config, facets: []),
            active_list: Some("facets"),
          ))
        _ ->
          case parse_facets_inline(parse_inline_list(val), line_no) {
            Ok(facets) ->
              Ok(ParseState(
                config: Config(..state.config, facets: list.reverse(facets)),
                active_list: None,
              ))
            Error(err) -> Error(err)
          }
      }
    "ignore" | "focus" | "published" | "hints" ->
      case val {
        "" -> Ok(ParseState(..state, active_list: Some(key)))
        _ -> {
          let items = parse_inline_list(val)
          list.try_fold(
            items,
            ParseState(..state, active_list: None),
            fn(acc, item) { append_list_item(acc, key, item, line_no) },
          )
        }
      }
    _ ->
      Error("Unknown config key '" <> key <> "' on line " <> int_str(line_no))
  }
}

fn append_list_item(
  state: ParseState,
  key: String,
  item: String,
  line_no: Int,
) -> Result(ParseState, String) {
  case key {
    "ignore" ->
      Ok(
        ParseState(
          ..state,
          config: Config(..state.config, ignore: [item, ..state.config.ignore]),
        ),
      )
    "focus" ->
      Ok(
        ParseState(
          ..state,
          config: Config(..state.config, focus: [item, ..state.config.focus]),
        ),
      )
    "published" ->
      Ok(
        ParseState(
          ..state,
          config: Config(..state.config, published: [
            item,
            ..state.config.published
          ]),
        ),
      )
    "hints" ->
      Ok(
        ParseState(
          ..state,
          config: Config(..state.config, hints: [item, ..state.config.hints]),
        ),
      )
    "facets" ->
      case review.parse_facet(item) {
        Ok(facet) ->
          Ok(
            ParseState(
              ..state,
              config: Config(..state.config, facets: [
                facet,
                ..state.config.facets
              ]),
            ),
          )
        Error(Nil) ->
          Error("Invalid facet '" <> item <> "' on line " <> int_str(line_no))
      }
    _ -> Error("Unsupported list key '" <> key <> "'")
  }
}

fn parse_facets_inline(
  items: List(String),
  line_no: Int,
) -> Result(List(Facet), String) {
  list.try_map(items, fn(item) {
    case review.parse_facet(item) {
      Ok(facet) -> Ok(facet)
      Error(Nil) ->
        Error("Invalid facet '" <> item <> "' on line " <> int_str(line_no))
    }
  })
}

fn parse_inline_list(val: String) -> List(String) {
  let trimmed = string.trim(val)
  let inner = case
    string.starts_with(trimmed, "[") && string.ends_with(trimmed, "]")
  {
    True ->
      trimmed
      |> string.drop_start(1)
      |> string.drop_end(1)
    False -> trimmed
  }
  inner
  |> string.split(",")
  |> list.map(fn(part) { unquote(string.trim(part)) })
  |> list.filter(fn(part) { part != "" })
}

fn strip_comment(line: String) -> String {
  strip_comment_chars(string.to_graphemes(line), None, [])
  |> list.reverse
  |> string.concat
}

fn strip_comment_chars(
  chars: List(String),
  in_quote: Option(String),
  acc: List(String),
) -> List(String) {
  case chars, in_quote {
    [], _ -> acc
    ["#", ..], None -> acc
    ["\"", ..rest], None -> strip_comment_chars(rest, Some("\""), ["\"", ..acc])
    ["'", ..rest], None -> strip_comment_chars(rest, Some("'"), ["'", ..acc])
    ["\"", ..rest], Some("\"") -> strip_comment_chars(rest, None, ["\"", ..acc])
    ["'", ..rest], Some("'") -> strip_comment_chars(rest, None, ["'", ..acc])
    [ch, ..rest], _ -> strip_comment_chars(rest, in_quote, [ch, ..acc])
  }
}

fn unquote(raw: String) -> String {
  case
    { string.starts_with(raw, "\"") && string.ends_with(raw, "\"") }
    || { string.starts_with(raw, "'") && string.ends_with(raw, "'") }
  {
    True ->
      raw
      |> string.drop_start(1)
      |> string.drop_end(1)
    False -> raw
  }
}

fn normalize_path(path: String) -> String {
  path
  |> string.trim
  |> string.replace("\\", "/")
}

fn match_segments(patterns: List(String), segments: List(String)) -> Bool {
  match_segments_loop(patterns, segments, None)
}

fn match_segments_loop(
  patterns: List(String),
  segments: List(String),
  star: Option(#(List(String), List(String))),
) -> Bool {
  case patterns, segments {
    [], [] -> True
    ["**", ..rest_patterns], _ ->
      match_segments_loop(
        rest_patterns,
        segments,
        Some(#(rest_patterns, segments)),
      )
    [pat, ..rest_patterns], [seg, ..rest_segments] ->
      case match_segment(string.to_graphemes(pat), string.to_graphemes(seg)) {
        True -> match_segments_loop(rest_patterns, rest_segments, star)
        False -> backtrack_segments(star)
      }
    _, _ -> backtrack_segments(star)
  }
}

fn backtrack_segments(star: Option(#(List(String), List(String)))) -> Bool {
  case star {
    Some(#(saved_pat, [_, ..rest_seg])) ->
      match_segments_loop(saved_pat, rest_seg, Some(#(saved_pat, rest_seg)))
    _ -> False
  }
}

fn match_segment(pat: List(String), text: List(String)) -> Bool {
  match_segment_loop(pat, text, None)
}

fn match_segment_loop(
  pat: List(String),
  text: List(String),
  star: Option(#(List(String), List(String))),
) -> Bool {
  case pat, text {
    [], [] -> True
    ["*", ..rest_pat], _ ->
      match_segment_loop(rest_pat, text, Some(#(rest_pat, text)))
    ["?", ..rest_pat], [_, ..rest_text] ->
      match_segment_loop(rest_pat, rest_text, star)
    [p, ..rest_pat], [t, ..rest_text] if p == t ->
      match_segment_loop(rest_pat, rest_text, star)
    _, _ ->
      case star {
        Some(#(saved_pat, [_, ..rest_text])) ->
          match_segment_loop(
            saved_pat,
            rest_text,
            Some(#(saved_pat, rest_text)),
          )
        _ -> False
      }
  }
}

fn int_str(n: Int) -> String {
  int.to_string(n)
}
