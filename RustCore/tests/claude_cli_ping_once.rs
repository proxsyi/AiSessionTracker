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
import json, os, sys
from pathlib import Path
here = Path(__file__).parent
assert Path(sys.argv[2]) == here / "claude"
assert os.environ.get("USER") == "scheduled-fixture-user"
assert "ANTHROPIC_API_KEY" not in os.environ
assert "UNRELATED_FIXTURE" not in os.environ
scope = "a28d1210-f5dd-417a-b11f-e2e6db98442d"
session = "dadd9d3a-ffbb-4cc9-8259-1104dd89aaf2"
if sys.argv[1] == "ping-check":
    week = 100 if (here / "exhausted").exists() else 12
    print(json.dumps({"schema":1, "accountScope":scope, "toolFree":True,
      "windows":["Current session: 0% used", f"Current week (all models): {week}% used"]}))
elif sys.argv[1] in ("ping-send", "ping-send-profile"):
    request = json.load(sys.stdin)
    assert request["accountScope"] == scope
    if sys.argv[1] == "ping-send-profile":
        assert os.environ.get("CLAUDE_CONFIG_DIR") == str(here / "profile")
        assert "creditsOffConfirmed" not in request
    else:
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
    attempt_with_profile(root, slot, account, confirmation, false)
}

fn attempt_with_profile(
    root: &Path,
    slot: u64,
    account: &str,
    confirmation: &str,
    profile: bool,
) -> String {
    let mut command = Command::new(env!("CARGO_BIN_EXE_ais-claude-cli-ping"));
    command
        .env_clear()
        .env("USER", "scheduled-fixture-user")
        .env("ANTHROPIC_API_KEY", "fake-key-never-allowed")
        .env("UNRELATED_FIXTURE", "not-allowed");
    if profile {
        command.env("CLAUDE_CONFIG_DIR", root.join("profile"));
    }
    let mut child = command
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
    let root = setup("legacy");
    let _cleanup = Cleanup(root.clone());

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

struct Cleanup(std::path::PathBuf);
impl Drop for Cleanup {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

fn setup(kind: &str) -> std::path::PathBuf {
    let root = std::env::temp_dir().canonicalize().unwrap().join(format!(
        "tracker-claude-send-fixture-{}-{kind}",
        std::process::id()
    ));
    DirBuilder::new().mode(0o700).create(&root).unwrap();
    for name in ["empty", "ledger", "profile"] {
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
    root
}

#[test]
fn scheduled_profile_preserves_host_user_but_not_api_keys() {
    let root = setup("profile");
    let _cleanup = Cleanup(root.clone());
    let now = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_secs();
    assert_eq!(
        attempt_with_profile(&root, now, SCOPE, OTHER, true),
        "delivered"
    );
    assert_eq!(
        attempt_with_profile(&root, now, SCOPE, OTHER, true),
        "already_attempted"
    );
    assert_eq!(fs::read_to_string(root.join("sent")).unwrap(), "first\n");
}
