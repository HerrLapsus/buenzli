import buenzli
import gleeunit

pub fn main() -> Nil {
  gleeunit.main()
}

pub fn app_name_test() {
  assert buenzli.app_name() == "buenzli"
}
