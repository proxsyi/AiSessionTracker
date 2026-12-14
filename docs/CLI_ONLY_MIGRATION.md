# CLI-only Session Pinger migration

Keep the combined macOS app and its existing UI. Replace the web transport for
usage and scheduled pings with local adapters around the official provider
CLIs. This page distinguishes the local candidate from public-release acceptance.

## One session per provider

- Keep a separate local, app-owned connection for Codex and Claude Code.
  Sign-in is self-serve. Scope each connection and stored session ID to the
  selected provider account. Keep auth and session IDs off the command line
  wherever the provider interface permits and out of logs and diagnostics.
- Create one dedicated persistent local conversation per connected account.
  Resume it by its exact ID for every ping. Never choose the most recent
  conversation, import a web chat, or silently start a replacement if the
  saved conversation cannot be resumed. An account change invalidates the
  saved binding.
- The app does not open a terminal window. Start official binaries with a
  structured argument list, a private working directory, and a minimal
  environment. No shell interpolation or web-cookie, API-key, paid fallback,
  or ambient account fallback. Local session storage does not imply offline
  inference: ping prompts go to the selected provider.

## Provider adapters

| Provider | Usage | Ping |
| --- | --- | --- |
| Codex | The local app server reads the signed-in account's reported limits without issuing a turn. | Resume the dedicated Codex session by ID using a supported CLI or app-server entry point. Keep scheduling off until the exact runtime proves tools cannot dispatch. |
| Claude Code | The official CLI's built-in usage command reports the account windows without inference. Missing or stale data never triggers a model prompt. | Resume the dedicated Claude Code session by ID in noninteractive mode, after verifying the intended subscription and effective no-tool isolation. |

Use the same subscription for the usage view and dedicated ping profile if you
want their limits to match. The scheduler verifies its own bound account instead
of inferring it from the dashboard. Usage refresh is not a chat message. Do not treat a CLI model list or an alias as proof of entitlement,
cost, or the cheapest model. Keep the user-selectable picker and use the least
usage only when the ranking is supported by current provider evidence.

## Production acceptance

1. Confirm the production build can connect and disconnect each official CLI
   without touching the user's ordinary sessions or global configuration.
2. Read real account usage without generating inference or falling back to a
   website. Verify the five-hour and weekly data, freshness, and missing states.
3. With approval for live inference, verify an actual scheduled ping resumes
   the same dedicated conversation, uses the selected subscription model, and
   does not invoke tools. An exhausted limit quietly skips, without a failure
   notification. Do not blindly resend if delivery was ambiguous.
4. Verify UI and feature parity and the signed, notarized combined installer.
   Keep the individually installed development candidate separate from the
   published updater. Do not announce a release until the live checks pass.

### December 14 implementation and verification

- The isolated signed combined candidate reads two live plan windows and discovers
  models through each installed CLI, without inference or use of legacy web routes.
- A terminal ping has a provider-specific account binding and a durable schedule
  reservation before dispatch. Restarting after an uncertain receipt cannot replay the
  same slot or silently create a new first conversation. The launcher uses exact
  conversation UUIDs and passes the prompt on stdin.
- Codex 0.166.0 was observed in a loopback-only capture to create and resume the
  same conversation identity with an empty advertised tool catalog. The same
  test proved that the CLI includes the global instruction file even with
  `--ignore-user-config`, while project instructions were suppressed. The
  runner therefore requires the app-owned, separately signed-in Codex profile
  for both its preflight and send, never the host profile. The isolated profile
  keeps its own local conversations and uses the file credential backend; the
  runner still blocks if that profile contains global instructions. The
  read-only combined usage view can still use the user's existing CLI sign-in.
  Live sign-in and scheduled delivery on the isolated profile remain unverified.
- Anthropic's built-in usage reader reports session and all-model weekly limits.
  It does not attest that separately billed usage credits are disabled. A
  low usage percentage alone does not say whether credits are enabled.
  The local candidate requires per-account owner confirmation that credits are
  off, and rejects evidence of available paid credits. Codex's snapshot does
  not prove automatic purchases are disabled; keep auto-reload off at the
  provider. The tested CLIs expose no per-turn no-credits guarantee.
- A live exhausted allowance is a quiet skip. Auto model ranking cannot rely on
  names or model catalog ordering as usage evidence. Live delivery in both
  exact chats and full release UI parity are not signed off.

### Local candidate status

- Both provider adapters are wired to independent Settings schedules. The macOS timer
  only dispatches a configured, fresh slot, and the Rust ledger persists a claim
  before sending. Terminal mode does not use the legacy web transport or wake helper.
- First send, exact-chat resume, same-slot deduplication, wrong-account refusal, and
  exhausted-allowance skips were verified using simulated providers. The signed
  macOS build separately passed real, read-only usage and catalog checks.
- Build the local Finder-launchable candidate with **Scripts/build_local_terminal.sh**.
  Do not use it as a public installer. Live account dispatch, the CLI wake path,
  and distribution signing/notarization remain release gates.
