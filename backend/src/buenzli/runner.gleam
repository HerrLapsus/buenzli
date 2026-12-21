import buenzli/proc
import buenzli/review.{type Facet, type RunnerSource, Cli, HttpApi, RunnerSource}
import envoy
import gleam/bit_array
import gleam/dynamic/decode
import gleam/http
import gleam/http/request
import gleam/httpc
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import gleam/uri

pub type RunnerSpec {
  ClaudeCli(model: Option(String))
  CodexCli(model: Option(String))
  GeminiCli(model: Option(String))
  AnthropicApi(model: String, api_key_env: String)
  OpenAiApi(model: String, api_key_env: String, base_url: String)
  GeminiApi(model: String, api_key_env: String)
}

pub type RunnerCatalogEntry {
  RunnerCatalogEntry(
    spec: String,
    kind: String,
    env_var: Option(String),
    configured: Bool,
  )
}

const max_cli_prompt_bytes = 24_000

const max_cli_output_bytes = 2_000_000

const default_anthropic_model = "claude-sonnet-4-20250514"

const default_openai_model = "gpt-4.1"

const default_gemini_model = "gemini-2.5-pro"

const default_openai_compat_model = "qwen2.5-coder"

const default_openai_compat_base_url = "http://127.0.0.1:11434"

const default_anthropic_url = "https://api.anthropic.com/v1/messages"

const default_openai_base_url = "https://api.openai.com"

const default_gemini_base_url = "https://generativelanguage.googleapis.com"

pub fn format_spec(spec: RunnerSpec) -> String {
  case spec {
    ClaudeCli(None) -> "claude"
    ClaudeCli(Some(m)) -> "claude:" <> m
    CodexCli(None) -> "codex"
    CodexCli(Some(m)) -> "codex:" <> m
    GeminiCli(None) -> "gemini-cli"
    GeminiCli(Some(m)) -> "gemini-cli:" <> m
    AnthropicApi(m, _) -> "anthropic:" <> m
    OpenAiApi(m, "BUENZLI_OPENAI_API_KEY", _) -> "openai-compat:" <> m
    OpenAiApi(m, _, _) -> "openai:" <> m
    GeminiApi(m, _) -> "gemini:" <> m
  }
}

pub fn catalog() -> List(RunnerCatalogEntry) {
  let compat_base = resolve_openai_compat_base_url()
  let compat_configured = case validate_api_base_url(compat_base) {
    Ok(clean) ->
      string.starts_with(clean, "http://") || has_env("BUENZLI_OPENAI_API_KEY")
    Error(_) -> False
  }
  [
    RunnerCatalogEntry("claude", "cli", None, True),
    RunnerCatalogEntry("codex", "cli", None, True),
    RunnerCatalogEntry("gemini-cli", "cli", None, True),
    RunnerCatalogEntry(
      "anthropic:" <> default_anthropic_model,
      "http_api",
      Some("ANTHROPIC_API_KEY"),
      has_env("ANTHROPIC_API_KEY"),
    ),
    RunnerCatalogEntry(
      "openai:" <> default_openai_model,
      "http_api",
      Some("OPENAI_API_KEY"),
      has_env("OPENAI_API_KEY"),
    ),
    RunnerCatalogEntry(
      "gemini:" <> default_gemini_model,
      "http_api",
      Some("GEMINI_API_KEY"),
      has_env("GEMINI_API_KEY"),
    ),
    RunnerCatalogEntry(
      "openai-compat:" <> default_openai_compat_model,
      "http_api",
      Some("BUENZLI_OPENAI_API_KEY"),
      compat_configured,
    ),
  ]
}

pub fn parse_spec(raw: String) -> Result(RunnerSpec, String) {
  let trimmed = string.trim(raw)
  case trimmed {
    "" -> Error("Runner specification cannot be empty")
    _ -> {
      let #(name, model_opt) = case string.split_once(trimmed, ":") {
        Ok(#(left, right)) -> {
          let m = string.trim(right)
          #(string.lowercase(string.trim(left)), case m {
            "" -> None
            _ -> Some(m)
          })
        }
        Error(Nil) -> #(string.lowercase(trimmed), None)
      }
      case validate_optional_model(model_opt) {
        Error(err) -> Error(err)
        Ok(valid_model) -> parse_validated_spec(trimmed, name, valid_model)
      }
    }
  }
}

pub fn to_source(spec: RunnerSpec, facet: Facet) -> RunnerSource {
  case spec {
    ClaudeCli(model) ->
      RunnerSource(Cli("claude"), option.unwrap(model, "default"), facet)
    CodexCli(model) ->
      RunnerSource(Cli("codex"), option.unwrap(model, "default"), facet)
    GeminiCli(model) ->
      RunnerSource(Cli("gemini-cli"), option.unwrap(model, "default"), facet)
    AnthropicApi(model, _) -> RunnerSource(HttpApi("anthropic"), model, facet)
    OpenAiApi(model, _, _) -> RunnerSource(HttpApi("openai"), model, facet)
    GeminiApi(model, _) -> RunnerSource(HttpApi("gemini"), model, facet)
  }
}

pub fn build_cli_invocation(
  spec: RunnerSpec,
  prompt_text: String,
) -> Result(#(String, List(String)), String) {
  let bytes =
    prompt_text
    |> bit_array.from_string
    |> bit_array.byte_size
  case bytes > max_cli_prompt_bytes {
    True ->
      Error(
        "Prompt exceeds safe cross-platform CLI argument limit ("
        <> int.to_string(max_cli_prompt_bytes)
        <> " bytes); reduce --diff-budget or use a direct HTTP API runner",
      )
    False ->
      case spec {
        ClaudeCli(model) ->
          case validate_optional_model(model) {
            Error(err) -> Error(err)
            Ok(valid_model) -> {
              let base = [
                "--print",
                "--output-format",
                "text",
                "--permission-mode",
                "plan",
              ]
              let with_model = case valid_model {
                Some(m) -> list.append(base, ["--model", m])
                None -> base
              }
              Ok(#("claude", list.append(with_model, ["--", prompt_text])))
            }
          }
        CodexCli(model) ->
          case validate_optional_model(model) {
            Error(err) -> Error(err)
            Ok(valid_model) -> {
              let base = ["exec", "--sandbox", "read-only"]
              let with_model = case valid_model {
                Some(m) -> list.append(base, ["--model", m])
                None -> base
              }
              Ok(#("codex", list.append(with_model, ["--", prompt_text])))
            }
          }
        GeminiCli(model) ->
          case validate_optional_model(model) {
            Error(err) -> Error(err)
            Ok(valid_model) -> {
              let base = ["--approval-mode", "plan", "--prompt=" <> prompt_text]
              let args = case valid_model {
                Some(m) -> list.append(base, ["--model", m])
                None -> base
              }
              Ok(#("gemini", args))
            }
          }
        AnthropicApi(_, _) | OpenAiApi(_, _, _) | GeminiApi(_, _) ->
          Error("Expected CLI runner spec, got HTTP API runner")
      }
  }
}

pub fn execute(
  spec: RunnerSpec,
  _facet: Facet,
  prompt_text: String,
  cwd: String,
  timeout_ms: Int,
) -> Result(String, String) {
  case spec {
    ClaudeCli(_) | CodexCli(_) | GeminiCli(_) ->
      execute_cli(spec, prompt_text, cwd, timeout_ms)
    AnthropicApi(model, key_env) ->
      execute_anthropic(model, key_env, prompt_text, timeout_ms)
    OpenAiApi(model, key_env, base_url) ->
      execute_openai(model, key_env, base_url, prompt_text, timeout_ms)
    GeminiApi(model, key_env) ->
      execute_gemini(model, key_env, prompt_text, timeout_ms)
  }
}

pub fn validate_api_base_url(raw_url: String) -> Result(String, String) {
  let trimmed =
    raw_url
    |> string.trim
    |> strip_trailing_slash
  case uri.parse(trimmed) {
    Error(Nil) -> Error("Invalid API base URL")
    Ok(parsed) ->
      case parsed.userinfo, parsed.query, parsed.fragment {
        Some(_), _, _ -> Error("API base URL must not contain credentials")
        _, Some(_), _ | _, _, Some(_) ->
          Error("API base URL must not contain query parameters or fragments")
        None, None, None ->
          case parsed.scheme, parsed.host {
            Some("https"), Some(host) if host != "" -> Ok(trimmed)
            Some("http"), Some(host) ->
              case is_loopback_host(string.lowercase(host)) {
                True -> Ok(trimmed)
                False ->
                  Error(
                    "Refusing to send API credentials over plaintext non-loopback HTTP host: "
                    <> host,
                  )
              }
            _, _ -> Error("API base URL must use https:// or loopback http://")
          }
      }
  }
}

pub fn extract_anthropic_text(body: String) -> Result(String, String) {
  let block_decoder = {
    use kind <- decode.field("type", decode.string)
    use text <- decode.optional_field("text", "", decode.string)
    decode.success(#(kind, text))
  }
  let decoder = {
    use blocks <- decode.field("content", decode.list(block_decoder))
    decode.success(blocks)
  }
  case json.parse(body, decoder) {
    Error(err) ->
      Error("Invalid Anthropic API response: " <> string.inspect(err))
    Ok(blocks) -> {
      let text =
        blocks
        |> list.filter_map(fn(block) {
          case block {
            #("text", content) if content != "" -> Ok(content)
            _ -> Error(Nil)
          }
        })
        |> string.join("\n")
      case string.trim(text) {
        "" -> Error("Anthropic API response contained no text blocks")
        content -> Ok(content)
      }
    }
  }
}

pub fn extract_openai_text(body: String) -> Result(String, String) {
  let choice_decoder = {
    use content <- decode.subfield(["message", "content"], decode.string)
    decode.success(content)
  }
  let decoder = {
    use choices <- decode.field("choices", decode.list(choice_decoder))
    decode.success(choices)
  }
  case json.parse(body, decoder) {
    Error(err) -> Error("Invalid OpenAI API response: " <> string.inspect(err))
    Ok([first, ..]) ->
      case string.trim(first) {
        "" -> Error("OpenAI API response content was empty")
        content -> Ok(content)
      }
    Ok([]) -> Error("OpenAI API response contained no choices")
  }
}

pub fn extract_gemini_text(body: String) -> Result(String, String) {
  let part_decoder = {
    use text <- decode.optional_field("text", "", decode.string)
    decode.success(text)
  }
  let candidate_decoder = {
    use parts <- decode.subfield(
      ["content", "parts"],
      decode.list(part_decoder),
    )
    decode.success(parts)
  }
  let decoder = {
    use candidates <- decode.field("candidates", decode.list(candidate_decoder))
    decode.success(candidates)
  }
  case json.parse(body, decoder) {
    Error(err) -> Error("Invalid Gemini API response: " <> string.inspect(err))
    Ok([parts, ..]) -> {
      let text =
        parts
        |> list.filter(fn(p) { string.trim(p) != "" })
        |> string.join("\n")
      case string.trim(text) {
        "" -> Error("Gemini API response contained no text parts")
        content -> Ok(content)
      }
    }
    Ok([]) -> Error("Gemini API response contained no candidates")
  }
}

fn parse_validated_spec(
  trimmed: String,
  name: String,
  model_opt: Option(String),
) -> Result(RunnerSpec, String) {
  case name, model_opt {
    "claude", m -> Ok(ClaudeCli(model: m))
    "codex", m -> Ok(CodexCli(model: m))
    "gemini-cli", m -> Ok(GeminiCli(model: m))
    "anthropic", Some(model) ->
      Ok(AnthropicApi(model: model, api_key_env: "ANTHROPIC_API_KEY"))
    "anthropic", None ->
      Ok(AnthropicApi(
        model: default_anthropic_model,
        api_key_env: "ANTHROPIC_API_KEY",
      ))
    "openai", Some(model) ->
      Ok(OpenAiApi(
        model: model,
        api_key_env: "OPENAI_API_KEY",
        base_url: default_openai_base_url,
      ))
    "openai", None ->
      Ok(OpenAiApi(
        model: default_openai_model,
        api_key_env: "OPENAI_API_KEY",
        base_url: default_openai_base_url,
      ))
    "openai-compat", Some(model) ->
      Ok(OpenAiApi(
        model: model,
        api_key_env: "BUENZLI_OPENAI_API_KEY",
        base_url: resolve_openai_compat_base_url(),
      ))
    "openai-compat", None ->
      Error(
        "openai-compat runner requires a model name (e.g. openai-compat:qwen2.5-coder)",
      )
    "gemini", Some(model) ->
      case validate_gemini_model(model) {
        Ok(clean) -> Ok(GeminiApi(model: clean, api_key_env: "GEMINI_API_KEY"))
        Error(err) -> Error(err)
      }
    "gemini", None ->
      Ok(GeminiApi(model: default_gemini_model, api_key_env: "GEMINI_API_KEY"))
    _, _ ->
      Error(
        "Unknown runner '"
        <> trimmed
        <> "'. Supported: claude, codex, gemini-cli, anthropic:<model>, openai:<model>, openai-compat:<model>, gemini:<model>",
      )
  }
}

fn validate_optional_model(
  model_opt: Option(String),
) -> Result(Option(String), String) {
  case model_opt {
    None -> Ok(None)
    Some(model) ->
      case validate_model_id(model) {
        Ok(valid) -> Ok(Some(valid))
        Error(err) -> Error(err)
      }
  }
}

fn validate_model_id(model: String) -> Result(String, String) {
  let clean = string.trim(model)
  case
    clean == ""
    || string.starts_with(clean, "-")
    || string.contains(clean, "..")
    || !all_allowed_model_chars(clean, True)
  {
    True -> Error("Invalid model identifier: " <> model)
    False -> Ok(clean)
  }
}

fn validate_gemini_model(model: String) -> Result(String, String) {
  let clean = string.trim(model)
  case
    clean == ""
    || string.starts_with(clean, "-")
    || string.contains(clean, "..")
    || !all_allowed_model_chars(clean, False)
  {
    True -> Error("Invalid Gemini model identifier: " <> model)
    False -> Ok(clean)
  }
}

fn all_allowed_model_chars(text: String, allow_colon_slash: Bool) -> Bool {
  text
  |> string.to_utf_codepoints
  |> list.all(fn(cp) {
    let code = string.utf_codepoint_to_int(cp)
    { code >= 48 && code <= 57 }
    || { code >= 65 && code <= 90 }
    || { code >= 97 && code <= 122 }
    || code == 45
    || code == 46
    || code == 95
    || { allow_colon_slash && { code == 58 || code == 47 } }
  })
}

fn is_loopback_host(host: String) -> Bool {
  host == "127.0.0.1" || host == "localhost" || host == "::1" || host == "[::1]"
}

fn execute_cli(
  spec: RunnerSpec,
  prompt_text: String,
  cwd: String,
  timeout_ms: Int,
) -> Result(String, String) {
  case build_cli_invocation(spec, prompt_text) {
    Error(err) -> Error(err)
    Ok(#(exe, args)) ->
      case proc.run(exe, args, cwd, timeout_ms, max_cli_output_bytes) {
        Error(err) -> Error(err)
        Ok(res) ->
          case res.exit_code == 0 {
            True -> Ok(res.output)
            False ->
              Error(
                exe
                <> " exited with code "
                <> int.to_string(res.exit_code)
                <> ": "
                <> truncate_error(res.output),
              )
          }
      }
  }
}

fn execute_anthropic(
  model: String,
  key_env: String,
  prompt_text: String,
  timeout_ms: Int,
) -> Result(String, String) {
  case require_api_key(key_env) {
    Error(err) -> Error(err)
    Ok(api_key) -> {
      let payload =
        json.object([
          #("model", json.string(model)),
          #("max_tokens", json.int(4096)),
          #(
            "messages",
            json.array([prompt_text], fn(text) {
              json.object([
                #("role", json.string("user")),
                #("content", json.string(text)),
              ])
            }),
          ),
        ])
        |> json.to_string
      case
        post_json(
          default_anthropic_url,
          [
            #("x-api-key", api_key),
            #("anthropic-version", "2023-06-01"),
          ],
          payload,
          timeout_ms,
        )
      {
        Error(err) -> Error(err)
        Ok(body) -> extract_anthropic_text(body)
      }
    }
  }
}

fn execute_openai(
  model: String,
  key_env: String,
  base_url: String,
  prompt_text: String,
  timeout_ms: Int,
) -> Result(String, String) {
  case validate_api_base_url(base_url) {
    Error(err) -> Error(err)
    Ok(clean_base) -> {
      let is_loopback = string.starts_with(clean_base, "http://")
      let auth_headers = case envoy.get(key_env) {
        Ok(raw_key) ->
          case string.trim(raw_key) {
            "" ->
              case is_loopback {
                True -> Ok([])
                False ->
                  Error("Environment variable " <> key_env <> " is empty")
              }
            key -> Ok([#("authorization", "Bearer " <> key)])
          }
        Error(Nil) ->
          case is_loopback {
            True -> Ok([])
            False -> Error("Missing required environment variable: " <> key_env)
          }
      }
      case auth_headers {
        Error(err) -> Error(err)
        Ok(headers) -> {
          let payload =
            json.object([
              #("model", json.string(model)),
              #(
                "messages",
                json.array([prompt_text], fn(text) {
                  json.object([
                    #("role", json.string("user")),
                    #("content", json.string(text)),
                  ])
                }),
              ),
            ])
            |> json.to_string
          let endpoint = case string.ends_with(clean_base, "/v1") {
            True -> clean_base <> "/chat/completions"
            False -> clean_base <> "/v1/chat/completions"
          }
          case post_json(endpoint, headers, payload, timeout_ms) {
            Error(err) -> Error(err)
            Ok(body) -> extract_openai_text(body)
          }
        }
      }
    }
  }
}

fn execute_gemini(
  model: String,
  key_env: String,
  prompt_text: String,
  timeout_ms: Int,
) -> Result(String, String) {
  case validate_gemini_model(model) {
    Error(err) -> Error(err)
    Ok(clean_model) ->
      case require_api_key(key_env) {
        Error(err) -> Error(err)
        Ok(api_key) -> {
          let payload =
            json.object([
              #(
                "contents",
                json.array([prompt_text], fn(text) {
                  json.object([
                    #(
                      "parts",
                      json.array([text], fn(p) {
                        json.object([#("text", json.string(p))])
                      }),
                    ),
                  ])
                }),
              ),
            ])
            |> json.to_string
          let endpoint =
            default_gemini_base_url
            <> "/v1beta/models/"
            <> clean_model
            <> ":generateContent"
          case
            post_json(
              endpoint,
              [#("x-goog-api-key", api_key)],
              payload,
              timeout_ms,
            )
          {
            Error(err) -> Error(err)
            Ok(body) -> extract_gemini_text(body)
          }
        }
      }
  }
}

fn resolve_openai_compat_base_url() -> String {
  case envoy.get("BUENZLI_OPENAI_BASE_URL") {
    Ok(url) ->
      case string.trim(url) {
        "" -> default_openai_compat_base_url
        clean -> clean
      }
    Error(Nil) -> default_openai_compat_base_url
  }
}

fn has_env(name: String) -> Bool {
  case envoy.get(name) {
    Ok(val) -> string.trim(val) != ""
    Error(Nil) -> False
  }
}

fn require_api_key(env_name: String) -> Result(String, String) {
  case envoy.get(env_name) {
    Ok(key) ->
      case string.trim(key) {
        "" -> Error("Environment variable " <> env_name <> " is empty")
        valid -> Ok(valid)
      }
    Error(Nil) -> Error("Missing required environment variable: " <> env_name)
  }
}

fn post_json(
  url: String,
  headers: List(#(String, String)),
  body: String,
  timeout_ms: Int,
) -> Result(String, String) {
  case request.to(url) {
    Error(Nil) -> Error("Invalid API endpoint URL")
    Ok(base_req) -> {
      let req =
        base_req
        |> request.set_method(http.Post)
        |> request.set_header("content-type", "application/json")
        |> list.fold(headers, _, fn(r, h) { request.set_header(r, h.0, h.1) })
        |> request.set_body(body)
      let config =
        httpc.configure()
        |> httpc.verify_tls(True)
        |> httpc.follow_redirects(False)
        |> httpc.timeout(int.max(timeout_ms, 1000))
      case httpc.dispatch(config, req) {
        Error(err) -> Error("HTTP request failed: " <> string.inspect(err))
        Ok(resp) ->
          case resp.status >= 200 && resp.status < 300 {
            True -> {
              let body_bytes =
                resp.body
                |> bit_array.from_string
                |> bit_array.byte_size
              case body_bytes > max_cli_output_bytes {
                True -> Error("HTTP response exceeded maximum allowed size")
                False -> Ok(resp.body)
              }
            }
            False ->
              Error(
                "HTTP "
                <> int.to_string(resp.status)
                <> ": "
                <> truncate_error(resp.body),
              )
          }
      }
    }
  }
}

fn strip_trailing_slash(url: String) -> String {
  case string.ends_with(url, "/") {
    True -> strip_trailing_slash(string.drop_end(url, 1))
    False -> url
  }
}

fn truncate_error(text: String) -> String {
  let clipped = string.slice(string.trim(text), 0, 241)
  case string.length(clipped) > 240 {
    True -> string.slice(clipped, 0, 240) <> "..."
    False -> clipped
  }
}
