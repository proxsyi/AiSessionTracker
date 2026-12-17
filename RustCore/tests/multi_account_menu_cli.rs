//! End-to-end proof that the multi-account menu CLI entry point behaves
//! exactly like its unit-tested pure functions when invoked as a real
//! child process over stdin/stdout — this is the actual preview menu
//! entry point, not just the library call.

use std::io::Write;
use std::process::{Command, Stdio};

fn run(input: &str) -> (i32, String, String) {
    let mut child = Command::new(env!("CARGO_BIN_EXE_ais-multi-account-menu"))
        .arg("--fixture-menu")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .expect("spawn ais-multi-account-menu");
    child
        .stdin
        .take()
        .unwrap()
        .write_all(input.as_bytes())
        .unwrap();
    let output = child.wait_with_output().unwrap();
    (
        output.status.code().unwrap_or(-1),
        String::from_utf8(output.stdout).unwrap(),
        String::from_utf8(output.stderr).unwrap(),
    )
}

#[test]
fn process_entry_point_combines_two_accounts_and_keeps_resets_independent() {
    let input = serde_json::json!({
        "schemaVersion": 1,
        "provider": "claude",
        "selection": {"kind": "combined"},
        "accounts": [
            {"id": "claude:a", "label": "Work", "authState": "signedIn"},
            {"id": "claude:b", "label": "Personal", "authState": "signedIn"}
        ],
        "readings": [
            {"accountId": "claude:a", "window": "fiveHour", "scope": "claude:five_hour:v1",
             "usedPercent": 10.0, "totalCapacity": 100.0, "resetsAtUnix": 1000,
             "freshness": "fresh", "refreshFailed": false},
            {"accountId": "claude:b", "window": "fiveHour", "scope": "claude:five_hour:v1",
             "usedPercent": 50.0, "totalCapacity": 300.0, "resetsAtUnix": 2000,
             "freshness": "fresh", "refreshFailed": false},
            {"accountId": "claude:a", "window": "weekly", "scope": "claude:weekly:v1",
             "usedPercent": 20.0, "totalCapacity": null, "resetsAtUnix": 9000,
             "freshness": "fresh", "refreshFailed": false}
        ]
    })
    .to_string();

    let (code, stdout, stderr) = run(&input);
    assert_eq!(code, 0, "stderr: {stderr}");
    let result: serde_json::Value = serde_json::from_str(stdout.trim()).unwrap();

    // Weighted: (10*100 + 50*300)/400 = 40.
    assert_eq!(result["fiveHour"]["value"]["state"], "full");
    assert_eq!(result["fiveHour"]["value"]["usedPercent"], 40.0);
    assert_eq!(result["fiveHour"]["value"]["method"], "weighted");
    assert_eq!(
        result["fiveHour"]["accountResetTimes"][0]["resetsAtUnix"],
        1000
    );
    assert_eq!(
        result["fiveHour"]["accountResetTimes"][1]["resetsAtUnix"],
        2000
    );

    // Only one account reported weekly: partial coverage, not zero.
    assert_eq!(result["weekly"]["value"]["state"], "partial");
    assert_eq!(result["weekly"]["value"]["usedPercent"], 20.0);
    assert_eq!(result["weekly"]["value"]["covered"], 1);
    assert_eq!(result["weekly"]["value"]["total"], 2);
}

/// A failed-refresh reading is excluded the same way a stale one is:
/// partial coverage with a named reason, never silently folded into
/// zero, and never blocking the other account's own fresh reading.
#[test]
fn process_entry_point_excludes_a_failed_account_refresh_with_partial_coverage() {
    let input = serde_json::json!({
        "schemaVersion": 1,
        "provider": "codex",
        "selection": {"kind": "combined"},
        "accounts": [
            {"id": "codex:a", "label": "Work", "authState": "signedIn"},
            {"id": "codex:b", "label": "Personal", "authState": "signedIn"}
        ],
        "readings": [
            {"accountId": "codex:a", "window": "fiveHour", "scope": "codex:five_hour:v1",
             "usedPercent": 30.0, "totalCapacity": null, "resetsAtUnix": 1000,
             "freshness": "fresh", "refreshFailed": false},
            {"accountId": "codex:b", "window": "fiveHour", "scope": "codex:five_hour:v1",
             "usedPercent": 999.0, "totalCapacity": null, "resetsAtUnix": 2000,
             "freshness": "fresh", "refreshFailed": true}
        ]
    })
    .to_string();

    let (code, stdout, stderr) = run(&input);
    assert_eq!(code, 0, "stderr: {stderr}");
    let result: serde_json::Value = serde_json::from_str(stdout.trim()).unwrap();

    assert_eq!(result["fiveHour"]["value"]["state"], "partial");
    assert_eq!(result["fiveHour"]["value"]["usedPercent"], 30.0);
    assert_eq!(result["fiveHour"]["value"]["covered"], 1);
    assert_eq!(result["fiveHour"]["value"]["total"], 2);
    assert!(
        result["fiveHour"]["excluded"]
            .as_array()
            .unwrap()
            .iter()
            .any(|e| e["accountId"] == "codex:b" && e["reason"] == "refreshFailed"),
        "the failed account must be named with reason refreshFailed, not silently dropped: {:?}",
        result["fiveHour"]["excluded"]
    );
    // codex:a's own reset time must still be reported independently of
    // codex:b's failure.
    assert_eq!(
        result["fiveHour"]["accountResetTimes"][0]["resetsAtUnix"],
        1000
    );
}

#[test]
fn process_entry_point_fails_closed_on_malformed_input_without_panicking() {
    let (code, stdout, stderr) = run("{not valid json");
    assert_eq!(code, 2);
    assert!(stdout.is_empty());
    assert!(!stderr.is_empty());
}

#[test]
fn process_entry_point_rejects_missing_argument() {
    let output = Command::new(env!("CARGO_BIN_EXE_ais-multi-account-menu"))
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .output()
        .unwrap();
    assert_eq!(output.status.code(), Some(2));
}

#[test]
fn process_entry_point_accounts_mode_flags_duplicate_identity() {
    let input = serde_json::json!({
        "schemaVersion": 1,
        "accounts": [
            {"id": "claude:a", "provider": "claude", "label": "Work", "email": "me@example.com",
             "workspaceId": null, "workspaceDisplayName": null, "authState": "signedIn", "scheduleOwner": "a-sched"},
            {"id": "claude:b", "provider": "claude", "label": "Also me", "email": "me@example.com",
             "workspaceId": null, "workspaceDisplayName": null, "authState": "stub", "scheduleOwner": "b-sched"}
        ]
    })
    .to_string();
    let mut child = Command::new(env!("CARGO_BIN_EXE_ais-multi-account-menu"))
        .arg("--fixture-accounts")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    child
        .stdin
        .take()
        .unwrap()
        .write_all(input.as_bytes())
        .unwrap();
    let output = child.wait_with_output().unwrap();
    assert_eq!(output.status.code(), Some(0));
    let result: serde_json::Value =
        serde_json::from_str(String::from_utf8(output.stdout).unwrap().trim()).unwrap();
    assert_eq!(result["results"][0]["accepted"], true);
    assert_eq!(result["results"][1]["accepted"], false);
    assert_eq!(result["results"][1]["reason"], "duplicateIdentity");
}

#[test]
fn process_entry_point_migrate_mode_never_reassigns_schedule_owner() {
    let input = serde_json::json!({
        "schemaVersion": 1,
        "provider": "claude",
        "email": "solo@example.com",
        "workspaceDisplayName": null,
        "scheduleOwner": "pre-existing-claude-schedule-owner",
        "signedIn": true
    })
    .to_string();
    let mut child = Command::new(env!("CARGO_BIN_EXE_ais-multi-account-menu"))
        .arg("--fixture-migrate")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    child
        .stdin
        .take()
        .unwrap()
        .write_all(input.as_bytes())
        .unwrap();
    let output = child.wait_with_output().unwrap();
    assert_eq!(output.status.code(), Some(0));
    let result: serde_json::Value =
        serde_json::from_str(String::from_utf8(output.stdout).unwrap().trim()).unwrap();
    assert_eq!(
        result["scheduleOwner"],
        "pre-existing-claude-schedule-owner"
    );
    assert_eq!(result["lastRefreshUnix"], serde_json::Value::Null);
}

/// Focused disposable-profile acceptance test: a full offline
/// add → migrate → "restart" → provider-separation flow against the real
/// `--fixture-store` process boundary, using only disposable in-memory
/// JSON (no file is written; nothing here is a fixture asset the repo
/// tracks). Every step spawns a fresh process, so "restart" here means
/// exactly what it would mean for the real preview: the only thing
/// carried forward between steps is the JSON `store` value itself.
#[test]
fn disposable_profile_acceptance_add_migrate_restart_and_provider_separation() {
    fn run_store(mode_input: &serde_json::Value) -> serde_json::Value {
        let mut child = Command::new(env!("CARGO_BIN_EXE_ais-multi-account-menu"))
            .arg("--fixture-store")
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .unwrap();
        child
            .stdin
            .take()
            .unwrap()
            .write_all(mode_input.to_string().as_bytes())
            .unwrap();
        let output = child.wait_with_output().unwrap();
        assert_eq!(
            output.status.code(),
            Some(0),
            "stderr: {}",
            String::from_utf8_lossy(&output.stderr)
        );
        serde_json::from_str(String::from_utf8(output.stdout).unwrap().trim()).unwrap()
    }

    let empty_store = serde_json::json!({"schemaVersion": 1, "profiles": [], "selections": [], "migratedProviders": []});

    // Step 1: one-time legacy migration for Claude only.
    let step1 = run_store(&serde_json::json!({
        "schemaVersion": 1, "store": empty_store,
        "operation": {"kind": "migrateOnce", "provider": "claude", "email": "owner@example.com",
            "workspaceDisplayName": "Acme", "scheduleOwner": "pre-existing-claude-schedule-owner", "signedIn": true}
    }));
    assert_eq!(step1["ok"], true);
    assert_eq!(step1["outcome"]["kind"], "migrated");
    let after_migrate_claude = step1["store"].clone();
    assert_eq!(
        after_migrate_claude["profiles"].as_array().unwrap().len(),
        1
    );

    // Step 2 ("restart"): a disposable second signed-in Claude profile is
    // added to the store produced by step 1 — a genuinely fresh process,
    // fed only the prior JSON value, exactly like reading a persisted
    // file back in after a relaunch.
    let step2 = run_store(&serde_json::json!({
        "schemaVersion": 1, "store": after_migrate_claude,
        "operation": {"kind": "addProfile", "profile": {
            "id": "claude:second", "provider": "claude", "label": "Second (disposable)",
            "email": "second@example.com", "workspaceId": null, "workspaceDisplayName": null,
            "authState": "signedIn", "scheduleOwner": "claude-second-schedule",
            "lastRefreshUnix": null, "lastRefreshFailed": false
        }}
    }));
    assert_eq!(step2["ok"], true);
    let after_second_claude = step2["store"].clone();
    assert_eq!(after_second_claude["profiles"].as_array().unwrap().len(), 2);

    // Step 3: select Combined for Claude.
    let step3 = run_store(&serde_json::json!({
        "schemaVersion": 1, "store": after_second_claude,
        "operation": {"kind": "setSelection", "provider": "claude", "tag": "::combined::"}
    }));
    let after_claude_selection = step3["store"].clone();

    // Step 4 (provider separation): migrate Codex independently. Claude's
    // two profiles, Claude's selection, and Claude's migration marker
    // must all be untouched by a Codex-only operation.
    let step4 = run_store(&serde_json::json!({
        "schemaVersion": 1, "store": after_claude_selection,
        "operation": {"kind": "migrateOnce", "provider": "codex", "email": "codex-owner@example.com",
            "workspaceDisplayName": null, "scheduleOwner": "pre-existing-codex-schedule-owner", "signedIn": true}
    }));
    assert_eq!(step4["ok"], true);
    assert_eq!(step4["outcome"]["kind"], "migrated");
    let final_store = step4["store"].clone();

    let profiles = final_store["profiles"].as_array().unwrap();
    assert_eq!(
        profiles.len(),
        3,
        "both Claude profiles plus the new Codex profile"
    );
    let claude_profiles: Vec<_> = profiles
        .iter()
        .filter(|p| p["provider"] == "claude")
        .collect();
    let codex_profiles: Vec<_> = profiles
        .iter()
        .filter(|p| p["provider"] == "codex")
        .collect();
    assert_eq!(
        claude_profiles.len(),
        2,
        "Codex migration never touched Claude's profiles"
    );
    assert_eq!(codex_profiles.len(), 1);
    assert_eq!(
        codex_profiles[0]["scheduleOwner"],
        "pre-existing-codex-schedule-owner"
    );
    assert!(
        claude_profiles
            .iter()
            .any(|p| p["id"] == "claude:migrated-default"
                && p["scheduleOwner"] == "pre-existing-claude-schedule-owner"),
        "Claude's migrated schedule owner survived every later Codex-only step"
    );

    let selections = final_store["selections"].as_array().unwrap();
    let claude_selection = selections
        .iter()
        .find(|s| s["provider"] == "claude")
        .unwrap();
    assert_eq!(
        claude_selection["tag"], "::combined::",
        "Claude's selection survived the Codex migration step"
    );
    assert!(
        selections.iter().all(|s| s["provider"] != "codex"),
        "migrating Codex never auto-set a Codex selection"
    );

    let migrated = final_store["migratedProviders"].as_array().unwrap();
    assert!(migrated.iter().any(|p| p == "claude"));
    assert!(migrated.iter().any(|p| p == "codex"));

    // "Restart" once more and re-run the already-applied Claude migration:
    // idempotent, never a duplicate profile, never retriggered.
    let replay = run_store(&serde_json::json!({
        "schemaVersion": 1, "store": final_store,
        "operation": {"kind": "migrateOnce", "provider": "claude", "email": "owner@example.com",
            "workspaceDisplayName": "Acme", "scheduleOwner": "pre-existing-claude-schedule-owner", "signedIn": true}
    }));
    assert_eq!(replay["outcome"]["kind"], "alreadyMigrated");
    assert_eq!(
        replay["store"]["profiles"].as_array().unwrap().len(),
        3,
        "replaying an already-applied migration after a simulated restart adds nothing"
    );
}
