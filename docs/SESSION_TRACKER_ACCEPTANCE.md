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
