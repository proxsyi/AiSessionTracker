# Ai Session Tracker

Ai Session Tracker is a macOS menu-bar app for tracking Claude Code and Codex usage across multiple accounts. See how much of your five-hour and weekly limits you’ve used, when they reset, and when your next scheduled ping will run.

## Install

1. Download `SessionTracker.app.zip` from the [latest stable GitHub release](https://github.com/proxsyi/AiSessionTracker/releases/latest).
2. Unzip it, move **Ai Session Tracker** to **Applications**, and open it. The app lives in the macOS menu bar.
3. Install the official [Claude Code CLI](https://code.claude.com/docs/en/quickstart) or [Codex CLI](https://developers.openai.com/codex/cli/) for each provider you want to connect.

Requires an Apple silicon Mac running macOS 13 or later. Claude Code and Codex are both supported in the same app. ChatGPT web tracking and standalone provider apps are no longer part of this release.

## Connect an account

Click the Ai Session Tracker icon in the menu bar and choose **Settings**.

1. Select **Claude** or **Codex** and open **General**.
2. Scroll to **Add Profile…**, name the account, and complete the provider’s CLI sign-in. Repeat to connect another account.

<img src="docs/screenshots/connect-account.png" alt="Step 1 points to the provider tab; step 2 points to Add Profile at the bottom of General." width="500">

The menu-bar popup shows usage and reset times for each account. Reading usage does not send a ping, and signing in here does not replace your normal CLI login.

## Customize the menu bar

1. Open **Settings → Menu Bar**.
2. Pick **5 hours** or **7 days** for each provider.
3. Turn on **Show combined usage** to average verified readings across signed-in accounts for that provider. Leave it off to choose a specific account or use the first signed-in account.

<img src="docs/screenshots/menu-bar-settings.png" alt="Numbered arrows point to Menu Bar, the usage window, and Show combined usage." width="500">

Combined usage shows no total if a reading is missing. By default, the menu bar shows **100%** when every signed-in account for that provider has reached its verified weekly limit, even with the five-hour window selected.

## Schedule pings

In **Settings → Claude or Codex → General → Session Pinger**:

1. After signing in, choose the model and effort for each connected provider.
2. Leave **Schedule pings** on.
3. Review the shared daily times. They start at 5 a.m., 10 a.m., 3 p.m., and 8 p.m. in your local time.
4. Click **Save** to activate the schedule. To stop it, turn **Schedule pings** off and save again.

<img src="docs/screenshots/session-pinger-settings.png" alt="Numbered arrows point to the ping model area, Schedule pings toggle, daily times, and Save button." width="500">

Pings use your provider’s allowance. Review paid extra usage and auto-reload in your provider account; Ai Session Tracker does not change billing settings.

## Manage alerts

Open **Settings → Claude or Codex → Alerts**. Each provider has its own settings.

1. **Enable notifications** is the master switch. macOS notification permission still applies.
2. Pick usage thresholds separately for the five-hour session and the weekly window.
3. Choose which ping events to report. Scroll down to configure service outage and degraded-performance alerts.

<img src="docs/screenshots/alert-settings.png" alt="Numbered arrows point to the master notification switch, the threshold buttons, and Enable ping alerts." width="500">

Usage, ping, and service alerts default to on. Turning the master switch off keeps your category choices for later.

## Launch at Login and Wake Support

Both controls are under **Settings → System**. Launch at Login defaults to on after you first open an installed copy. Wake Support requires administrator approval; quit older copies and disable their wake support before enabling it here.

Claude scheduled delivery, wake from sleep, and Launch at Login have not been verified end to end.

## Upgrade

Quit the old version before opening the replacement. If you installed a 0.2.0 build, replace it with Ai Session Tracker 2.0.0 from the current release. Sign in again through the official CLI if you used an older web-based build. Ai Session Tracker does not copy prior web logins, development profiles, or provider credentials into a clean installation.

## Build from source

Install Xcode Command Line Tools, Rust/Cargo, Node.js/npm, and Bun. Run `./Scripts/build_rust_preview_app.sh --live-dev` for an isolated development build. To open its optional development window, launch a fresh dev instance with `open -a "Session Tracker Rust Dev" --args --show-dev-window`. The release does not include this window.

See the [changelog](CHANGELOG.md) for release changes.
