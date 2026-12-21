import buenzli/review.{Cli, HttpApi, RunnerSource, Security}
import buenzli/runner.{
  AnthropicApi, ClaudeCli, CodexCli, GeminiApi, GeminiCli, OpenAiApi,
}
import gleam/option.{None, Some}
import gleam/string

pub fn parse_runner_specs_covers_all_supported_runners_test() {
  assert runner.parse_spec("claude") == Ok(ClaudeCli(None))
  assert runner.parse_spec("claude:opus") == Ok(ClaudeCli(Some("opus")))
  assert runner.parse_spec("codex:o3") == Ok(CodexCli(Some("o3")))
  assert runner.parse_spec("gemini-cli:2.5-pro")
    == Ok(GeminiCli(Some("2.5-pro")))
  assert runner.parse_spec("anthropic:claude-sonnet-4-20250514")
    == Ok(AnthropicApi("claude-sonnet-4-20250514", "ANTHROPIC_API_KEY"))
  assert runner.parse_spec("openai:gpt-4.1")
    == Ok(OpenAiApi("gpt-4.1", "OPENAI_API_KEY", "https://api.openai.com"))
  assert runner.parse_spec("gemini:gemini-2.5-pro")
    == Ok(GeminiApi("gemini-2.5-pro", "GEMINI_API_KEY"))
  assert case runner.parse_spec("unknown:model") {
    Error(_) -> True
    Ok(_) -> False
  }
  assert case runner.parse_spec("claude:--dangerously-skip-permissions") {
    Error(_) -> True
    Ok(_) -> False
  }
  assert case runner.parse_spec("gemini:..%2fsecret") {
    Error(_) -> True
    Ok(_) -> False
  }
}

pub fn build_cli_invocation_uses_readonly_official_flags_and_separators_test() {
  let assert Ok(#("claude", claude_args)) =
    runner.build_cli_invocation(ClaudeCli(Some("sonnet")), "-review diff")
  assert claude_args
    == [
      "--print",
      "--output-format",
      "text",
      "--permission-mode",
      "plan",
      "--model",
      "sonnet",
      "--",
      "-review diff",
    ]

  let assert Ok(#("codex", codex_args)) =
    runner.build_cli_invocation(CodexCli(None), "-review diff")
  assert codex_args == ["exec", "--sandbox", "read-only", "--", "-review diff"]

  let assert Ok(#("gemini", gemini_args)) =
    runner.build_cli_invocation(GeminiCli(Some("2.5-pro")), "-review diff")
  assert gemini_args
    == [
      "--approval-mode",
      "plan",
      "--prompt=-review diff",
      "--model",
      "2.5-pro",
    ]

  let huge = string.repeat("x", 25_000)
  assert case runner.build_cli_invocation(ClaudeCli(None), huge) {
    Error(_) -> True
    Ok(_) -> False
  }
}

pub fn validate_api_base_url_blocks_plaintext_userinfo_and_malformed_hosts_test() {
  assert runner.validate_api_base_url("https://api.openai.com/")
    == Ok("https://api.openai.com")
  assert runner.validate_api_base_url("http://127.0.0.1:11434/v1/")
    == Ok("http://127.0.0.1:11434/v1")
  assert runner.validate_api_base_url("http://localhost:4000")
    == Ok("http://localhost:4000")
  assert case runner.validate_api_base_url("http://example.com") {
    Error(_) -> True
    Ok(_) -> False
  }
  assert case runner.validate_api_base_url("http://localhost.evil.com") {
    Error(_) -> True
    Ok(_) -> False
  }
  assert case runner.validate_api_base_url("http://127.0.0.1:80@evil.com") {
    Error(_) -> True
    Ok(_) -> False
  }
  assert case
    runner.validate_api_base_url("https://user:secret@api.openai.com")
  {
    Error(msg) -> !string.contains(msg, "secret")
    Ok(_) -> False
  }
  assert case runner.validate_api_base_url("https:///empty-host") {
    Error(_) -> True
    Ok(_) -> False
  }
}

pub fn extract_provider_http_responses_test() {
  let anthropic_body =
    "{\"content\":[{\"type\":\"text\",\"text\":\"{\\\"findings\\\":[]}\"}]}"
  assert runner.extract_anthropic_text(anthropic_body)
    == Ok("{\"findings\":[]}")

  let openai_body =
    "{\"choices\":[{\"message\":{\"content\":\"{\\\"findings\\\":[]}\"}}]}"
  assert runner.extract_openai_text(openai_body) == Ok("{\"findings\":[]}")

  let gemini_body =
    "{\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"{\\\"findings\\\":[]}\"}]}}]}"
  assert runner.extract_gemini_text(gemini_body) == Ok("{\"findings\":[]}")

  assert runner.to_source(ClaudeCli(Some("opus")), Security)
    == RunnerSource(Cli("claude"), "opus", Security)
  assert runner.to_source(
      OpenAiApi("gpt-4.1", "OPENAI_API_KEY", "https://api.openai.com"),
      Security,
    )
    == RunnerSource(HttpApi("openai"), "gpt-4.1", Security)
}
