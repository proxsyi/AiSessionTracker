use ai_session_tracker_core::claude_cli::{MAX_BYTES, parse};
use std::io::{self, Read};

fn main() {
    let mut bytes = Vec::new();
    let usage = io::stdin()
        .take((MAX_BYTES + 1) as u64)
        .read_to_end(&mut bytes)
        .ok()
        .and_then(|_| parse(&bytes).ok());
    match usage.and_then(|value| serde_json::to_string(&value).ok()) {
        Some(json) => println!("{json}"),
        None => {
            eprintln!("Claude usage response unavailable or unrecognized");
            std::process::exit(2);
        }
    }
}
