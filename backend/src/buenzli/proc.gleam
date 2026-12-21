pub type CommandOutput {
  CommandOutput(exit_code: Int, output: String)
}

@external(erlang, "buenzli_proc_ffi", "monotonic_ms")
pub fn monotonic_ms() -> Int

@external(erlang, "buenzli_proc_ffi", "halt_code")
pub fn halt(code: Int) -> Nil

@external(erlang, "buenzli_proc_ffi", "run_command")
fn ffi_run_command(
  executable: String,
  args: List(String),
  cwd: String,
  timeout_ms: Int,
  max_bytes: Int,
) -> Result(#(Int, String), String)

@external(erlang, "buenzli_proc_ffi", "run_command_stdout")
fn ffi_run_command_stdout(
  executable: String,
  args: List(String),
  cwd: String,
  timeout_ms: Int,
  max_bytes: Int,
) -> Result(#(Int, String), String)

@external(erlang, "buenzli_proc_ffi", "run_command_prefix")
fn ffi_run_command_prefix(
  executable: String,
  args: List(String),
  cwd: String,
  timeout_ms: Int,
  max_bytes: Int,
) -> Result(#(Int, String), String)

pub fn run(
  executable: String,
  args: List(String),
  cwd: String,
  timeout_ms: Int,
  max_bytes: Int,
) -> Result(CommandOutput, String) {
  wrap_result(ffi_run_command(executable, args, cwd, timeout_ms, max_bytes))
}

/// Captures stdout only (keeping child stderr out of structured JSON/diff output).
pub fn run_stdout(
  executable: String,
  args: List(String),
  cwd: String,
  timeout_ms: Int,
  max_bytes: Int,
) -> Result(CommandOutput, String) {
  wrap_result(ffi_run_command_stdout(
    executable,
    args,
    cwd,
    timeout_ms,
    max_bytes,
  ))
}

/// Captures up to `max_bytes` (truncating cleanly instead of discarding output on overflow).
pub fn run_prefix(
  executable: String,
  args: List(String),
  cwd: String,
  timeout_ms: Int,
  max_bytes: Int,
) -> Result(CommandOutput, String) {
  wrap_result(ffi_run_command_prefix(
    executable,
    args,
    cwd,
    timeout_ms,
    max_bytes,
  ))
}

fn wrap_result(
  res: Result(#(Int, String), String),
) -> Result(CommandOutput, String) {
  case res {
    Ok(#(code, output)) -> Ok(CommandOutput(exit_code: code, output: output))
    Error(err) -> Error(err)
  }
}
