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

## Scheduled pings and model selection

Scheduled pings deliberately consume included allowance when enabled: their
job is to start the provider's next five-hour window at the user's chosen
times, not to refresh the usage display. Keep the schedule, wake helper,
and separate provider conversations. Fetch fresh session and weekly limits
before sending. If the previous window still runs past the slot, wait for
the reported reset within a bounded grace period or skip and explain. Never
fabricate a reset from the time a ping was sent. After a confirmed response,
re-read the limits and record whether the provider actually rolled the
window. No duplicate send on uncertain delivery or automatic paid fallback.

Discover models and supported efforts per account and per selected ping
transport, not from the union of catalogs. Codex CLI can use
[`model/list`](https://learn.chatgpt.com/docs/app-server); the existing
Codex Work web route has a separate catalog. Use the live Claude account
catalog where available and don't present an unverified fallback as eligible.
Show each eligible option with name, minimum effort and ranking evidence.

Default to **Auto (lowest estimated usage)** and re-evaluate on catalog
refresh and each release. A manually selected model stays pinned. Prefer
explicit provider quota weights; otherwise use current published model
rates or tier evidence and the lowest supported effort, clearly labeled
as estimates. API dollar prices are not a direct measure of plan allowance.
Never send test pings to rank models or silently substitute a higher-use
model for a pinned choice. Use a short request with a short reply and no
tools in the dedicated ping context. Leave regular ChatGPT manual unless
its own scheduling and quota semantics are separately verified.

## Same appearance and behavior

Keep the current Swift/AppKit presentation unchanged: menu-bar icon and
rings, tab layouts, styling, labels, controls, keyboard shortcuts, and
popover behavior. Keep the current combined bundle identity, saved settings,
logins and histories. Wind down standalone maintenance without removing
features from the combined experience, except the explicitly dropped separate
Fable quota. The rewrite changes the usage and ping logic under those screens.
Before replacing any shipping code, compare the existing and rebuilt menus,
settings and states side by side, run feature-parity tests and verify a migrated
profile against a local backup. Don't publish if any unapproved UI or behavior
diff is found.

If confirmed five-hour or weekly quota exhaustion prevents a scheduled ping,
record **Skipped — limit reached** in the existing Activity view and send no
failure notification. Keep separately configured usage-threshold alerts and
availability alerts intact. Actual delivery or authentication errors continue
to honor the existing failure-alert preference. An ambiguous throttle is not
proof of exhaustion. No live notification setting is changed by this prototype.

## Fixture-only UI preview — December 11, 2026

A separate ad-hoc bundle can be built with `Scripts/build_rust_preview_app.sh`. It packages the existing combined-app executable under `com.proxsyi.sessiontracker.rustpreview`; the bundle-ID guard supplies fixed Claude and GPT/Codex fixtures and isolated settings/history storage. Preview defaults-suite creation fails closed instead of falling back to the standard domain. The build is not a Rust-backed production refresh and does not establish parity. It disables login, Keychain, network, ping, wake, notification, update, and login-item side effects. The builder writes only under `$HOME/.hermes/cache/scratch/rust-preview-dist` because the repository's file-provider-backed `dist` folder attaches metadata that invalidates code signatures. It ignores `TMPDIR` and accepts no output-path override.

Offline side-by-side comparison was performed against a separate fixture-only legacy-UI baseline assembled from `origin/main` UI files, not against the installed app. The three provider menu captures and Codex General settings were pixel-identical. The small ChatGPT General and Menu Bar settings differences were traced to the same selected-text highlight on the Preview's `Say 1` field; no control/layout difference was observed in those captures. Claude General remains non-identical because the Preview adds a fixture-only sign-in-disabled notice and shifts lower controls by about 24 px. Native Codex popovers were pixel-identical. Claude differs by 427 pixels in the header logo's green intensity; a new active Preview retake preserves the same delta, while the Preview's original and active captures are identical to each other, so Preview activation alone does not explain it. Baseline activity at its Claude capture was not read back, so the pair is not proven active-state-matched. Thresholded mask analysis found exactly the same green shapes in both captures (366 pixels: 278 ring, 88 star; XOR 0); both shapes change color, not geometry. The three PNGs use Display P3. Both Swift source searches found no explicit appearance override, and both fixture Info.plists omit NSRequiresAquaSystemAppearance; effective drawing appearance at image creation is unknown. Cause remains unverified. Baseline and Preview StatusBarController.swift files are byte-identical and use the same dualUsageImage/system-green path. The initial ChatGPT popover pair was invalid because app-active states differed. After owner approval, the Preview was foregrounded and recaptured active; against the baseline's active capture, ChatGPT matched exactly (0 differing pixels at 864×1248 px). This is fixture-only visual evidence, not proof of live or production parity.

Codex Usage, Alerts, and App settings pairs were pixel-identical (0 differing pixels each at 938×1366 px). For System, the visible layout and controls align, including wake support “Setup required,” Launch at login off, and automatic updates on. The initial pair had mismatched AX focus (baseline Settings, Preview none). A later same-size retake had both fixture apps inactive and their Settings windows AX-focused; Hermes vs Finder was frontmost externally. In an RGB comparison of these captures, 1,277,343 pixels differ across the full frame. Preview-minus-baseline channel-delta medians are (5, 5, 6); offsets (5, 5, 6) at 737,204 pixels and (4, 4, 5) at 496,463 pixels cover 96.28% of all pixels. The near-uniform color lift remains unexplained. System screenshot parity therefore remains **inconclusive**; neither pixel equality nor a product mismatch is proven. No test notification, test connection, update check, or Refresh status control was activated. Real-account behavior and real `/conversation/init` response parity remain unverified. The installed app was not intentionally launched; an earlier ambiguous process-name status-item click may have reached it and triggered an automatic stale-usage refresh, but whether that occurred is unknown. No explicit Refresh/Ping, sign-in, Keychain, or pin action was taken. `.web` remains authoritative; no production wiring, merge, or release is claimed.
