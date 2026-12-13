use serde_json::Value;
use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{SystemTime, UNIX_EPOCH};

static NEXT_SCRATCH_HOME: AtomicU64 = AtomicU64::new(0);

fn run_export(home: &PathBuf, input: &str) -> std::process::Output {
    let mut child = Command::new(env!("CARGO_BIN_EXE_ais-claude-statusline"))
        .arg("--export")
        .env_clear()
        .env("HOME", home)
        .env("ANTHROPIC_API_KEY", "credential-sentinel-must-not-persist")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .expect("status-line exporter launches");
    child
        .stdin
        .take()
        .expect("stdin pipe")
        .write_all(input.as_bytes())
        .expect("write fixture input");
    child.wait_with_output().expect("wait for exporter")
}

fn scratch_home() -> PathBuf {
    let stamp = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .expect("clock after epoch")
        .as_nanos();
    let sequence = NEXT_SCRATCH_HOME.fetch_add(1, Ordering::Relaxed);
    let path = std::env::temp_dir().join(format!(
        "claude-statusline-test-{}-{stamp}-{sequence}",
        std::process::id()
    ));
    fs::create_dir(&path).expect("create scratch home");
    path
}

#[test]
fn scratch_homes_are_unique_under_concurrent_calls() {
    let workers = 64;
    let barrier = std::sync::Arc::new(std::sync::Barrier::new(workers));
    let handles = (0..workers)
        .map(|_| {
            let barrier = std::sync::Arc::clone(&barrier);
            std::thread::spawn(move || {
                barrier.wait();
                scratch_home()
            })
        })
        .collect::<Vec<_>>();
    let paths = handles
        .into_iter()
        .map(|worker| worker.join().expect("scratch home worker"))
        .collect::<Vec<_>>();
    let unique = paths.iter().collect::<std::collections::HashSet<_>>();
    for path in &unique {
        let _ = fs::remove_dir_all(path);
    }
    assert_eq!(
        unique.len(),
        paths.len(),
        "scratch home paths must not collide: {paths:?}"
    );
}

fn snapshot_path(home: &Path) -> PathBuf {
    home.join("Library/Application Support/SessionTracker/ClaudeCodeStatusLine/rate-limits.json")
}

#[test]
fn export_persists_only_subscription_windows_and_does_not_echo_statusline_input() {
    let home = scratch_home();
    let input = r#"{
      "session_id":"private-session-sentinel",
      "cwd":"/private/worktree",
      "model":{"id":"private-model"},
      "rate_limits":{
        "five_hour":{"used_percentage":31.5,"resets_at":1900000100},
        "seven_day":{"used_percentage":62,"resets_at":1900600000},
        "spend_limit":{"used_percentage":99,"resets_at":1900000200}
      }
    }"#;

    let output = run_export(&home, input);
    assert!(output.status.success(), "export should succeed");
    assert!(
        output.stdout.is_empty(),
        "export must not alter status-line output"
    );
    assert!(output.stderr.is_empty(), "successful export is silent");

    let file = snapshot_path(&home);
    let bytes = fs::read(&file).expect("snapshot written");
    let snapshot: Value = serde_json::from_slice(&bytes).expect("valid snapshot JSON");
    assert_eq!(snapshot["schemaVersion"], 1);
    assert!(snapshot["observedAtUnix"].as_i64().is_some());
    assert_eq!(snapshot["rateLimits"]["fiveHour"]["usedPercentage"], 31.5);
    assert_eq!(
        snapshot["rateLimits"]["fiveHour"]["resetsAtUnix"],
        1_900_000_100
    );
    assert_eq!(snapshot["rateLimits"]["sevenDay"]["usedPercentage"], 62.0);
    assert!(snapshot["rateLimits"].get("spendLimit").is_none());
    assert_eq!(snapshot.as_object().unwrap().len(), 3);
    assert_eq!(snapshot["rateLimits"].as_object().unwrap().len(), 2);
    let rendered = String::from_utf8(bytes).expect("utf-8 snapshot");
    for private in [
        "private-session-sentinel",
        "/private/worktree",
        "private-model",
        "ANTHROPIC_API_KEY",
    ] {
        assert!(
            !rendered.contains(private),
            "private field persisted: {private}"
        );
    }
    let _ = fs::remove_dir_all(home);
}

#[test]
fn absent_or_invalid_subscription_windows_do_not_replace_a_previous_snapshot() {
    let home = scratch_home();
    let valid = r#"{"rate_limits":{"five_hour":{"used_percentage":40,"resets_at":1900000100}}}"#;
    let first = run_export(&home, valid);
    assert!(first.status.success());
    let file = snapshot_path(&home);
    let prior = fs::read(&file).expect("initial snapshot written");

    for (input, should_succeed) in [
        (r#"{"session_id":"not persisted"}"#, true),
        (
            r#"{"rate_limits":{"five_hour":{"used_percentage":101,"resets_at":1900000100},"spend_limit":{"used_percentage":20}}}"#,
            true,
        ),
        ("not json", false),
    ] {
        let output = run_export(&home, input);
        assert_eq!(output.status.success(), should_succeed);
        assert!(
            output.stdout.is_empty(),
            "export must not emit payload data"
        );
        assert!(!String::from_utf8_lossy(&output.stderr).contains("not persisted"));
        assert_eq!(fs::read(&file).expect("prior snapshot retained"), prior);
    }
    let _ = fs::remove_dir_all(home);
}

#[cfg(unix)]
#[test]
fn snapshot_directory_and_file_are_private_to_the_user() {
    use std::os::unix::fs::PermissionsExt;

    let home = scratch_home();
    let input = r#"{"rate_limits":{"seven_day":{"used_percentage":12,"resets_at":1900600000}}}"#;
    let output = run_export(&home, input);
    assert!(output.status.success());
    let file = snapshot_path(&home);
    let directory = file.parent().expect("snapshot directory");
    assert_eq!(
        fs::metadata(directory).unwrap().permissions().mode() & 0o7777,
        0o700
    );
    assert_eq!(
        fs::metadata(&file).unwrap().permissions().mode() & 0o7777,
        0o600
    );
    let _ = fs::remove_dir_all(home);
}
