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

const context_candidate_paths = [
  "AGENTS.md",
  "CLAUDE.md",
  "docs/02-requirements-and-backlog.md",
  "docs/03-review-checklist.md",
]

pub fn validate_git_ref(ref: String) -> Result(String, String) {
  let clean = string.trim(ref)
  case
    clean == ""
    || string.starts_with(clean, "-")
    || string.contains(clean, " ")
    || string.contains(clean, "\t")
    || string.contains(clean, "\n")
    || string.contains(clean, "\r")
  {
    True -> Error("Invalid git base ref: " <> ref)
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
        False -> clean_ref
      }
      let args = [
        "-c",
        "core.quotePath=false",
        "diff",
        "--no-ext-diff",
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
  let root_path = filepath.join(repo_dir, ".buenzli.yml")
  let github_path =
    repo_dir
    |> filepath.join(".github")
    |> filepath.join("buenzli.yml")
  case simplifile.read(root_path) {
    Ok(content) -> config.parse(content)
    Error(simplifile.Enoent) ->
      case simplifile.read(github_path) {
        Ok(content) -> config.parse(content)
        Error(simplifile.Enoent) -> Ok(config.default())
        Error(err) ->
          Error("Failed to read " <> github_path <> ": " <> string.inspect(err))
      }
    Error(err) ->
      Error("Failed to read " <> root_path <> ": " <> string.inspect(err))
  }
}

pub fn load_context_docs(repo_dir: String) -> List(ContextDoc) {
  list.filter_map(context_candidate_paths, fn(rel_path) {
    let full = filepath.join(repo_dir, rel_path)
    case simplifile.read(full) {
      Ok(content) ->
        case string.trim(content) {
          "" -> Error(Nil)
          _ -> Ok(ContextDoc(path: rel_path, content: content))
        }
      Error(_) -> Error(Nil)
    }
  })
}
