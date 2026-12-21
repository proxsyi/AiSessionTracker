# AI Session Tracker

<p align="center">
  <img src="Resources/Icon/AppIcon.iconset/icon_128x128.png" width="112" alt="AI Session Tracker app icon">
</p>

A native macOS menu-bar app for checking Claude Code and Codex usage. The CLI preview keeps each provider's account, usage counters, and ping schedule separate.

## Which version should I use?

| Version | Status |
| --- | --- |
| [Session Tracker 0.1.7](https://github.com/proxsyi/AiSessionTracker/releases/tag/tracker-v0.1.7) | Latest published combined release. It uses the previous web sign-in flow and also shows ChatGPT usage. |
| [CLI Preview 0.2.0 beta 1](https://github.com/proxsyi/AiSessionTracker/releases/tag/cli-v0.2.0-beta.1) | This source-only preview. No public installer; live scheduled delivery and wake are not signed off. |

The standalone Claude and GPT branches are retained for history. The combined app is the project in active development.

## CLI connections

Open Settings for the original System, Claude, Codex, and Menu Bar controls. Claude and Codex each have their own General, Usage, Alerts, and App tabs. Use **System → Connections** for account setup and each provider’s **General** tab for model and schedule settings. ChatGPT web is not part of the CLI app. Each provider's **Alerts** tab can opt in to notifications, and **Usage** can opt in to local weekly history. Custom ping text and account-bound auto-start are in the provider's **General** section. **System** has optional wake support, which requires separate administrator approval and an enabled schedule. None of those features is enabled automatically.

- **Claude Code:** Install the official CLI and sign in with your Claude subscription. The app can read account limits and list models without sending a prompt.
- **Codex:** Install the official CLI and sign in with your ChatGPT subscription to read usage. Under **System → Connections → Manage ping accounts**, use **Connect Codex** to sign in to the separate local profile for scheduled pings. If the verification page rejects a device code, use **Browser sign-in (no device code)** and run the generated command, then check the connection. It can use the same subscription, but it keeps ping conversations and configuration separate from everyday Codex work.
- **Scheduled pings:** Schedule setup defaults to on, with the starter message `Reply only "OK"`. No schedule runs until you save it and the CLI account is verified. Keep paid extra usage off for Claude; Codex independently checks that credits cannot be used. They run while Session Tracker is running. Exhausted limits skip quietly. The model recommendation is a class-based estimate, not a measured savings guarantee. Physical wake-from-sleep and live delivery are not release-verified.

The CLI build does not require browser cookies or API keys. Reading usage is separate from sending pings. A ping uses subscription allowance, and the provider decides when a new usage window starts. The app cannot change a provider's billing settings; leave paid credits and auto-reload disabled for scheduled accounts.

Model pickers group the models reported by each CLI from lighter to heavier by family (Haiku, Sonnet, Opus; Luna, Terra, Sol, Astra). This is a recommendation, not a measured usage rate or automatic model selection. Each provider can save up to eight distinct daily times. **Save ping settings** changes the model, message, effort, and times without changing the verified account. Use either provider’s **Usage** tab to show newly reported limits; those display-only readings do not replace the quota checks used to send a ping.

## Build and check locally

Use macOS 13 or later with Xcode command-line tools, Rust/Cargo, Node.js/npm, and Bun. The official provider CLIs are needed for live connections, not for the fixture tests.

For the private, CLI-connected Rust developer preview, run
`./Scripts/build_rust_preview_app.sh --live-dev`. The script prints the signed
local bundle path and does not launch or install it. Without `--live-dev`, it
builds the fixture-only preview. The live developer build has its own bundle
identifier and Application Support directory; it never replaces the installed
Session Tracker. Its ad-hoc signature is for local testing, not distribution.

    (cd RustCore && cargo build --release --locked --bin ais-codex-transport)
    swift test
    (cd RustCore && cargo test --locked)
    node --test Scripts/claude-cli/ping.test.mjs
    ./Scripts/build_local_terminal.sh

The build is written to **dist/Session Tracker.app** unless you set **DIST_DIR**. Move the bundle to Applications and open it normally. The local CLI build has its own bundle ID and does not replace the published release's preferences or updater. It is signed for local testing, not a notarized distribution.

See [CLI integration status](docs/CLI_ONLY_MIGRATION.md), [acceptance checks](docs/SESSION_TRACKER_ACCEPTANCE.md), and [contributor and release rules](AGENTS.md).
