# AI Session Tracker

<p align="center">
  <img src="Resources/Icon/AppIcon.iconset/icon_128x128.png" width="112" alt="AI Session Tracker app icon">
</p>

A native macOS menu-bar app for checking AI usage limits and session reset times.

## Download

**[Session Tracker 0.1.7](https://github.com/proxsyi/AiSessionTracker/releases/tag/tracker-v0.1.7)** is the latest published combined release. Download **SessionTracker.app.zip** from that release, unzip it, and move **Session Tracker.app** to Applications. It runs on macOS 13 or later.

Use the versioned link above rather than the repository's **Latest** badge. Older standalone products have separate tags and downloads.

## Released version and current development

| Version | What to expect |
| --- | --- |
| **Published 0.1.7** | Claude, Codex, and ChatGPT usage, optional Claude/Codex schedules, and manual ChatGPT pings. Uses the app's web sign-in flow. |
| **[CLI development build](https://github.com/proxsyi/AiSessionTracker/tree/feat/session-pinger-appserver)** | Reads Claude Code and Codex usage through the installed CLIs. Includes separate, opt-in schedules in a local development build. Live scheduled delivery and public distribution are not release-verified. |

The standalone Claude Session Pinger and GPT Usage Tracker branches are retained for history. The combined app is the focus of current development.

## Sign-in and privacy

The published version uses its own embedded sign-in, not cookies from Safari or Chrome. It stores web session credentials in the macOS Keychain. Sign out in the app to clear its saved session. Changes to the providers' web interfaces can interrupt reporting or sign-in.

Usage readings do not prove a new allowance window has started. A ping sends a real message and consumes allowance; the provider decides whether a new window starts. Leave paid usage credits and automatic reload disabled if you use schedules and want to avoid overage.

The CLI development build uses official provider sign-in and does not require browser cookies or API keys. See the [development branch](https://github.com/proxsyi/AiSessionTracker/tree/feat/session-pinger-appserver) for current setup, testing, and limitations.

## Develop from main

Requires Xcode command-line tools and Rust/Cargo.

    swift test
    ./Scripts/build_app.sh

The combined app is written to **dist/Session Tracker.app**. See the [changelog](CHANGELOG.md) and [release rules](AGENTS.md). Public releases require Developer ID signing and Apple notarization.

## Uninstall

Quit Session Tracker and move it from Applications to Trash. If you enabled wake support, turn it off in the app first so it cancels its own wake events.
