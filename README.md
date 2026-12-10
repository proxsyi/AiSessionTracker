# AI Session Tracker

<p align="center">
  <img src="Resources/Icon/AppIcon.iconset/icon_128x128.png" width="112" alt="AI Session Tracker app icon">
</p>

A native macOS menu-bar app that shows your Claude, Codex, and ChatGPT usage in one place.
Optionally, it sends real scheduled pings to Claude and Codex at times you choose, using a
small amount of your included allowance to try to start the next five-hour session at
that time. The provider still decides when a new window starts. ChatGPT usage is tracked separately, and its pings are manual only.

## Download and install

Download **[Session Tracker 0.1.7](https://github.com/proxsyi/AiSessionTracker/releases/tag/tracker-v0.1.7)**
(`SessionTracker.app.zip`):

1. Unzip the download.
2. Move **Session Tracker.app** to `/Applications`.
3. Open it, then open **Settings** and sign in to each service you use (see below).

> Do not use GitHub's "Latest" release button for this app. "Latest" currently points to the
> separate GPT Usage Tracker. This repository publishes three independent apps (see
> [Other apps in this repo](#other-apps-in-this-repo)), and each has its own release tags,
> downloads, and update feed.

Public downloads are signed with a Developer ID certificate and notarized by Apple.

## What it does

- **Usage at a glance** — Claude, Codex, and ChatGPT dashboards with matching tabs and cards.
  A counter is shown only when the signed-in service actually reports it, so a missing number
  means "not reported," never an invented limit.
- **Scheduled session pings (Claude and Codex)** — pick times, and the app sends a short,
  ping to start the next session when the provider allows it. Optional wake support can
  wake your Mac for a ping. Claude and Codex keep separate chats, schedules, and settings.
- **Manual ChatGPT pings** — ChatGPT uses a separate dedicated cloud chat and is not scheduled.
- **Independent settings** — every visible counter and alert can be turned on or off per
  service. Ping settings are saved with **Save**; **Cancel** discards unsaved changes on the
  current page.
- **Alerts** — optional notifications for usage thresholds, a new session becoming available,
  a ping being sent, and ping failures. A sent ping is never presented as proof that a new
  usage window started.
- **Model choice** — ping model pickers use short provider names. **Use lowest usage** picks a
  small model from your live account catalog at its lowest available effort; actual usage
  still varies by task.
- **Menu-bar shortcuts** — the star and ring can use separate Claude and GPT percentage
  sources. Command-U opens Claude; Command-I opens the last selected Codex or ChatGPT tab.

## Sign in

Open **Settings**, choose a service, and sign in using its built-in private browser:

- **Claude** stores the Claude session and organization.
- **Codex** and **ChatGPT** share one ChatGPT login.
- Logging out of one provider clears only that provider's stored web session.

The app does not read Safari or Chrome cookies.

## Privacy and provider caveats

- Sessions are stored in the macOS Keychain (`com.proxsyi.claudesessionpinger` for Claude,
  `com.proxsyi.gptsessionpinger` for ChatGPT). Settings live in each provider's
  `UserDefaults` domain. Credentials are not written to logs or plain-text files.
- The app uses consumer-web sessions and undocumented service endpoints, so a provider-side
  change can break a counter or sign-in until the app is updated.
- Scheduled pings deliberately consume a small amount of included allowance — that is their
  job. Disable a schedule and no ping is sent.
- Claude and Codex can each opt into wake support independently through one shared helper;
  changing one provider's schedule does not affect the other's.
  See [feature parity](docs/FEATURE_PARITY.md) for the full behavior list.

## Other apps in this repo

Existing releases are built from separate branches and have separate update feeds:

| App | What it is | Branch |
| --- | --- | --- |
| **AI Session Tracker** (this app) | Claude, Codex, and ChatGPT usage and session pingers | `main` |
| Claude Session Pinger | Claude-only tracker, scheduled pings, and wake support | `claude-session-pinger` |
| GPT Usage Tracker | Codex and ChatGPT usage only — no pings, scheduling, or wake helper | `gpt-session-pinger` |

Install the combined app unless you specifically want one of the standalone versions.

## Development

Requires macOS 13 or newer and Xcode command-line tools.

```bash
git clone https://github.com/proxsyi/AiSessionTracker.git
cd AiSessionTracker
swift test
./Scripts/build_app.sh
```

The local build is written to `dist/Session Tracker.app`. Developer-ID signing and
notarization are required for public releases — see [AGENTS.md](AGENTS.md) for the release
contract. A Rust rewrite of the usage core is in development on a feature branch and is not
part of the current release.

## Uninstall

Quit the app and move it from `/Applications` to the Trash. The in-app **Log out** buttons
remove stored web sessions without affecting your browser logins.

Only remove the wake helper if you will no longer use scheduled Claude or Codex pings:

```bash
sudo rm -f /Library/PrivilegedHelperTools/com.proxsyi.sessiontracker.wake-helper
sudo rm -f "/Library/Application Support/SessionTracker/allowed_uid"
sudo rmdir "/Library/Application Support/SessionTracker" 2>/dev/null || true
```

Do not remove the standalone Claude helper if Claude Session Pinger is still installed.
