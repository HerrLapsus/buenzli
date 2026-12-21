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
  let pattern_segments =
    normalize_path(pattern)
    |> string.split("/")
    |> list.filter(fn(s) { s != "" })
    |> list.map(string.to_graphemes)
  let path_segments =
    normalize_path(path)
    |> string.split("/")
    |> list.filter(fn(s) { s != "" })
    |> list.map(string.to_graphemes)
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
    True ->
      case unquote_scalar(string.trim(string.drop_start(trimmed, 2)), line_no) {
        Error(err) -> Error(err)
        Ok(item) ->
          case state.active_list {
            Some(key) -> append_list_item(state, key, item, line_no)
            None ->
              Error("Unexpected list item on line " <> int.to_string(line_no))
          }
      }
    False ->
      case string.split_once(trimmed, ":") {
        Error(Nil) ->
          Error("Expected key: value on line " <> int.to_string(line_no))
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
      case unquote_scalar(val, line_no) {
        Error(err) -> Error(err)
        Ok(clean_val) ->
          case review.parse_bar(clean_val) {
            Ok(bar) ->
              Ok(ParseState(
                config: Config(..state.config, bar: bar),
                active_list: None,
              ))
            Error(Nil) ->
              Error(
                "Invalid quality bar '"
                <> clean_val
                <> "' on line "
                <> int.to_string(line_no),
              )
          }
      }
    "facets" ->
      case val {
        "" ->
          Ok(ParseState(
            config: Config(..state.config, facets: []),
            active_list: Some("facets"),
          ))
        _ ->
          case parse_inline_list(val, line_no) {
            Error(err) -> Error(err)
            Ok(items) ->
              case parse_facets_inline(items, line_no) {
                Ok(facets) ->
                  Ok(ParseState(
                    config: Config(..state.config, facets: list.reverse(facets)),
                    active_list: None,
                  ))
                Error(err) -> Error(err)
              }
          }
      }
    "ignore" | "focus" | "published" | "hints" -> {
      let cleared = clear_list_key(state.config, key)
      case val {
        "" -> Ok(ParseState(config: cleared, active_list: Some(key)))
        _ ->
          case parse_inline_list(val, line_no) {
            Error(err) -> Error(err)
            Ok(items) ->
              list.try_fold(
                items,
                ParseState(config: cleared, active_list: None),
                fn(acc, item) { append_list_item(acc, key, item, line_no) },
              )
          }
      }
    }
    _ ->
      Error(
        "Unknown config key '" <> key <> "' on line " <> int.to_string(line_no),
      )
  }
}

fn clear_list_key(cfg: Config, key: String) -> Config {
  case key {
    "ignore" -> Config(..cfg, ignore: [])
    "focus" -> Config(..cfg, focus: [])
    "published" -> Config(..cfg, published: [])
    "hints" -> Config(..cfg, hints: [])
    _ -> cfg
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
          Error(
            "Invalid facet '" <> item <> "' on line " <> int.to_string(line_no),
          )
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
        Error(
          "Invalid facet '" <> item <> "' on line " <> int.to_string(line_no),
        )
    }
  })
}

fn parse_inline_list(
  val: String,
  line_no: Int,
) -> Result(List(String), String) {
  let trimmed = string.trim(val)
  let starts_bracket = string.starts_with(trimmed, "[")
  let ends_bracket = string.ends_with(trimmed, "]")
  case starts_bracket, ends_bracket {
    True, False | False, True ->
      Error("Unclosed bracket in list on line " <> int.to_string(line_no))
    True, True -> {
      let inner =
        trimmed
        |> string.drop_start(1)
        |> string.drop_end(1)
        |> string.trim
      case inner {
        "" -> Ok([])
        _ -> split_csv_quoted(inner, line_no)
      }
    }
    False, False -> split_csv_quoted(trimmed, line_no)
  }
}

fn split_csv_quoted(
  input: String,
  line_no: Int,
) -> Result(List(String), String) {
  case split_csv_loop(input, None, False, [], []) {
    Error(msg) -> Error(msg <> " on line " <> int.to_string(line_no))
    Ok(raw_items) ->
      raw_items
      |> list.filter(fn(part) { string.trim(part) != "" })
      |> list.try_map(fn(part) { unquote_scalar(string.trim(part), line_no) })
  }
}

fn split_csv_loop(
  rest: String,
  quote: Option(String),
  escaped: Bool,
  current: List(String),
  items: List(String),
) -> Result(List(String), String) {
  case string.pop_grapheme(rest) {
    Error(Nil) ->
      case quote {
        Some(_) -> Error("Unclosed quote in list")
        None -> {
          let last = current |> list.reverse |> string.concat
          Ok(list.reverse([last, ..items]))
        }
      }
    Ok(#(ch, tail)) ->
      case quote, escaped, ch {
        Some("\""), True, _ ->
          split_csv_loop(tail, quote, False, [ch, "\\", ..current], items)
        Some("\""), False, "\\" ->
          split_csv_loop(tail, quote, True, current, items)
        Some(q), False, c if q == c ->
          split_csv_loop(tail, None, False, [ch, ..current], items)
        Some(_), _, _ ->
          split_csv_loop(tail, quote, False, [ch, ..current], items)
        None, _, "," -> {
          let item = current |> list.reverse |> string.concat
          split_csv_loop(tail, None, False, [], [item, ..items])
        }
        None, _, "\"" ->
          case is_only_whitespace(current) {
            True ->
              split_csv_loop(tail, Some("\""), False, ["\"", ..current], items)
            False -> split_csv_loop(tail, None, False, ["\"", ..current], items)
          }
        None, _, "'" ->
          case is_only_whitespace(current) {
            True ->
              split_csv_loop(tail, Some("'"), False, ["'", ..current], items)
            False -> split_csv_loop(tail, None, False, ["'", ..current], items)
          }
        None, _, _ -> split_csv_loop(tail, None, False, [ch, ..current], items)
      }
  }
}

fn is_only_whitespace(chars: List(String)) -> Bool {
  list.all(chars, fn(ch) { ch == " " || ch == "\t" })
}

fn strip_comment(line: String) -> String {
  strip_comment_loop(line, None, False, True, [])
  |> list.reverse
  |> string.concat
}

fn strip_comment_loop(
  rest: String,
  quote: Option(String),
  escaped: Bool,
  at_token_start: Bool,
  acc: List(String),
) -> List(String) {
  case string.pop_grapheme(rest) {
    Error(Nil) -> acc
    Ok(#(ch, tail)) ->
      case quote, escaped, ch {
        Some("\""), True, _ ->
          strip_comment_loop(tail, quote, False, False, [ch, "\\", ..acc])
        Some("\""), False, "\\" ->
          strip_comment_loop(tail, quote, True, False, acc)
        Some(q), False, c if q == c ->
          strip_comment_loop(tail, None, False, False, [ch, ..acc])
        Some(_), _, _ ->
          strip_comment_loop(tail, quote, False, False, [ch, ..acc])
        None, _, "#" if at_token_start -> acc
        None, _, "\"" if at_token_start ->
          strip_comment_loop(tail, Some("\""), False, False, ["\"", ..acc])
        None, _, "'" if at_token_start ->
          strip_comment_loop(tail, Some("'"), False, False, ["'", ..acc])
        None, _, " "
        | None, _, "\t"
        | None, _, "["
        | None, _, ","
        | None, _, ":"
        -> strip_comment_loop(tail, None, False, True, [ch, ..acc])
        None, _, _ -> strip_comment_loop(tail, None, False, False, [ch, ..acc])
      }
  }
}

fn unquote_scalar(raw: String, line_no: Int) -> Result(String, String) {
  case string.pop_grapheme(raw) {
    Ok(#("\"", tail)) -> unquote_double(raw, tail, [], line_no)
    Ok(#("'", tail)) -> unquote_single(raw, tail, [], line_no)
    _ -> Ok(raw)
  }
}

fn unquote_double(
  raw: String,
  rest: String,
  acc: List(String),
  line_no: Int,
) -> Result(String, String) {
  case string.pop_grapheme(rest) {
    Error(Nil) ->
      Error("Unclosed double quote on line " <> int.to_string(line_no))
    Ok(#("\"", "")) -> Ok(acc |> list.reverse |> string.concat)
    Ok(#("\"", _extra)) -> Ok(raw)
    Ok(#("\\", tail)) ->
      case string.pop_grapheme(tail) {
        Error(Nil) ->
          Error(
            "Trailing escape in double quote on line " <> int.to_string(line_no),
          )
        Ok(#(ch, tail2)) -> unquote_double(raw, tail2, [ch, ..acc], line_no)
      }
    Ok(#(ch, tail)) -> unquote_double(raw, tail, [ch, ..acc], line_no)
  }
}

fn unquote_single(
  raw: String,
  rest: String,
  acc: List(String),
  line_no: Int,
) -> Result(String, String) {
  case string.pop_grapheme(rest) {
    Error(Nil) ->
      Error("Unclosed single quote on line " <> int.to_string(line_no))
    Ok(#("'", "")) -> Ok(acc |> list.reverse |> string.concat)
    Ok(#("'", _extra)) -> Ok(raw)
    Ok(#(ch, tail)) -> unquote_single(raw, tail, [ch, ..acc], line_no)
  }
}

fn normalize_path(path: String) -> String {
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

fn match_segments(
  patterns: List(List(String)),
  segments: List(List(String)),
) -> Bool {
  match_segments_loop(patterns, segments, None)
}

fn match_segments_loop(
  patterns: List(List(String)),
  segments: List(List(String)),
  star: Option(#(List(List(String)), List(List(String)))),
) -> Bool {
  case patterns, segments {
    [], [] -> True
    [["*", "*"], ..rest_patterns], _ ->
      match_segments_loop(
        rest_patterns,
        segments,
        Some(#(rest_patterns, segments)),
      )
    [pat, ..rest_patterns], [seg, ..rest_segments] ->
      case match_segment(pat, seg) {
        True -> match_segments_loop(rest_patterns, rest_segments, star)
        False -> backtrack_segments(star)
      }
    _, _ -> backtrack_segments(star)
  }
}

fn backtrack_segments(
  star: Option(#(List(List(String)), List(List(String)))),
) -> Bool {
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
