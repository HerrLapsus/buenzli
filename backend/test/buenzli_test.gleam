import buenzli
import buenzli/review.{Blocker, Finding, Nit}
import gleeunit

pub fn main() -> Nil {
  gleeunit.main()
}

pub fn app_name_test() {
  assert buenzli.app_name() == "buenzli"
}

pub fn severity_label_test() {
  assert review.severity_label(Nit) == "nit"
  assert review.severity_label(Blocker) == "blocker"
}

pub fn is_blocking_test() {
  let nit = Finding("src/main.gleam", 12, Nit, "Prefer a pipeline here")
  let blocker = Finding("src/auth.gleam", 42, Blocker, "Missing token check")

  assert review.is_blocking(nit) == False
  assert review.is_blocking(blocker) == True
}
