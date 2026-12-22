# Session Tracker

Session Tracker is a macOS menu-bar app for tracking Claude Code and Codex usage across multiple accounts. See how much of your five-hour and weekly limits you’ve used, when they reset, and when your next scheduled ping will run.

## Install

1. Download `SessionTracker.app.zip` from the [latest stable GitHub release](https://github.com/proxsyi/AiSessionTracker/releases/latest).
2. Unzip it, move **Session Tracker** to **Applications**, and open it. The app lives in the macOS menu bar.
3. Install the official [Claude Code CLI](https://code.claude.com/docs/en/quickstart) or [Codex CLI](https://developers.openai.com/codex/cli/) for each provider you want to connect.

Requires an Apple silicon Mac running macOS 13 or later. Claude Code and Codex are both supported in the same app. ChatGPT web tracking and standalone provider apps are no longer part of this release.

## Connect an account

1. Click the menu-bar icon and choose **Settings**.
2. Select **Claude** or **Codex**, then open **General → Add Profile**.
3. Complete the provider’s own CLI sign-in. Repeat to add another account.

Open the menu-bar popup to see usage and reset times for each account. Reading usage does not send a ping. Session Tracker keeps its profile storage separate from your regular CLI sessions.

## Customize the menu bar

In **Settings → Menu Bar**, choose **5 hours** or **7 days** for each provider. Pick a specific account, use the first signed-in account, or select **Show combined usage**. Combined usage averages verified readings across all signed-in accounts for that provider; it shows no total when a reading is missing. By default, the menu bar shows **100%** when every signed-in account for that provider reaches its verified weekly limit, even with the five-hour window selected.

## Schedule pings and alerts

- In **Claude or Codex → General → Session Pinger**, choose the model and effort for each connected provider. The shared schedule starts with 5 a.m., 10 a.m., 3 p.m., and 8 p.m. in your local time. Verify your profiles, choose models, then **Save** to activate it. Turn **Schedule pings** off before saving to keep it inactive.
- Pings use your provider’s allowance. Review paid extra usage and auto-reload in your provider account; Session Tracker does not change billing settings.
- In each provider’s **Alerts** tab, manage notifications and thresholds. Five-hour and weekly usage, ping, and service alerts default to on; macOS notification permission still applies.
- **System** contains Launch at Login and Wake Support. Launch at Login defaults to on when you first open an installed copy; you can turn it off there. Wake Support requires administrator approval. Quit older copies and disable their wake support before enabling it here.

Claude scheduled delivery, wake from sleep, and Launch at Login have not been verified end to end.

## Screenshots

<p>
  <img src="docs/screenshots/session-pinger-settings.png" alt="Session Pinger with the four default times" width="390">
  <img src="docs/screenshots/menu-bar-settings.png" alt="Menu Bar settings for Claude and Codex" width="390">
</p>

## Upgrade

Quit the old version before opening the replacement. If you installed the first 0.2.0 build, download and replace it manually: the version number is unchanged. Sign in again through the official CLI if you used an older web-based build. Session Tracker does not copy prior web logins, development profiles, or provider credentials into a clean installation.

## Build from source

Install Xcode Command Line Tools, Rust/Cargo, Node.js/npm, and Bun. Run `./Scripts/build_rust_preview_app.sh --live-dev` for an isolated development build. To open its optional development window, launch a fresh dev instance with `open -a "Session Tracker Rust Dev" --args --show-dev-window`. The release does not include this window.

See the [changelog](CHANGELOG.md) for release changes.
