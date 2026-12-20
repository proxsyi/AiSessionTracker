use serde_json::{Value, json};
use std::io::Write;
use std::process::{Command, Output, Stdio};

fn run(payload: &Value) -> Output {
    let mut child = Command::new(env!("CARGO_BIN_EXE_ais-claude-usage"))
        .arg("--usage-identity")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    child
        .stdin
        .take()
        .unwrap()
        .write_all(payload.to_string().as_bytes())
        .unwrap();
    child.wait_with_output().unwrap()
}

#[test]
fn usage_identity_mode_returns_bound_usage_and_rejects_unverified_envelopes() {
    let valid = json!({
        "schema": 1,
        "accountScope": "a28d1210-f5dd-417a-b11f-e2e6db98442d",
        "windows": ["Current session: 35% used"]
    });
    let output = run(&valid);
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    let parsed: Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(
        parsed["account_scope"],
        "a28d1210-f5dd-417a-b11f-e2e6db98442d"
    );
    assert_eq!(parsed["usage"]["session"]["used_percent"], 35);

    for invalid in [
        json!({"schema": 1, "windows": ["Current session: 35% used"]}),
        json!({"schema": 1, "accountScope": "not-an-id", "windows": ["Current session: 35% used"]}),
        json!({"schema": 1, "accountScope": "a28d1210-f5dd-417a-b11f-e2e6db98442d",
              "windows": ["Current session: 35% used"], "toolFree": true}),
    ] {
        let rejected = run(&invalid);
        assert!(!rejected.status.success(), "accepted: {invalid}");
    }
}
