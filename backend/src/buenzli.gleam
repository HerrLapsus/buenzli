import argv
import buenzli/cli
import buenzli/proc

pub fn app_name() -> String {
  "buenzli"
}

pub fn main() -> Nil {
  let exit_code = cli.run(argv.load().arguments)
  case exit_code {
    0 -> Nil
    code -> proc.halt(code)
  }
}
