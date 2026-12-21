import buenzli/config
import buenzli/diff.{FileDiff}
import buenzli/review.{Performance, Security, Standard}
import gleam/list
import gleam/option.{None}

pub fn parse_config_supports_scalars_inline_and_block_lists_test() {
  let yaml =
    "
# Repo config
bar: standard
facets: [security, perf]
ignore: [\"*.snap\", \"**/generated/**\"]
focus:
  - src/auth/**
  - src/db/** # trailing comment
published:
  - api/openapi.yaml
hints:
  - Don't skip https://example.com#auth # trailing comment
  - \"Check \\\"quoted\\\" # literal\"
  - \"foo\" or \"bar\"
"
  let assert Ok(cfg) = config.parse(yaml)
  assert cfg.bar == Standard
  assert cfg.facets == [Security, Performance]
  assert cfg.ignore == ["*.snap", "**/generated/**"]
  assert cfg.focus == ["src/auth/**", "src/db/**"]
  assert cfg.published == ["api/openapi.yaml"]
  assert cfg.hints
    == [
      "Don't skip https://example.com#auth",
      "Check \"quoted\" # literal",
      "\"foo\" or \"bar\"",
    ]
}

pub fn parse_config_handles_quoted_commas_and_key_overwrites_test() {
  let yaml =
    "
hints: [\"Check auth, billing\", \"Verify retries\"]
ignore: [\"*.snap\"]
ignore: []
"
  let assert Ok(cfg) = config.parse(yaml)
  assert cfg.hints == ["Check auth, billing", "Verify retries"]
  assert cfg.ignore == []
}

pub fn parse_config_rejects_invalid_values_and_unclosed_syntax_test() {
  assert config.parse("bar: bogus")
    == Error("Invalid quality bar 'bogus' on line 1")
  assert config.parse("facets: [nope]")
    == Error("Invalid facet 'nope' on line 1")
  assert config.parse("unknown_key: 123")
    == Error("Unknown config key 'unknown_key' on line 1")
  assert config.parse("ignore: [\"*.snap\"")
    == Error("Unclosed bracket in list on line 1")
  assert config.parse("bar: \"strict")
    == Error("Unclosed double quote on line 1")
}

pub fn matches_glob_handles_star_doublestar_dot_slash_and_windows_paths_test() {
  assert config.matches_glob("*.snap", "foo.snap") == True
  assert config.matches_glob("*.snap", "dir/foo.snap") == False
  assert config.matches_glob("**/*.snap", "dir/sub/foo.snap") == True
  assert config.matches_glob("./dist/**", "dist/app.js") == True
  assert config.matches_glob("src/auth/**", ".\\src\\auth\\jwt\\verify.gleam")
    == True
  assert config.matches_glob("src/?.gleam", "src/a.gleam") == True
  assert config.matches_glob("src/?.gleam", "src/ab.gleam") == False
}

pub fn filter_files_removes_ignored_and_binary_files_test() {
  let assert Ok(cfg) = config.parse("ignore: [\"**/*.snap\", \"dist/**\"]")
  let files = [
    FileDiff("src/auth.gleam", None, False, False, False, []),
    FileDiff("test/a.snap", None, False, False, False, []),
    FileDiff("dist/app.js", None, False, False, False, []),
    FileDiff("icon.png", None, True, False, True, []),
  ]
  let kept = config.filter_files(files, cfg)
  assert list.length(kept) == 1
  let assert [only] = kept
  assert only.path == "src/auth.gleam"
}
