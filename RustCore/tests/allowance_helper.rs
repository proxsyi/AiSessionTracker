//! End-to-end proof for the explicit `--allowance` helper command:
//! the real `ais-codex-transport` binary against a fake local
//! app-server child. The selected account scope travels only as
//! bounded typed JSON on stdin — never in argv — and invalid
//! input is rejected before anything spawns.

use std::io::Write;
use std::path::{Path, PathBuf};
use std::process::{Command, Output, Stdio};
use std::sync::atomic::{AtomicU64, Ordering};

const FAKE_SCRIPT: &str = r#"#!/usr/bin/python3
import sys, json
mode = sys.argv[1] if len(sys.argv) > 1 else "good"
for line in sys.stdin:
    line = line.strip()
    if not line:
        continue
    req = json.loads(line)
    method = req.get("method")
    if len(sys.argv) > 3:
        with open(sys.argv[3], "a") as fh:
            fh.write(str(method) + "\n")
    if method == "initialized":
        continue
    rid = req.get("id")
    if method == "initialize":
        out = {"id": rid, "result": {}}
    elif method == "account/read":
        out = {"id": rid, "result": {"account": {"type": "chatgpt", "email": "a@b.example", "planType": "plus", "workspaceName": None}, "requiresOpenaiAuth": True}}
    elif method == "account/rateLimits/read":
        result = {"rateLimits": {
            "primary": {"usedPercent": 25, "resetsAt": 2000, "windowDurationMins": 300},
            "secondary": {"usedPercent": 60, "resetsAt": 9000, "windowDurationMins": 10080}}}
        if mode == "allowancebound":
            result["accountId"] = "acct-fixture"
        elif mode == "allowanceother":
            result["accountId"] = "acct-other-SECRET-MARKER"
        out = {"id": rid, "result": result}
    else:
        out = {"id": rid, "error": {"code": -32601, "message": "unknown method"}}
    sys.stdout.write(json.dumps(out) + "\n")
    sys.stdout.flush()
"#;

const READ_ONLY_METHODS: &str = "initialize\ninitialized\naccount/read\naccount/rateLimits/read\n";

static DIR_COUNTER: AtomicU64 = AtomicU64::new(0);

fn write_fake(tag: &str) -> PathBuf {
    loop {
        let n = DIR_COUNTER.fetch_add(1, Ordering::Relaxed);
        let dir = std::env::temp_dir().join(format!(
            "ais-allowance-e2e-{}-{tag}-{n}",
            std::process::id()
        ));
        match std::fs::create_dir(&dir) {
            Ok(()) => {
                let path = dir.join("fake-app-server");
                std::fs::write(&path, FAKE_SCRIPT).unwrap();
                #[cfg(unix)]
                {
                    use std::os::unix::fs::PermissionsExt;
                    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755))
                        .unwrap();
                }
                return path;
            }
            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => continue,
            Err(e) => panic!("create fake dir: {e}"),
        }
    }
}

fn run_allowance(fake: &Path, mode: &str, stdin_json: &str) -> (Vec<String>, Output) {
    let dir = fake.parent().unwrap();
    let dump = dir.join("env-dump");
    let methods = dir.join(format!("methods-{mode}.log"));
    let argv: Vec<String> = vec![
        "--allowance".to_string(),
        fake.display().to_string(),
        mode.to_string(),
        dump.display().to_string(),
        methods.display().to_string(),
    ];
    let mut child = Command::new(env!("CARGO_BIN_EXE_ais-codex-transport"))
        .args(&argv)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    child
        .stdin
        .as_mut()
        .unwrap()
        .write_all(stdin_json.as_bytes())
        .unwrap();
    drop(child.stdin.take());
    let output = child.wait_with_output().unwrap();
    (argv, output)
}

fn recorded_methods(fake: &Path, mode: &str) -> String {
    let path = fake.parent().unwrap().join(format!("methods-{mode}.log"));
    std::fs::read_to_string(path).unwrap_or_default()
}

fn now_unix() -> i64 {
    i64::try_from(
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_secs(),
    )
    .unwrap()
}

#[test]
fn allowance_bound_envelope_end_to_end_scope_only_on_stdin() {
    let fake = write_fake("bound");
    let before = now_unix();
    let (argv, output) = run_allowance(
        &fake,
        "allowancebound",
        r#"{"expectedAccountScope":"acct-fixture","timeoutSecs":10}"#,
    );
    let after = now_unix();

    assert!(
        argv.iter().all(|arg| !arg.contains("acct-fixture")),
        "selected scope must never appear in argv: {argv:?}"
    );
    assert!(
        output.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&output.stderr)
    );
    let stdout = String::from_utf8(output.stdout).unwrap();
    assert!(
        !stdout.contains(&fake.parent().unwrap().display().to_string()),
        "envelope must not leak local paths: {stdout}"
    );
    let envelope: serde_json::Value = serde_json::from_str(stdout.trim()).unwrap();
    assert_eq!(envelope["schemaVersion"], 1);
    assert_eq!(envelope["status"], "complete");
    assert_eq!(envelope["route"], "codex-terminal");
    assert_eq!(envelope["accountScope"], "acct-fixture");
    let rows = envelope["observations"].as_array().unwrap();
    assert_eq!(rows.len(), 2);
    assert_eq!(rows[0]["window"], "session");
    assert_eq!(rows[0]["remainingPercent"], 75.0);
    // Stamped at reply receipt: between spawn and exit of the run.
    let observed = rows[0]["observedAtUnix"].as_i64().unwrap();
    assert!(
        (before..=after).contains(&observed),
        "observedAtUnix {observed} outside receipt window {before}..={after}"
    );
    assert_eq!(recorded_methods(&fake, "allowancebound"), READ_ONLY_METHODS);
}

#[test]
fn allowance_mismatch_end_to_end_fails_closed_without_leakage() {
    let fake = write_fake("mismatch");
    let (argv, output) = run_allowance(
        &fake,
        "allowanceother",
        r#"{"expectedAccountScope":"acct-fixture","timeoutSecs":10}"#,
    );
    assert!(argv.iter().all(|arg| !arg.contains("acct-fixture")));
    assert_eq!(output.status.code(), Some(1));
    assert!(output.stdout.is_empty());
    let stderr = String::from_utf8(output.stderr).unwrap();
    assert!(
        !stderr.contains("SECRET-MARKER"),
        "stderr leaked scope: {stderr}"
    );
    assert!(
        !stderr.contains("acct-fixture"),
        "stderr leaked scope: {stderr}"
    );
    assert!(
        !stderr.contains(&fake.parent().unwrap().display().to_string()),
        "stderr leaked local path: {stderr}"
    );
    assert_eq!(recorded_methods(&fake, "allowanceother"), READ_ONLY_METHODS);
}

#[test]
fn allowance_invalid_stdin_rejected_before_spawning() {
    let cases = [
        "",
        "not json",
        r#"{"expectedAccountScope":"  ","timeoutSecs":10}"#,
        r#"{"expectedAccountScope":"acct-fixture","timeoutSecs":0}"#,
        r#"{"expectedAccountScope":"acct-fixture","timeoutSecs":301}"#,
        r#"{"expectedAccountScope":"acct-fixture","timeoutSecs":999999999}"#,
        r#"{"expectedAccountScope":"acct-fixture","timeoutSecs":"10"}"#,
        r#"{"timeoutSecs":10}"#,
        r#"{"expectedAccountScope":"acct-fixture","timeoutSecs":10,"extra":1}"#,
        r#"{"expectedAccountScope":"acct-fixture","timeoutSecs":-5}"#,
    ];
    for (index, input) in cases.iter().enumerate() {
        let fake = write_fake(&format!("invalid-{index}"));
        let mode = format!("invalid-{index}");
        let (_argv, output) = run_allowance(&fake, &mode, input);
        assert_eq!(
            output.status.code(),
            Some(2),
            "case {index} ({input:?}) must exit 2, got {:?}",
            output.status
        );
        let stderr = String::from_utf8(output.stderr).unwrap();
        assert_eq!(stderr, "invalid allowance input\n", "case {index}");
        assert!(
            !stderr.contains("acct-fixture"),
            "case {index} leaked scope"
        );
        assert_eq!(
            recorded_methods(&fake, &mode),
            "",
            "case {index}: invalid input spawned the child"
        );
    }
}
