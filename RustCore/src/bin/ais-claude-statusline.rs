use ai_session_tracker_core::claude::{RateLimits, StatusWindow};
use serde_json::{Map, Value, json};
use std::fs::{self, OpenOptions};
use std::io::{Read, Write};
use std::path::PathBuf;
use std::time::{SystemTime, UNIX_EPOCH};

const MAX_INPUT_BYTES: usize = 64 * 1024;
const SNAPSHOT_DIRECTORY: &str = "ClaudeCodeStatusLine";
const SNAPSHOT_FILE: &str = "rate-limits.json";

fn now_unix() -> Result<i64, &'static str> {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .ok()
        .and_then(|elapsed| i64::try_from(elapsed.as_secs()).ok())
        .ok_or("clock unavailable")
}

fn snapshot_path() -> Result<PathBuf, &'static str> {
    let home = std::env::var_os("HOME")
        .filter(|value| !value.is_empty())
        .ok_or("home unavailable")?;
    Ok(PathBuf::from(home)
        .join("Library/Application Support/SessionTracker")
        .join(SNAPSHOT_DIRECTORY)
        .join(SNAPSHOT_FILE))
}

fn read_bounded_stdin() -> Result<String, &'static str> {
    let mut bytes = Vec::new();
    std::io::stdin()
        .take((MAX_INPUT_BYTES + 1) as u64)
        .read_to_end(&mut bytes)
        .map_err(|_| "invalid status-line input")?;
    if bytes.len() > MAX_INPUT_BYTES {
        return Err("invalid status-line input");
    }
    String::from_utf8(bytes).map_err(|_| "invalid status-line input")
}

fn window_value(window: Option<StatusWindow>) -> Option<Value> {
    let window = window?;
    let used = window.used_percentage;
    if !used.is_finite() || !(0.0..=100.0).contains(&used) {
        return None;
    }
    let resets_at = window.resets_at.filter(|value| *value >= 0);
    Some(json!({
        "usedPercentage": used,
        "resetsAtUnix": resets_at,
    }))
}

fn write_snapshot(path: &PathBuf, bytes: &[u8]) -> Result<(), &'static str> {
    let parent = path.parent().ok_or("snapshot unavailable")?;
    fs::create_dir_all(parent).map_err(|_| "snapshot unavailable")?;

    #[cfg(unix)]
    {
        use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
        fs::set_permissions(parent, fs::Permissions::from_mode(0o700))
            .map_err(|_| "snapshot unavailable")?;
        let stamp = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map_err(|_| "clock unavailable")?
            .as_nanos();
        let temporary = parent.join(format!(".rate-limits-{}-{stamp}.tmp", std::process::id()));
        let result = (|| {
            let mut file = OpenOptions::new()
                .write(true)
                .create_new(true)
                .mode(0o600)
                .open(&temporary)
                .map_err(|_| "snapshot unavailable")?;
            file.write_all(bytes).map_err(|_| "snapshot unavailable")?;
            file.sync_all().map_err(|_| "snapshot unavailable")?;
            drop(file);
            fs::rename(&temporary, path).map_err(|_| "snapshot unavailable")?;
            Ok(())
        })();
        if result.is_err() {
            let _ = fs::remove_file(&temporary);
        }
        result
    }

    #[cfg(not(unix))]
    {
        let temporary = parent.join(format!(".rate-limits-{}.tmp", std::process::id()));
        fs::write(&temporary, bytes).map_err(|_| "snapshot unavailable")?;
        fs::rename(&temporary, path).map_err(|_| "snapshot unavailable")
    }
}

fn export(input: &str) -> Result<(), &'static str> {
    let limits = RateLimits::from_status_line_json(input).ok_or("invalid status-line input")?;
    let mut windows = Map::new();
    if let Some(window) = window_value(limits.five_hour) {
        windows.insert("fiveHour".to_owned(), window);
    }
    if let Some(window) = window_value(limits.seven_day) {
        windows.insert("sevenDay".to_owned(), window);
    }

    // An absent rate_limits object or unsupported/missing windows is not zero
    // usage. Preserve the last valid sample so the app can label it stale.
    if windows.is_empty() {
        return Ok(());
    }

    let snapshot = json!({
        "schemaVersion": 1,
        "observedAtUnix": now_unix()?,
        "rateLimits": windows,
    });
    let bytes = serde_json::to_vec(&snapshot).map_err(|_| "snapshot unavailable")?;
    write_snapshot(&snapshot_path()?, &bytes)
}

fn run() -> Result<(), &'static str> {
    if std::env::args().nth(1).as_deref() != Some("--export") || std::env::args().count() != 2 {
        return Err("usage: ais-claude-statusline --export");
    }
    export(&read_bounded_stdin()?)
}

fn main() {
    if let Err(message) = run() {
        eprintln!("{message}");
        std::process::exit(2);
    }
}
