//! End-to-end offline proof of the persistent interactive-login CLI
//! against a fake local app-server. No network, real account, or allowance use.

use std::io::{BufRead, BufReader, Write};
use std::path::PathBuf;
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Duration, Instant};

const FAKE_SCRIPT: &str = r##"#!/usr/bin/python3
import json, os, sys, time
with open(sys.argv[1], "w") as out:
    out.write(json.dumps({
        "pid": os.getpid(),
        "codexHome": os.environ.get("CODEX_HOME"),
        "homePresent": "HOME" in os.environ,
        "openaiKeyPresent": "OPENAI_API_KEY" in os.environ,
        "sentinelPresent": "AI_SESSION_TRACKER_SECRET_MARKER" in os.environ,
    }))
mode = sys.argv[3] if len(sys.argv) > 3 else "success"
for line in sys.stdin:
    req = json.loads(line)
    method = req.get("method")
    with open(sys.argv[2], "a") as out:
        out.write(str(os.getpid()) + " " + str(method) + "\n")
    if method == "initialized":
        continue
    if method == "initialize":
        if mode == "create-home":
            os.makedirs(os.environ["CODEX_HOME"], exist_ok=True)
        out = {"id": req["id"], "result": {}}
    elif method == "account/login/start":
        out = {"id": req["id"], "result": {"type": "chatgptDeviceCode", "loginId": "login-42", "userCode": "ABCD-EFGH", "verificationUrl": "https://auth.openai.com/codex/device"}}
    elif method == "account/read":
        out = {"id": req["id"], "result": {"account": {"type": "chatgpt", "email": "fixture@example.com", "planType": "plus", "workspaceName": None}, "requiresOpenaiAuth": True}}
    elif method == "account/rateLimits/read":
        result = {"rateLimits": {}}
        if mode != "no-account-id":
            result["accountId"] = "acct-fixture"
        out = {"id": req["id"], "result": result}
    else:
        sys.exit(30)
    sys.stdout.write(json.dumps(out) + "\n")
    sys.stdout.flush()
    if method == "account/login/start":
        if mode == "pending":
            time.sleep(60)
        else:
            time.sleep(0.5)
            sys.stdout.write(json.dumps({"method": "account/login/completed", "params": {"success": True, "loginId": "login-42"}}) + "\n")
            sys.stdout.flush()
"##;

static COUNTER: AtomicU64 = AtomicU64::new(0);

struct Fixture {
    root: PathBuf,
    fake: PathBuf,
    codex_home: PathBuf,
    env_record: PathBuf,
    methods_record: PathBuf,
}

impl Fixture {
    fn new() -> Self {
        let n = COUNTER.fetch_add(1, Ordering::Relaxed);
        let root =
            std::env::temp_dir().join(format!("ais-device-login-e2e-{}-{n}", std::process::id()));
        std::fs::create_dir(&root).unwrap();
        let fake = root.join("fake-app-server");
        let codex_home = root.join("isolated-codex-home");
        std::fs::create_dir(&codex_home).unwrap();
        let env_record = root.join("child-env.txt");
        let methods_record = root.join("child-methods.txt");
        std::fs::write(&fake, FAKE_SCRIPT).unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(&fake, std::fs::Permissions::from_mode(0o755)).unwrap();
        }
        Self {
            root,
            fake,
            codex_home,
            env_record,
            methods_record,
        }
    }
}

fn login_command(fixture: &Fixture, mode: &str, timeout_secs: &str) -> Command {
    let mut command = Command::new(env!("CARGO_BIN_EXE_ais-codex-transport"));
    command
        .arg("--device-code-login")
        .arg(&fixture.fake)
        .arg(timeout_secs)
        .arg(&fixture.env_record)
        .arg(&fixture.methods_record)
        .arg(mode)
        .env("CODEX_HOME", &fixture.codex_home)
        .env("OPENAI_API_KEY", "must-not-reach-child")
        .env("AI_SESSION_TRACKER_SECRET_MARKER", "must-not-reach-child")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    command
}

#[test]
fn helper_streams_login_code_then_verifies_account_on_same_persistent_session() {
    let fixture = Fixture::new();
    let mut child = login_command(&fixture, "success", "20").spawn().unwrap();
    let stdout = child.stdout.take().unwrap();
    let mut reader = BufReader::new(stdout);

    let mut started = String::new();
    reader.read_line(&mut started).unwrap();
    let started: serde_json::Value = serde_json::from_str(started.trim()).unwrap();
    assert_eq!(started["event"], "loginStarted");
    assert_eq!(started["userCode"], "ABCD-EFGH");
    assert_eq!(
        started["verificationUrl"],
        "https://auth.openai.com/codex/device"
    );
    assert!(
        child.try_wait().unwrap().is_none(),
        "helper must retain the session while login is pending"
    );

    let mut completed = String::new();
    reader.read_line(&mut completed).unwrap();
    let completed: serde_json::Value = serde_json::from_str(completed.trim()).unwrap();
    assert_eq!(completed["event"], "loginCompleted");
    assert_eq!(completed["planType"], "plus");
    assert_eq!(completed["usageBasedBilling"], false);
    assert!(completed.get("accountObservation").is_none());
    assert!(
        reader.fill_buf().unwrap().is_empty(),
        "expected exactly two protocol events"
    );

    let output = child.wait_with_output().unwrap();
    assert!(
        output.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&output.stderr)
    );
    let child_env: serde_json::Value =
        serde_json::from_str(&std::fs::read_to_string(&fixture.env_record).unwrap()).unwrap();
    assert_eq!(
        child_env["codexHome"],
        fixture.codex_home.to_string_lossy().as_ref()
    );
    assert_eq!(child_env["homePresent"], false);
    assert_eq!(child_env["openaiKeyPresent"], false);
    assert_eq!(child_env["sentinelPresent"], false);
    let recorded_methods = std::fs::read_to_string(&fixture.methods_record).unwrap();
    let rows: Vec<_> = recorded_methods.lines().collect();
    assert_eq!(
        rows.len(),
        4,
        "all protocol calls must use the same fake child"
    );
    let pids: std::collections::HashSet<_> = rows
        .iter()
        .map(|row| row.split_once(' ').unwrap().0)
        .collect();
    assert_eq!(
        pids.len(),
        1,
        "login lifecycle must retain one app-server process"
    );
    assert_eq!(
        rows.iter()
            .map(|row| row.split_once(' ').unwrap().1)
            .collect::<Vec<_>>(),
        [
            "initialize",
            "initialized",
            "account/login/start",
            "account/read"
        ]
    );
    assert!(!String::from_utf8_lossy(&output.stderr).contains("fixture@example.com"));
    assert!(fixture.root.is_dir());
}

fn preview_login_command(fixture: &Fixture, mode: &str) -> Command {
    let mut command = Command::new(env!("CARGO_BIN_EXE_ais-codex-transport"));
    command
        .arg("--preview-device-code-login")
        .arg(&fixture.fake)
        .arg("20")
        .arg(&fixture.env_record)
        .arg(&fixture.methods_record)
        .arg(mode)
        .env("CODEX_HOME", &fixture.codex_home)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    command
}

#[test]
fn preview_login_returns_an_unconfirmed_identity_observation() {
    let fixture = Fixture::new();
    let mut child = preview_login_command(&fixture, "success").spawn().unwrap();
    let stdout = child.stdout.take().unwrap();
    let mut reader = BufReader::new(stdout);

    let mut started = String::new();
    let started_bytes = reader.read_line(&mut started).unwrap();
    assert!(started_bytes > 0, "expected loginStarted event");
    let started: serde_json::Value = serde_json::from_str(started.trim()).unwrap();
    assert_eq!(started["event"], "loginStarted");

    let mut completed = String::new();
    reader.read_line(&mut completed).unwrap();
    let completed: serde_json::Value = serde_json::from_str(completed.trim()).unwrap();
    assert_eq!(completed["event"], "loginCompleted");
    assert_eq!(
        completed["accountObservation"]["status"],
        "unconfirmedObservation"
    );
    assert_eq!(completed["accountObservation"]["confirmed"], false);
    assert_eq!(completed["accountObservation"]["accountId"], "acct-fixture");
    assert_eq!(
        completed["accountObservation"]["email"],
        "fixture@example.com"
    );
    assert_eq!(completed["accountObservation"]["planType"], "plus");
    assert_eq!(
        completed["accountObservation"]["notice"],
        "unconfirmed -- requires a human to confirm this is the intended account before it can be pinned."
    );
    drop(reader);

    let output = child.wait_with_output().unwrap();
    assert!(
        output.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&output.stderr)
    );
    let methods = std::fs::read_to_string(&fixture.methods_record).unwrap();
    let rows: Vec<_> = methods.lines().collect();
    assert_eq!(
        rows.iter()
            .map(|row| row.split_once(' ').unwrap().1)
            .collect::<Vec<_>>(),
        [
            "initialize",
            "initialized",
            "account/login/start",
            "account/read",
            "account/rateLimits/read"
        ]
    );
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert!(!stderr.contains("fixture@example.com"));
    assert!(!stderr.contains("acct-fixture"));
}

#[test]
fn preview_login_fails_closed_when_rate_limits_omits_account_id() {
    let fixture = Fixture::new();
    let mut child = preview_login_command(&fixture, "no-account-id")
        .spawn()
        .unwrap();
    let stdout = child.stdout.take().unwrap();
    let mut reader = BufReader::new(stdout);

    let mut started = String::new();
    reader.read_line(&mut started).unwrap();
    let started: serde_json::Value = serde_json::from_str(started.trim()).unwrap();
    assert_eq!(started["event"], "loginStarted");

    let mut completed = String::new();
    let completed_bytes = reader.read_line(&mut completed).unwrap();
    assert_eq!(
        completed_bytes, 0,
        "unbound identity must not complete login"
    );
    drop(reader);

    let output = child.wait_with_output().unwrap();
    assert!(!output.status.success());
    assert_eq!(
        String::from_utf8(output.stderr).unwrap(),
        "account verification failed\n"
    );
    let methods = std::fs::read_to_string(&fixture.methods_record).unwrap();
    assert!(methods.contains("account/rateLimits/read"));
}

#[cfg(unix)]
fn process_is_alive(pid: u64) -> bool {
    Command::new("/bin/kill")
        .args(["-0", &pid.to_string()])
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .is_ok_and(|status| status.success())
}

#[cfg(unix)]
fn force_kill_process(pid: u64) {
    let _ = Command::new("/bin/kill")
        .args(["-9", &pid.to_string()])
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status();
}

#[cfg(unix)]
#[test]
fn helper_stdin_eof_cancels_and_reaps_the_pending_app_server_child() {
    let fixture = Fixture::new();
    let started_at = Instant::now();
    let mut child = login_command(&fixture, "pending", "10").spawn().unwrap();
    let stdout = child.stdout.take().unwrap();
    let mut reader = BufReader::new(stdout);
    let mut started = String::new();
    reader.read_line(&mut started).unwrap();
    let started: serde_json::Value = serde_json::from_str(started.trim()).unwrap();
    assert_eq!(started["event"], "loginStarted");

    let child_env: serde_json::Value =
        serde_json::from_str(&std::fs::read_to_string(&fixture.env_record).unwrap()).unwrap();
    let app_server_pid = child_env["pid"].as_u64().unwrap();
    drop(child.stdin.take());
    drop(reader);

    let output = child.wait_with_output().unwrap();
    let elapsed = started_at.elapsed();
    let child_alive = process_is_alive(app_server_pid);
    if child_alive {
        force_kill_process(app_server_pid);
    }

    assert!(
        output.status.success(),
        "stdin EOF should be a clean cancellation: {}",
        String::from_utf8_lossy(&output.stderr)
    );
    assert!(
        elapsed < Duration::from_secs(2),
        "EOF cancellation took {elapsed:?}"
    );
    assert!(
        !child_alive,
        "pending app-server process survived stdin EOF cancellation"
    );
}

#[cfg(unix)]
#[test]
fn helper_cancel_event_quickly_reaps_the_pending_app_server_child() {
    let fixture = Fixture::new();
    let started_at = Instant::now();
    let mut child = login_command(&fixture, "pending", "10").spawn().unwrap();
    let stdout = child.stdout.take().unwrap();
    let mut reader = BufReader::new(stdout);
    let mut started = String::new();
    reader.read_line(&mut started).unwrap();
    let started: serde_json::Value = serde_json::from_str(started.trim()).unwrap();
    assert_eq!(started["event"], "loginStarted");

    let child_env: serde_json::Value =
        serde_json::from_str(&std::fs::read_to_string(&fixture.env_record).unwrap()).unwrap();
    let app_server_pid = child_env["pid"].as_u64().unwrap();
    let mut stdin = child.stdin.take().unwrap();
    stdin.write_all(b"cancel\n").unwrap();
    drop(stdin);
    drop(reader);

    let output = child.wait_with_output().unwrap();
    let elapsed = started_at.elapsed();
    let child_alive = process_is_alive(app_server_pid);
    if child_alive {
        force_kill_process(app_server_pid);
    }

    assert!(
        output.status.success(),
        "cancellation should be a clean exit: {}",
        String::from_utf8_lossy(&output.stderr)
    );
    assert!(elapsed < Duration::from_secs(2), "cancel took {elapsed:?}");
    assert!(
        !child_alive,
        "pending app-server process survived cancellation"
    );
}

#[test]
fn login_mode_requires_explicit_isolated_codex_home_before_spawning() {
    let fixture = Fixture::new();
    let child = Command::new(env!("CARGO_BIN_EXE_ais-codex-transport"))
        .arg("--device-code-login")
        .arg(&fixture.fake)
        .arg("20")
        .arg(&fixture.env_record)
        .env_clear()
        .env("PATH", "/usr/bin:/bin:/opt/homebrew/bin")
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    let output = child.wait_with_output().unwrap();
    assert_eq!(output.status.code(), Some(2));
    assert!(output.stdout.is_empty());
    assert_eq!(
        String::from_utf8(output.stderr).unwrap(),
        "isolated Codex profile required\n"
    );
    assert!(
        !fixture.env_record.exists(),
        "app-server must not spawn without CODEX_HOME"
    );
}

#[test]
fn preview_login_allows_codex_to_create_a_missing_isolated_profile_home() {
    let fixture = Fixture::new();
    std::fs::remove_dir(&fixture.codex_home).unwrap();

    let mut child = preview_login_command(&fixture, "create-home")
        .spawn()
        .unwrap();
    let stdout = child.stdout.take().unwrap();
    let mut reader = BufReader::new(stdout);
    let mut started = String::new();
    let started_bytes = reader.read_line(&mut started).unwrap();
    if started_bytes == 0 {
        drop(reader);
        let output = child.wait_with_output().unwrap();
        panic!(
            "expected loginStarted, got status {} and stderr: {}",
            output.status,
            String::from_utf8_lossy(&output.stderr)
        );
    }
    let started: serde_json::Value = serde_json::from_str(started.trim()).unwrap();
    assert_eq!(started["event"], "loginStarted");

    let mut completed = String::new();
    let completed_bytes = reader.read_line(&mut completed).unwrap();
    assert!(completed_bytes > 0, "expected loginCompleted event");
    let completed: serde_json::Value = serde_json::from_str(completed.trim()).unwrap();
    assert_eq!(completed["event"], "loginCompleted");
    drop(reader);

    let output = child.wait_with_output().unwrap();
    assert!(
        output.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&output.stderr)
    );
    assert!(fixture.codex_home.is_dir());
}
