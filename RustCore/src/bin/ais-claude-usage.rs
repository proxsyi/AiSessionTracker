use ai_session_tracker_core::claude_cli::{
    MAX_BYTES, parse, parse_ping_readiness, parse_usage_identity,
};
use std::io::{self, Read};

fn main() {
    let mut bytes = Vec::new();
    let args: Vec<_> = std::env::args_os().skip(1).collect();
    let output = io::stdin()
        .take((MAX_BYTES + 1) as u64)
        .read_to_end(&mut bytes)
        .ok()
        .and_then(|_| match args.as_slice() {
            [] => serde_json::to_string(&parse(&bytes).ok()?).ok(),
            [mode] if mode == "--usage-identity" => {
                serde_json::to_string(&parse_usage_identity(&bytes).ok()?).ok()
            }
            [mode] if mode == "--ping-readiness" => {
                serde_json::to_string(&parse_ping_readiness(&bytes).ok()?).ok()
            }
            _ => None,
        });
    match output {
        Some(json) => println!("{json}"),
        None => {
            eprintln!("Claude usage response unavailable or unrecognized");
            std::process::exit(2);
        }
    }
}
