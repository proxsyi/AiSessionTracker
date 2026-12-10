# One combined app, Rust usage core

Keep the existing combined macOS app and bundle identity. Use Rust for pure
usage collection, parsing, normalization, local history and alert policy as
those slices are verified. Keep the Swift/AppKit shell, WKWebView sign-ins,
Keychain, notification/login integration, signed updater and wake helper.
The dependency-free `RustCore` crate is a starting point, not wired into the
shipped app. Existing builds and release feeds stay available until migration
and parity are proven.

## Data choices

1. Prefer reported allowance and reset data: Codex
   [app-server](https://learn.chatgpt.com/docs/app-server) rate limits and
   Claude Code [status-line](https://code.claude.com/docs/en/statusline)
   rate-limit fields when present. Do not generate model traffic to poll.
2. Offer optional local session token histories separately. They show what
   was used in recorded sessions; they cannot establish remaining account
   allowance. Do not collect prompts, messages, cookies, or credentials.
3. Keep the combined app's current signed-in web reading as a compatibility
   fallback for existing supported ChatGPT counters. Report stale or missing
   data as such; no confirmed Dot feed and no invented account limits.
   Enforce the most restrictive applicable reported quota window.

## Feature parity before dropping standalone maintenance

- Keep each provider's sign-in, counters, history, threshold alerts and
  independent settings. Do not carry over the legacy standalone Fable-only
  quota display. Keep Claude's normal session and weekly counters. Retain
  the GPT-only usage mode without pings, wake scheduling, or admin prompts.
- Verify dedicated Claude/Codex/ChatGPT chat choices, provider-specific
  schedules, shared helper isolation, closed-lid wake and return-to-sleep,
  and exhausted-limit suppression.
- Preserve menu-bar layouts, keyboard shortcuts, first-run preferences,
  current combined updater identity, and migration without exposing
  Keychain data. Never send combined artifacts through standalone feeds.
- Compare existing Swift tests and [feature parity](FEATURE_PARITY.md)
  before hooking up Rust. Verify authentication and wake behavior on the Mac
  before changing distribution; later retire only after a deliberate
  migration plan, not by removing old downloads or replacing running apps.
