//! End-to-end proof for the explicit account-pin helper commands:
//! `--observe-account` (observation only, labeled unconfirmed) and
//! `--confirm-pin` (pure; needs every shown field plus the human
//! flag), against a fake local app-server child.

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
    with open(sys.argv[2], "a") as fh:
        fh.write(str(method) + "\n")
    if method == "initialized":
        continue
    rid = req.get("id")
    if method == "initialize":
        out = {"id": rid, "result": {}}
    elif method == "account/read":
        if mode == "apikey":
            account = {"type": "apiKey"}
        elif mode == "usagebased":
            account = {"type": "chatgpt", "email": "a@b.example", "planType": "self_serve_business_usage_based", "workspaceName": None}
        else:
            account = {"type": "chatgpt", "email": "a@b.example", "planType": "plus", "workspaceName": "Team A"}
        out = {"id": rid, "result": {"account": account, "requiresOpenaiAuth": True}}
    elif method == "account/rateLimits/read":
        result = {"rateLimits": {
            "primary": {"usedPercent": 25, "resetsAt": 2000, "windowDurationMins": 300}}}
        if mode != "noid":
            result["accountId"] = "acct-other" if mode == "other" else "acct-fixture"
        out = {"id": rid, "result": result}
    else:
        out = {"id": rid, "error": {"code": -32601, "message": "unknown method"}}
    sys.stdout.write(json.dumps(out) + "\n")
    sys.stdout.flush()
"#;

static DIR_COUNTER: AtomicU64 = AtomicU64::new(0);

fn write_fake(tag: &str) -> PathBuf {
    loop {
        let n = DIR_COUNTER.fetch_add(1, Ordering::Relaxed);
        let dir =
            std::env::temp_dir().join(format!("ais-pin-e2e-{}-{tag}-{n}", std::process::id()));
        match std::fs::create_dir(&dir) {
            Ok(()) => {
                let path = dir.join("fake-app-server");
                std::fs::write(&path, FAKE_SCRIPT).unwrap();
                use std::os::unix::fs::PermissionsExt;
                std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
                return path;
            }
            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => continue,
            Err(e) => panic!("create fake dir: {e}"),
        }
    }
}

fn run(args: &[String], stdin_json: &str) -> Output {
    let mut child = Command::new(env!("CARGO_BIN_EXE_ais-codex-transport"))
        .args(args)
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
    child.wait_with_output().unwrap()
}

fn observe(fake: &Path, mode: &str, stdin_json: &str) -> (Output, String) {
    let log = fake.parent().unwrap().join(format!("methods-{mode}.log"));
    let args = vec![
        "--observe-account".to_string(),
        fake.display().to_string(),
        mode.to_string(),
        log.display().to_string(),
    ];
    let output = run(&args, stdin_json);
    (output, std::fs::read_to_string(log).unwrap_or_default())
}

fn confirm(stdin_json: &str) -> Output {
    run(&["--confirm-pin".to_string()], stdin_json)
}

#[test]
fn observe_prints_id_and_identity_labeled_unconfirmed_with_read_only_methods() {
    let fake = write_fake("ok");
    let (output, methods) = observe(&fake, "good", r#"{"timeoutSecs":10}"#);
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    let value: serde_json::Value =
        serde_json::from_str(String::from_utf8(output.stdout).unwrap().trim()).unwrap();
    assert_eq!(value["status"], "unconfirmedObservation");
    assert_eq!(value["confirmed"], false);
    assert!(
        value["notice"]
            .as_str()
            .unwrap()
            .starts_with("unconfirmed -- requires a human")
    );
    assert_eq!(value["accountId"], "acct-fixture");
    assert_eq!(value["email"], "a@b.example");
    assert_eq!(value["workspaceName"], "Team A");
    assert_eq!(value["planType"], "plus");
    assert!(value.get("accountScope").is_none());
    assert!(value.get("observations").is_none());
    assert_eq!(
        methods,
        "initialize\ninitialized\naccount/read\naccount/rateLimits/read\n"
    );
}

#[test]
fn observe_fails_closed_without_account_id_or_subscription() {
    for mode in ["noid", "apikey", "usagebased"] {
        let fake = write_fake(mode);
        let (output, methods) = observe(&fake, mode, r#"{"timeoutSecs":10}"#);
        assert_eq!(output.status.code(), Some(1), "{mode}");
        assert!(output.stdout.is_empty(), "{mode}");
        if mode != "noid" {
            assert!(
                !methods.contains("rateLimits"),
                "{mode}: auth must be proven before any rate-limit read"
            );
        }
    }
}

#[test]
fn observe_rejects_invalid_stdin_before_spawning() {
    for bad in [
        "",
        "nope",
        r#"{"timeoutSecs":0}"#,
        r#"{"timeoutSecs":301}"#,
        r#"{"timeoutSecs":10,"expectedAccountScope":"x"}"#,
        r#"{}"#,
    ] {
        let fake = write_fake("bad");
        let (output, methods) = observe(&fake, "bad", bad);
        assert_eq!(output.status.code(), Some(2), "{bad}");
        assert!(methods.is_empty(), "{bad}: nothing may spawn");
    }
}

#[test]
fn confirm_pin_needs_every_shown_field_and_the_human_flag() {
    let ok = confirm(
        r#"{"accountId":"acct-fixture","email":"a@b.example","workspaceName":"Team A","planType":"plus","humanConfirmed":true}"#,
    );
    assert!(
        ok.status.success(),
        "{}",
        String::from_utf8_lossy(&ok.stderr)
    );
    let value: serde_json::Value =
        serde_json::from_str(String::from_utf8(ok.stdout).unwrap().trim()).unwrap();
    assert_eq!(value["status"], "confirmedPin");
    assert_eq!(value["expectedAccountScope"], "acct-fixture");
    assert_eq!(value["confirmedIdentity"]["email"], "a@b.example");

    for bad in [
        r#"{"accountId":"acct-fixture","email":"a@b.example","workspaceName":"Team A","planType":"plus","humanConfirmed":false}"#,
        r#"{"accountId":"acct-fixture","humanConfirmed":true}"#,
        r#"{"accountId":"acct-fixture","email":"a@b.example","planType":"plus","humanConfirmed":true}"#,
        r#"{"accountId":"acct-fixture","email":"","workspaceName":null,"planType":"plus","humanConfirmed":true}"#,
    ] {
        let output = confirm(bad);
        assert!(!output.status.success(), "{bad}");
        assert!(output.stdout.is_empty(), "{bad}");
        let stderr = String::from_utf8(output.stderr).unwrap();
        assert!(
            !stderr.contains("acct-fixture") && !stderr.contains("a@b.example"),
            "{stderr}"
        );
    }
}
