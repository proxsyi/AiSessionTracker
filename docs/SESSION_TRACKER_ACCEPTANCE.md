# Session Tracker acceptance gates — signed 0.1.7 candidate

Prepared: 2026-12-13.

## Candidate and current gate status

- Candidate: `/Users/cashm/Builds/SessionTracker-0.1.7-SIWCCodex-88c16d9/Session Tracker.app`.
- Built from production source commit `88c16d9`; bundle identifier `com.proxsyi.sessiontracker`; `CFBundleShortVersionString` and `CFBundleVersion` are both `0.1.7`.
- Strict deep code-sign verification passed. Signature is Developer ID Application for Team ID `7JX38C53N8`, with hardened runtime and secure timestamp.
- Notarization has not been submitted or validated; Gatekeeper assessment has not been run. The local `NOTARY_PROFILE` setting is unset.
- No ChatGPT account sign-in, inference request, app installation or launch, Gatekeeper bypass, or public app release was performed. The signed candidate is not a live-acceptance result.
- The candidate was built from an isolated commit checkout; unrelated uncommitted Rust preview work remains preserved in the development worktree and is not part of this artifact.

## Focused code verification

- In a clean detached worktree at `88c16d9`, the selected Swift tests executed 40 cases with 0 failures: Codex OAuth 18, Responses flow 3, Responses transport 7, routing/isolation 5, Codex settings persistence 4, Claude status-line 2, and Claude settings persistence 1.
- These were fixture-based tests, not a live account or inference test. The full test suite was not run. Compilation emitted warnings in existing `CodexAllowanceEnvelopeTests.swift` and `CodexAccountPinTests.swift`; no selected test failed.

## Claude Code self-serve setup — implemented scope

- In Session Tracker Settings → App, open **Claude Code status line** and follow Anthropic's official manual setup guide. The guide also documents `/statusline` as an optional CLI setup route.[1]
- This card opens documentation only. The user configures the supported, unmodified Claude Code CLI directly; Tracker does not edit Claude Code settings, launch its CLI, read/store subscription credentials, or receive status-line output.
- The status-line command runs locally through Claude Code and may receive session data, including optional rate-limit fields. Such fields may be absent; Tracker does not infer missing values as zero.[1]
- Tracker does not import or display Claude Code status-line values. This setup adds no API key, paid inference path, or change to Tracker's existing Claude connection settings.

## One-ping live acceptance — prepared, not run

**Do not run under the current authorization.** Live acceptance requires account sign-in, one inference request that may consume ChatGPT plan allowance, and launching the candidate; all are expressly outside the current authorization. OpenAI documents the direct SIWC Responses route and its direct-inference scope; the model catalog is not proof of entitlement.[2][3] OpenAI documents app-server as a separate SIWC integration, but this candidate uses direct Responses, not app-server.[4]

### Prerequisites before the one-ping test

1. Complete the notarization and normal Gatekeeper checks below for this exact candidate. Do not bypass Gatekeeper.
2. Obtain separate, explicit owner authorization to sign in through the app and spend exactly one live inference request. Do not use a global Codex CLI identity, API key, or another account as fallback.
3. Launch only the exact signed, notarized candidate through the normal macOS path, after separate authorization to install or launch it. Snapshot current Tracker preferences and activity data before changing anything.
4. Confirm scheduled Codex pings remain disabled. Scheduling must stay disabled unless the user explicitly enables it in Settings.
5. Sign in through the app's SIWC flow, select one model from the displayed catalog, and record the exact model and one-ping message. Catalog discovery does not guarantee entitlement.
6. Keep existing notification preferences as recorded, or obtain approval before changing them. The manual exhausted-limit path should show a neutral skip without notification or retry.

### Single attempt and readback

1. Click **Test connection** exactly once. This is one manual plan inference request; do not issue an allowance preflight or retry the inference request.
2. On success, verify one successful Activity entry with the selected model, no scheduled ping, and no second inference request. The manual test uses the current draft message without persisting that draft.
3. If the provider returns the documented exhausted-limit response, verify the neutral **Skipped — limit reached** status and stop; do not retry, switch accounts, or use another billing path.[3]
4. On any other error, preserve the diagnostic status and stop without retry or fallback.
5. Read back the relevant local Activity and preference state; report whether the single request completed, was skipped, or failed. Restore only preferences changed for the test and verify the restoration.

## Notarization prerequisites for this candidate

- The existing Developer ID signature and Team ID were verified above. Apple requires correctly signed distribution software and a valid notary submission.[5]
- The owner must provision or verify a working `notarytool` Keychain profile using Apple's supported credential workflow. Set `NOTARY_PROFILE` to the profile label only; never put Apple credentials or verification codes in chat.[5][6]
- Before submission, run a non-submitting `xcrun notarytool history --keychain-profile "$NOTARY_PROFILE"` check. If the profile is missing or authentication fails, stop; if Apple reports an account/team agreement gate, the Account Holder must resolve it. Do not accept legal terms on the owner's behalf.
- Package this exact app as a ZIP with the project's `ditto` packaging flags, then submit with `xcrun notarytool submit <zip> --keychain-profile "$NOTARY_PROFILE" --wait`.[5][6]
- After Apple accepts the submission, staple the ticket to the app, validate it with `xcrun stapler validate`, assess with `spctl --assess --type execute --verbose=4`, and rerun `codesign --verify --deep --strict --verbose=2` on the exact final app. Repackage and extract-verify the stapled app before distribution.[5][6]
- Current blocker: `NOTARY_PROFILE` is unset, so access has not been checked and no notarization submission has been attempted.
- Public release is separate and not authorized: `Scripts/release_train.sh` requires a clean `main`, a configured notary profile, `gh`, and passing tests/signing/notarization/stapling/Gatekeeper/signature checks for all three app artifacts before any tag or release is published.

## Sources

[1] https://code.claude.com/docs/en/statusline — Claude Code status line
[2] https://developers.openai.com/siwc/token-sharing-open-source/models-and-inference — OpenAI SIWC models and inference
[3] https://developers.openai.com/siwc/token-sharing-open-source/preview-limitations — OpenAI SIWC preview limitations
[4] https://developers.openai.com/siwc/token-sharing-open-source/codex-app-server — OpenAI Codex app-server
[5] https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution — Apple notarizing macOS software before distribution
[6] https://developer.apple.com/documentation/security/customizing-the-notarization-workflow — Apple customizing the notarization workflow

## Source-only follow-up — Claude Code status-line ingestion (December 13, 2026)

This addendum records the feature-branch implementation on `feat/rust-usage-core` based on `0d4437f`; it is **not included** in the signed 0.1.7 candidate above and does not change its notarization, launch, or release status.

- The production Settings → App card now has an optional, user-controlled local status-line export line and a snapshot reader with explicit unavailable/current/stale per-window values. The Rust helper stores only 5-hour and 7-day rate-limit percent/reset fields with private file permissions; it makes no provider requests and does not affect the existing Claude usage path or the approved Codex app-server/terminal work.
- The app never edits Claude's status-line configuration. The user must add the copied exporter line to their existing user-owned script after it has read stdin as `input`; existing stdout/rendering remains unchanged.
- The helper writes beneath the status-line process's `$HOME/Library/Application Support/SessionTracker`; the app reads the current user's Application Support directory. Use the same macOS user and matching home directories for both, or the snapshot may not appear in Tracker.
- **Interface boundary:** Claude Code's documented status-line mechanism invokes a configured user command with JSON on stdin and displays its stdout. No separate app-readable event, file, or IPC feed is documented, so Session Tracker cannot independently subscribe to a running status-line process. Owner-initiated forwarding from the existing script is required; no OS permission can substitute for that missing interface.
- Missing/invalid windows remain unavailable, not zero. Samples are marked stale after 20 minutes or after a window reset. They are explicitly unbound from Tracker's Claude account and are not used for alerts, histories, usage decisions, or scheduled pings.
- **Local verification:** the signed app bundle and helper passed signature verification, and `Bundle` resolves the packaged helper. The synthetic helper test preserved explicit 0%, excluded unrelated fields, emitted no stdout/stderr, and verified `0700`/`0600` permissions. Rust tests passed 253/253; the 10 focused Claude status-line Swift tests passed; Rust formatting and Clippy passed with the five established lint allowances and other warnings denied.
- **Remaining boundary:** no live Claude Code session or real account was read, no user status-line script was modified, and the app was not launched; real payload/script compatibility and live-window UI remain unverified. The full Swift suite still has one unrelated source-parity failure in the untouched `Sources/GPTSessionPinger/SettingsView.swift` expectation (`TrackerActivitySettings(`). No credentials, provider sign-in, inference, scheduled/live ping, notarization, or release occurred.

[7] https://code.claude.com/docs/en/statusline — Claude Code status line contract and optional rate-limit fields

## Source-only preview builder correction — December 20, 2026

This entry applies only to `feat/rust-usage-core`; it does not replace or alter the signed 0.1.7 candidate described above, clear its notarization/Gatekeeper gates, or authorize provider operations or release.

- Code commit `17978d9c89035424b0c18b6488964bdbd6ea43fc` changes the preview builder and plist to select fixture-only `CombinedSessionTrackerRustPreview`; production `CombinedSessionTracker` and its bundle identity are unchanged. Documentation commit `96fca1ead0575378a3c1c7195b4a1c92582fb925` records the correction. The branch's local and remote HEAD match; the tracked worktree/index are clean, and the protected archive was not touched.
- The exact three-file code diff passed independent review at SHA-256 `583f23e47de831199316f951ec921c7a5b3e3d9c07fbf7b2889ddeb2ade79f7f`.
- Verification on this branch: full Swift suite passed 507 XCTest plus 6 Swift Testing tests; full Rust suite passed 369 tests across all targets; Rust format and strict all-target Clippy passed; focused `RustPreviewIsolationTests` passed 7/7; the fixture-only preview release product built; shell syntax, plist lint, and diff checks passed.
- The builder completed bundle validation, but after a separate background launch FinderInfo was reattached and strict verification of the on-disk bundle failed. No capturable window or UI action was verified. The earlier development-window check used synthetic fixtures and does not establish native MenuBarExtra acceptance.
- No live provider operation, production change/install, migration, notarization submission, or public release occurred. Six-step acceptance, production parity, live-provider authorization, v2.0 packaging/migration decisions, and release-train mapping remain open; the existing release train still requires remote app branches that are absent.

## Current-source UI recheck — December 20, 2026

This is a source-only preview acceptance update; it does not alter the signed 0.1.7 candidate above or clear any release gate.

- The project-local fixture bundle `.build/preview-ui-acceptance/20261220T141344-0500/Session Tracker (Rust Preview).app` identifies as `com.proxsyi.sessiontracker.rustpreview` and uses `CombinedSessionTrackerRustPreview`.
- `com.apple.FinderInfo` reattached to the bundle. Strict deep code-sign verification failed with the FinderInfo/resource-fork error, and `spctl --assess --type execute` rejected the bundle. No Gatekeeper bypass or security-setting change was attempted.
- A standard `/usr/bin/open -n` request returned 0, but the fresh Computer Use inventory did not list this exact bundle and exact-app capture returned no on-screen window. The launch result and all native UI/MenuBarExtra behavior remain unverified; no UI control or status-item popover was exercised.
- The earlier direct fixture executable process (PID 42759) was stopped. The installed shipping app and the separate development-window process were not interacted with.
- No live provider operation, production install/migration, or public release occurred. A normal, Gatekeeper-accepted preview launch is still required before claiming UI acceptance.
