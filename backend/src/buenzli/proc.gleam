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

pub fn run(
  executable: String,
  args: List(String),
  cwd: String,
  timeout_ms: Int,
  max_bytes: Int,
) -> Result(CommandOutput, String) {
  case ffi_run_command(executable, args, cwd, timeout_ms, max_bytes) {
    Ok(#(code, output)) -> Ok(CommandOutput(exit_code: code, output: output))
    Error(err) -> Error(err)
  }
}
