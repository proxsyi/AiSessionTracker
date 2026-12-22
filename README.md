# AI Session Tracker

A macOS menu-bar app for Claude Code and Codex session usage, weekly usage, and reset times.

## Download

Use [Session Tracker releases](https://github.com/proxsyi/AiSessionTracker/releases). Download `SessionTracker.app.zip` from the newest stable release with a `tracker-v` tag, extract it, and move the app to Applications. Version 0.1.7 uses the older web sign-in; the CLI-based 0.2 release requires the official Claude Code or Codex CLI. Current builds target Apple silicon and macOS 13 or later. The previous standalone Claude and GPT apps are no longer released.

## Set up the CLI-based version

- Open **Settings → Claude or Codex → General → Add Profile** to sign in through the provider’s official CLI. Usage reads do not send pings.
- To show one account or all accounts in the menu bar, open **Menu Bar → Usage source** for the provider. **Combined usage (all accounts)** averages the selected five-hour or seven-day percentages when all accounts have verified readings.
- An optional shared schedule can use up to eight times a day. The model and effort are provider-specific. Pings use provider allowance and are disabled until you explicitly save the schedule. Leave paid extra usage and auto-reload off if you want to avoid charges. The app does not change provider billing.
- Launch at Login and optional Wake Support are in **System**. Wake Support requires separate administrator approval. Disable wake support in an old copy and quit that copy before turning on the replacement schedule.

## Upgrade from an earlier build

The CLI release does not reuse the older web sessions or copy CLI credentials. Reconnect through each official CLI. Local developer preview profile names and supported display settings can carry over; the previous schedule can be reviewed without being automatically enabled. No existing terminal sign-in or old wake alarm is changed by startup.

## Build from source

Use Xcode command-line tools, Rust/Cargo, Node.js/npm, and Bun. For isolated local testing run `./Scripts/build_rust_preview_app.sh --live-dev`. It keeps the installed app and provider sessions separate. For production packaging see [release rules](AGENTS.md) and [the changelog](CHANGELOG.md).
