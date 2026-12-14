use ai_session_tracker_core::{Provider, cli_ping::account_scope};
use serde_json::{Value, json};
use std::{
    fs::{self, DirBuilder},
    io::Write,
    os::unix::fs::{DirBuilderExt, PermissionsExt},
    path::PathBuf,
    process::{Command, Stdio},
    time::{SystemTime, UNIX_EPOCH},
};

// Fake executable implements only the contract needed by the transport;
// it has no network support or files from a real Codex account.
const CASSETTE: &str = r#"#!/usr/bin/python3
from pathlib import Path
import json, os, sys, time
args=sys.argv[1:]
assert os.environ.get("CODEX_HOME")==str(Path(__file__).parent/"profile")
if args == ["--version"]:
 print("codex-cli 0.166.0")
elif args == ["app-server", "-c", 'cli_auth_credentials_store="file"', "-c", 'model_provider="openai"']:
 for line in sys.stdin:
  req=json.loads(line)
  if "id" not in req: continue
  method=req["method"]
  if method=="initialize": result={}
  elif method=="account/read": result={"account":{"type":"chatgpt","email":"fixture@example.org","planType":"plus","workspaceName":None},"requiresOpenaiAuth":True}
  elif method=="account/rateLimits/read":
   exhausted=Path(__file__).with_name("exhausted").exists()
   now=int(time.time())
   result={"accountId":"fixture-account","ordinaryUsageAllowed":not exhausted,"rateLimits":{
     "primary":{"usedPercent":100 if exhausted else 10,"windowDurationMins":300,"resetsAt":now+900},
     "secondary":{"usedPercent":10,"windowDurationMins":10080,"resetsAt":now+9000},
     "credits":{"hasCredits":False,"unlimited":False}}}
  else: raise AssertionError(method)
  print(json.dumps({"id":req["id"],"result":result}),flush=True)
elif args[0]=="exec":
 assert args[-1]=="-"
 assert "--last" not in args
 assert "--ignore-user-config" in args
 assert 'cli_auth_credentials_store="file"' in args
 assert "--strict-config" in args
 assert sys.stdin.readline().rstrip()=='Reply only "OK"'
 thread="69ab3d21-507e-4d18-9011-8ab54bcb1881"
 if "resume" in args:
  assert args[-3:] == ["resume",thread,"-"]
 with Path(__file__).with_name("sent").open("a") as log:
  log.write(("resume" if "resume" in args else "first")+"\n")
 for event in [
  {"type":"thread.started","thread_id":thread},
  {"type":"turn.started"},
  {"type":"item.completed","item":{"type":"agent_message","text":"OK"}},
  {"type":"turn.completed"}
 ]: print(json.dumps(event))
else: raise AssertionError(args)
"#;

#[test]
fn account_locked_first_and_resume_are_single_attempt_with_quiet_quota_skip() {
    let root = std::env::temp_dir()
        .canonicalize()
        .unwrap()
        .join(format!("tracker-cli-send-fixture-{}", std::process::id()));
    struct Cleanup(PathBuf);
    impl Drop for Cleanup {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }
    let _cleanup = Cleanup(root.clone());
    DirBuilder::new().mode(0o700).create(&root).unwrap();
    let work = root.join("empty");
    let ledger = root.join("ledger");
    let cli = root.join("codex");
    let profile = root.join("profile");
    DirBuilder::new().mode(0o700).create(&profile).unwrap();
    // Unrelated host instructions must not take part in the ping.
    fs::create_dir(root.join(".codex")).unwrap();
    fs::write(root.join(".codex/AGENTS.md"), b"fixture only").unwrap();
    DirBuilder::new().mode(0o700).create(&work).unwrap();
    DirBuilder::new().mode(0o700).create(&ledger).unwrap();
    fs::write(&cli, CASSETTE).unwrap();
    fs::set_permissions(&cli, fs::Permissions::from_mode(0o700)).unwrap();
    let now = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_secs();
    let scope = account_scope(Provider::Codex, "fixture-account").unwrap();
    let other = account_scope(Provider::Codex, "wrong-account").unwrap();
    let attempt = |scheduled_at, account: &str| {
        let mut child = Command::new(env!("CARGO_BIN_EXE_ais-codex-cli-ping"))
            .args([&cli, &work, &ledger])
            .env("HOME", &root)
            .env("CODEX_HOME", &profile)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()
            .unwrap();
        let request = json!({"acknowledged_live_ping":true, "scheduled_at":scheduled_at,
            "account_scope":account, "model":"fixture"});
        child
            .stdin
            .take()
            .unwrap()
            .write_all(serde_json::to_string(&request).unwrap().as_bytes())
            .unwrap();
        let output = child.wait_with_output().unwrap();
        assert!(output.status.success());
        serde_json::from_slice::<Value>(&output.stdout).unwrap()["status"]
            .as_str()
            .unwrap()
            .to_owned()
    };

    let missing_profile = Command::new(env!("CARGO_BIN_EXE_ais-codex-cli-ping"))
        .arg("--inspect")
        .arg(&cli)
        .env("HOME", &root)
        .env_remove("CODEX_HOME")
        .output()
        .unwrap();
    assert_eq!(
        serde_json::from_slice::<Value>(&missing_profile.stdout).unwrap()["status"],
        "blocked_setup"
    );
    fs::write(
        profile.join("AGENTS.md"),
        b"private profile must stay empty",
    )
    .unwrap();
    assert_eq!(attempt(now - 3, scope.as_str()), "blocked_instructions");
    fs::remove_file(profile.join("AGENTS.md")).unwrap();
    assert_eq!(attempt(now - 3, other.as_str()), "blocked_account");
    assert_eq!(attempt(now - 3, scope.as_str()), "delivered");
    assert_eq!(attempt(now - 3, scope.as_str()), "already_attempted");
    assert_eq!(attempt(now - 2, scope.as_str()), "delivered");
    fs::write(root.join("exhausted"), b"1").unwrap();
    assert_eq!(attempt(now - 1, scope.as_str()), "skipped_limit");
    assert_eq!(
        fs::read_to_string(root.join("sent")).unwrap(),
        "first\nresume\n"
    );
}
