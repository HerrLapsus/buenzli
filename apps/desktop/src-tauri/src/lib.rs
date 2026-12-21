#[tauri::command]
fn app_info() -> &'static str {
    "buenzli"
}

#[cfg_attr(mobile, tauri::mobile_entry_point)]
pub fn run() {
    tauri::Builder::default()
        .invoke_handler(tauri::generate_handler![app_info])
        .run(tauri::generate_context!())
        .expect("error while running buenzli desktop application");
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn app_info_returns_buenzli() {
        assert_eq!(app_info(), "buenzli");
    }
}
