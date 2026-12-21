import gleam/io

pub fn app_name() -> String {
  "buenzli"
}

pub fn main() -> Nil {
  io.println(app_name() <> " backend ready")
}
