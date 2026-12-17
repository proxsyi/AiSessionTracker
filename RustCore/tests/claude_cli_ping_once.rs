use serde_json::{Value, json};
use std::{
    fs::{self, DirBuilder},
    io::Write,
    os::unix::fs::{DirBuilderExt, PermissionsExt},
    path::Path,
    process::{Command, Stdio},
    time::{SystemTime, UNIX_EPOCH},
};

const SCOPE: &str = "a28d1210-f5dd-417a-b11f-e2e6db98442d";
const OTHER: &str = "a28d1210-f5dd-417a-b11f-e2e6db98442e";
const CASSETTE: &str = r#"#!/usr/bin/python3
import json, sys
from pathlib import Path
here = Path(__file__).parent
assert Path(sys.argv[2]) == here / "claude"
scope = "a28d1210-f5dd-417a-b11f-e2e6db98442d"
session = "dadd9d3a-ffbb-4cc9-8259-1104dd89aaf2"
if sys.argv[1] == "ping-check":
    week = 100 if (here / "exhausted").exists() else 12
    print(json.dumps({"schema":1, "accountScope":scope, "toolFree":True,
      "windows":["Current session: 0% used", f"Current week (all models): {week}% used"]}))
elif sys.argv[1] == "ping-send":
    request = json.load(sys.stdin)
    assert request["accountScope"] == scope
    assert request["creditsOffConfirmed"] is True
    assert request["workspace"] == str(here / "empty")
    assert request["model"] == "claude-sonnet-5-20261203"
    chosen = request["sessionId"]
    assert chosen in [None, session]
    with (here / "sent").open("a") as log:
        log.write(("first" if chosen is None else "resume") + "\n")
    print(json.dumps({"status":"delivered","sessionId":session}))
else:
    raise AssertionError(sys.argv)
"#;

fn attempt(root: &Path, slot: u64, account: &str, confirmation: &str) -> String {
    let mut child = Command::new(env!("CARGO_BIN_EXE_ais-claude-cli-ping"))
        .args(["ais-claude-cli", "claude", "empty", "ledger"].map(|name| root.join(name)))
        .env("HOME", root)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .unwrap();
    let request = json!({
        "scheduled_at":slot,"account_scope":account,"confirmed_credits_off_for":confirmation,
        "acknowledged_live_ping":true,"model":"claude-sonnet-5-20261203","effort":"low"
    });
    child
        .stdin
        .take()
        .unwrap()
        .write_all(request.to_string().as_bytes())
        .unwrap();
    let output = child.wait_with_output().unwrap();
    assert!(output.status.success());
    serde_json::from_slice::<Value>(&output.stdout).unwrap()["status"]
        .as_str()
        .unwrap()
        .to_owned()
}

#[test]
fn same_account_only_no_duplicate_resume_and_quiet_limit() {
    let root = std::env::temp_dir().canonicalize().unwrap().join(format!(
        "tracker-claude-send-fixture-{}",
        std::process::id()
    ));
    struct Cleanup(std::path::PathBuf);
    impl Drop for Cleanup {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }
    let _cleanup = Cleanup(root.clone());
    DirBuilder::new().mode(0o700).create(&root).unwrap();
    for name in ["empty", "ledger"] {
        DirBuilder::new()
            .mode(0o700)
            .create(root.join(name))
            .unwrap();
    }
    fs::write(root.join("ais-claude-cli"), CASSETTE).unwrap();
    fs::set_permissions(
        root.join("ais-claude-cli"),
        fs::Permissions::from_mode(0o700),
    )
    .unwrap();
    let now = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_secs();

    assert_eq!(attempt(&root, now - 4, SCOPE, OTHER), "blocked_billing");
    assert_eq!(attempt(&root, now - 4, OTHER, OTHER), "blocked_account");
    assert_eq!(attempt(&root, now - 4, SCOPE, SCOPE), "delivered");
    assert_eq!(attempt(&root, now - 4, SCOPE, SCOPE), "already_attempted");
    assert_eq!(attempt(&root, now - 3, SCOPE, SCOPE), "delivered");
    fs::write(root.join("exhausted"), b"1").unwrap();
    assert_eq!(attempt(&root, now - 2, SCOPE, SCOPE), "skipped_limit");
    assert_eq!(
        fs::read_to_string(root.join("sent")).unwrap(),
        "first\nresume\n"
    );
}
