# AI Session Tracker

<p align="center">
  <img src="Resources/Icon/AppIcon.iconset/icon_128x128.png" width="112" alt="AI Session Tracker app icon">
</p>

A macOS menu-bar app for seeing AI usage limits and when they reset.

## Download

| Version | What's available |
| --- | --- |
| **[Session Tracker 0.1.7](https://github.com/proxsyi/AiSessionTracker/releases/tag/tracker-v0.1.7)** | Current signed and notarized installer for macOS 13+. Uses web sign-in and displays Claude, Codex, and ChatGPT usage. |
| **[CLI Preview 0.2.0 beta 1](https://github.com/proxsyi/AiSessionTracker/releases/tag/cli-v0.2.0-beta.1)** | Source only. The current direction for the app: Claude Code and Codex through their official CLIs. No ChatGPT web tab. |

For the installer, download **SessionTracker.app.zip**, unzip it, and move **Session Tracker.app** to Applications. The old standalone Claude Session Pinger and GPT Usage Tracker have separate historical downloads and are not in active development.

## What's new in the CLI preview?

- Claude Code and Codex show separate session and weekly usage, reset times when reported, and a matching refresh action.
- Each provider has its own model picker and daily ping schedule. Codex can use a separate local sign-in for its scheduled conversation.
- Setting up a schedule doesn't send a ping. A schedule must be saved and the account verified before it can run. Pings use subscription allowance; exhausted limits are skipped.
- The preview uses the provider CLIs, not copied browser cookies or an API key. The older 0.1.7 installer does use embedded web sign-in and stores its session in the macOS Keychain.

Local fixtures cover the preview's scheduling and account safeguards. Live scheduled delivery, wake-from-sleep, and public distribution of the CLI build are not yet verified. Leave paid extra usage and auto-reload disabled if you want to avoid overage.

## Build from source

For the preview, check out `cli-v0.2.0-beta.1` and follow its [local build instructions](https://github.com/proxsyi/AiSessionTracker/tree/cli-v0.2.0-beta.1#build-and-check-locally). The CLI build uses a separate app identity; it is not an installer or an automatic update for 0.1.7.

For the stable source on `main`, run `swift test` and `./Scripts/build_app.sh` with Xcode command-line tools and Rust/Cargo. See the [changelog](CHANGELOG.md) and [release rules](AGENTS.md).

## Uninstall

Quit Session Tracker and move it from Applications to Trash. If you enabled wake support, disable it in the app first to cancel its wake events.
