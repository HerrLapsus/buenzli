import buenzli/config.{type Config}
import buenzli/proc
import buenzli/prompt.{type ContextDoc, ContextDoc}
import filepath
import gleam/int
import gleam/list
import gleam/string
import simplifile

const git_timeout_ms = 30_000

const max_git_diff_bytes = 10_000_000

const max_repo_file_bytes = 524_288

const max_docs_files = 8

pub fn validate_git_ref(ref: String) -> Result(String, String) {
  let clean = string.trim(ref)
  case
    clean == ""
    || string.starts_with(clean, "-")
    || has_forbidden_ref_chars(clean)
  {
    True -> Error("Invalid git base ref")
    False -> Ok(clean)
  }
}

pub fn load_diff(
  repo_dir: String,
  base_ref: String,
  committed_only: Bool,
) -> Result(String, String) {
  case validate_git_ref(base_ref) {
    Error(err) -> Error(err)
    Ok(clean_ref) -> {
      let range_arg = case committed_only {
        True -> clean_ref <> "...HEAD"
        False -> resolve_merge_base(repo_dir, clean_ref)
      }
      let args = [
        "-c",
        "core.quotePath=false",
        "diff",
        "--no-ext-diff",
        "--no-textconv",
        "--no-color",
        range_arg,
        "--",
      ]
      case proc.run("git", args, repo_dir, git_timeout_ms, max_git_diff_bytes) {
        Error(err) -> Error("Failed to run git diff: " <> err)
        Ok(res) ->
          case res.exit_code == 0 {
            True -> Ok(res.output)
            False ->
              Error(
                "git diff exited with code "
                <> int.to_string(res.exit_code)
                <> ": "
                <> string.trim(res.output),
              )
          }
      }
    }
  }
}

pub fn load_repo_config(repo_dir: String) -> Result(Config, String) {
  case read_regular_repo_file(repo_dir, [".buenzli.yml"], max_repo_file_bytes) {
    Ok(content) -> config.parse(content)
    Error(Missing) ->
      case
        read_regular_repo_file(
          repo_dir,
          [".github", "buenzli.yml"],
          max_repo_file_bytes,
        )
      {
        Ok(content) -> config.parse(content)
        Error(Missing) -> Ok(config.default())
        Error(ReadErr(msg)) -> Error(msg)
      }
    Error(ReadErr(msg)) -> Error(msg)
  }
}

pub fn load_context_docs(repo_dir: String) -> List(ContextDoc) {
  let root_candidates = [["AGENTS.md"], ["CLAUDE.md"]]
  let docs_candidates = discover_docs_markdown(repo_dir)
  list.append(root_candidates, docs_candidates)
  |> list.filter_map(fn(segments) {
    case read_regular_repo_file(repo_dir, segments, max_repo_file_bytes) {
      Ok(content) ->
        case string.trim(content) {
          "" -> Error(Nil)
          _ ->
            Ok(ContextDoc(path: string.join(segments, "/"), content: content))
        }
      Error(_) -> Error(Nil)
    }
  })
}

pub fn read_bounded_regular_file(
  path: String,
  max_bytes: Int,
) -> Result(String, String) {
  case simplifile.link_info(path) {
    Error(err) ->
      Error(
        "Failed to inspect " <> path <> ": " <> simplifile.describe_error(err),
      )
    Ok(info) ->
      case simplifile.file_info_type(info) {
        simplifile.File ->
          case info.size > max_bytes {
            True ->
              Error(
                "Refusing to read "
                <> path
                <> ": exceeds "
                <> int.to_string(max_bytes)
                <> " byte limit",
              )
            False ->
              case simplifile.read(path) {
                Ok(content) -> Ok(content)
                Error(err) ->
                  Error(
                    "Failed to read "
                    <> path
                    <> ": "
                    <> simplifile.describe_error(err),
                  )
              }
          }
        simplifile.Symlink -> Error("Refusing to read symlink: " <> path)
        _ -> Error("Refusing to read non-regular file: " <> path)
      }
  }
}

type RepoReadError {
  Missing
  ReadErr(String)
}

fn read_regular_repo_file(
  repo_dir: String,
  segments: List(String),
  max_bytes: Int,
) -> Result(String, RepoReadError) {
  case verify_non_symlink_parents(repo_dir, segments) {
    Error(err) -> Error(err)
    Ok(full_path) ->
      case simplifile.link_info(full_path) {
        Error(simplifile.Enoent) -> Error(Missing)
        Error(err) ->
          Error(ReadErr(
            "Failed to inspect "
            <> full_path
            <> ": "
            <> simplifile.describe_error(err),
          ))
        Ok(info) ->
          case simplifile.file_info_type(info) {
            simplifile.File ->
              case info.size > max_bytes {
                True ->
                  Error(ReadErr(
                    "Refusing to read "
                    <> full_path
                    <> ": exceeds "
                    <> int.to_string(max_bytes)
                    <> " byte limit",
                  ))
                False ->
                  case simplifile.read(full_path) {
                    Ok(content) -> Ok(content)
                    Error(err) ->
                      Error(ReadErr(
                        "Failed to read "
                        <> full_path
                        <> ": "
                        <> simplifile.describe_error(err),
                      ))
                  }
              }
            simplifile.Symlink ->
              Error(ReadErr("Refusing to follow symlink in repo: " <> full_path))
            _ ->
              Error(ReadErr("Refusing to read non-regular file: " <> full_path))
          }
      }
  }
}

fn verify_non_symlink_parents(
  current: String,
  segments: List(String),
) -> Result(String, RepoReadError) {
  case segments {
    [] -> Error(Missing)
    [leaf] -> Ok(filepath.join(current, leaf))
    [dir, ..rest] -> {
      let next = filepath.join(current, dir)
      case simplifile.link_info(next) {
        Error(simplifile.Enoent) -> Error(Missing)
        Error(err) ->
          Error(ReadErr(
            "Failed to inspect "
            <> next
            <> ": "
            <> simplifile.describe_error(err),
          ))
        Ok(info) ->
          case simplifile.file_info_type(info) {
            simplifile.Directory -> verify_non_symlink_parents(next, rest)
            simplifile.Symlink ->
              Error(ReadErr(
                "Refusing to traverse symlinked directory: " <> next,
              ))
            _ -> Error(Missing)
          }
      }
    }
  }
}

fn discover_docs_markdown(repo_dir: String) -> List(List(String)) {
  let docs_dir = filepath.join(repo_dir, "docs")
  case simplifile.link_info(docs_dir) {
    Ok(info) ->
      case simplifile.file_info_type(info) {
        simplifile.Directory ->
          case simplifile.read_directory(docs_dir) {
            Ok(entries) ->
              entries
              |> list.filter(fn(name) { string.ends_with(name, ".md") })
              |> list.sort(string.compare)
              |> list.take(max_docs_files)
              |> list.map(fn(name) { ["docs", name] })
            Error(_) -> []
          }
        _ -> []
      }
    Error(_) -> []
  }
}

fn resolve_merge_base(repo_dir: String, base_ref: String) -> String {
  case
    proc.run(
      "git",
      ["merge-base", base_ref, "HEAD"],
      repo_dir,
      git_timeout_ms,
      256,
    )
  {
    Ok(res) if res.exit_code == 0 ->
      case string.trim(res.output) {
        "" -> base_ref
        sha -> sha
      }
    _ -> base_ref
  }
}

fn has_forbidden_ref_chars(text: String) -> Bool {
  text
  |> string.to_utf_codepoints
  |> list.any(fn(cp) {
    let code = string.utf_codepoint_to_int(cp)
    code <= 32 || code == 127
  })
}
