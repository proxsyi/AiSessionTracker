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

## OpenAI plan-usage integration boundary — December 13, 2026

Current OpenAI documentation describes Sign in with ChatGPT plan usage for
open-source apps and documents Codex app-server as one supported client route,
currently subject to the published preview limitations. That route uses the
Responses API with the user's OAuth access token. Its stdio protocol initializes
a session, starts a thread/turn, and considers the ping successful only when
`turn/completed` reports `turn.status == completed`; `failed` or `interrupted`
are not successes. The preview route is explicitly documented, but still
requires its limits to be observed.

This does **not** authorize reusing the user's existing Codex CLI credentials
as the app's integration. Implement the documented self-service OAuth flow:
first registration uses `client_id=dynamic_agent_client`, the actual app name
as `agent_name_hint`, and a stable opaque `ext_agent_host_id`; save the issued
client ID returned by that callback for later sign-ins. Open the system browser
with fresh PKCE/state/nonce per attempt and use the exact HTTP loopback callback
`http://127.0.0.1:{port}/auth/callback` (same scheme, host, path and selected
port for that authorization and its code exchange; only the port may vary
between attempts). Include `resource=https://api.openai.com/v1`, identity
scopes `openid profile email`, and plan-use scopes
`offline_access resource.invoke chatgpt.tokens.use.direct`. Validate state and
OAuth errors before exchanging the code; validate the ID-token signature/JWKS,
issuer, audience, expiry and nonce; use its validated `sub` as account
identity. Email and `sub` are not workspace identifiers: keep the issued client
ID as the workspace-bound registration key and reject a changed client ID or
subject on reauthorization. Enable plan usage only if the token response grants
`chatgpt.tokens.use.direct`. Keep separate protected credentials per issued
client ID/account; use Keychain, not browser storage or unprotected files.
Replace access token, expiry, granted scopes and rotating refresh token
together after a successful refresh. For app-server, pass only the OAuth access
token through its `ACCESS_TOKEN` environment setting; never put tokens in argv,
URLs, logs or analytics. Honor its Responses constraints (`store: false`,
streaming, and supported fields/tools).
Count a ping as successful only after a completed inference/turn; if a request
may have reached the provider but completion is uncertain, do not automatically
resend it.

Use the same token as inference for current account-specific models from
`GET /v1/models`; show only entries with `visibility == "list"`, display each
returned `display_name`, and send the selected `slug`. Preserve server ordering
and refresh when the user switches ChatGPT accounts. Codex app-server's
`model/list` may return a bundled/cached
client catalog instead of the current account-specific models. A model's
presence in the list is not an entitlement guarantee; a completed inference
proves access only for that request. The catalog has no usage weights. OpenAI's
current approximate five-hour local-message estimates for Plus and Standard
Business include: GPT-6 Astra 5–45, GPT-6.1 Sol 15–160, GPT-6 Sol 15–150, and
GPT-6 Luna 350–3,000. They are not fixed message allowances or universal
per-token costs: task, settings, cloud work and weekly limits change actual
allowance. Only use an exact published model name and verified Plus/Standard
Business plan as *estimated* ranking evidence; ranges for the two Sol models
overlap, so they are not definitively ordered by this table. Never infer an
alias, estimate another plan, claim a measured saving, or spend live quota to
rank. Within this exact table, GPT-6 Luna's lower estimate (350) exceeds every
other model's upper estimate (at most 160), making it the only unambiguous
lowest-usage *estimate* in that set. It is an Auto candidate only if that exact
model is listed for the selected account and its Plus/Standard Business plan is
verified; it is not proof of actual per-ping consumption. No production
ranking map or account-plan binding has been verified yet.

The current helper's `account/read`, `account/rateLimits/read`, and `model/list`
run through the installed Codex CLI's existing local sign-in and are a separate,
unwired mechanism. Do not use them to bind usage to an OAuth registration
without a verified identity bridge.

OpenAI's current help article says ChatGPT and Codex plan allowance will be
shared beginning in December 2026, with a phased rollout; a per-app cap can also
apply. Do not assume this account has received the change—check its own Usage
page. Whether a five-hour window applies depends on the plan. The current docs
say Pro 100, Pro 200 and Pro 500 have no five-hour Work/Codex limit, though
other included limits remain. Where a five-hour window applies, the next
window starts with the first Work/Codex message after the prior window ends;
read the reset from ChatGPT Settings → Usage, not by guessing from ping time.
For Plus users, the SIWC account guide says a five-hour limit is shared across
all apps using that ChatGPT plan, including open-source clients; no app has a
separate five-hour pool. This does not replace checking the selected account's
usage page or per-app caps.
OpenAI documents handling `subscription_sharing_usage_limit_exceeded` by
pausing plan-use requests and linking to Settings → Usage. The error may mean
either the account limit or the app-specific cap, so it does not identify which
limit was reached or disclose a reset time. On this exact response, pause the
scheduled request, record a quiet Activity skip with the provider reason, send
no failure notification, and link to Settings → Usage; do not invent a reset.
Treat `subscription_sharing_usage_unavailable` as temporary unavailability, not
exhaustion: preserve credentials and use bounded backoff; if the scheduled
attempt remains unavailable, skip that attempt without treating it as a quota
reset. Treat `subscription_sharing_user_not_eligible` (403) as a user,
workspace, or policy restriction; explain it and do not repeat the request or
loop OAuth. Treat `subscription_sharing_unsupported_capability` (400) as a
request/model capability mismatch: inspect `error.param` and remove the
unsupported feature without retrying the same request. Treat
`subscription_sharing_route_not_supported` (403) as a method/endpoint mismatch;
do not try a different route as a fallback. Treat
`subscription_sharing_user_unavailable` (503) as temporary and preserve
credentials during bounded backoff. For `subscription_sharing_invalid_user`
(401), preserve the request ID and request reauthentication only after a
confirmed revocation or terminal refresh failure. OpenAI does not send a
disconnect notification to the app; stop using credentials only after a
request or refresh confirms revocation, and do not clear them for network/5xx
errors. Some direct-route admission failures occur before a stream and return
plain diagnostic text instead of a machine-code error object; do not parse that
text as a stable code. Preserve HTTP status, response shape, machine code and
request ID; unknown errors are not proof of exhaustion. No app-server
`rateLimits` or exact reset source for the SIWC registration has been
established. Keep the existing
`.web` usage/reset display
authoritative unless a documented, account-bound source for the SIWC
registration is independently verified. Do not join an OAuth registration to
the `.web` session by email alone. No live account or quota-spending test was
performed. See the official
[Sign in with ChatGPT overview](https://developers.openai.com/siwc/token-sharing-open-source),
[models and inference](https://developers.openai.com/siwc/token-sharing-open-source/models-and-inference),
[Codex app-server guide](https://developers.openai.com/siwc/token-sharing-open-source/codex-app-server),
[preview limitations](https://developers.openai.com/siwc/token-sharing-open-source/preview-limitations),
[accounts and sessions](https://developers.openai.com/siwc/token-sharing-open-source/profiles-and-sessions),
[usage-limit recovery guidance](https://developers.openai.com/siwc/token-sharing-open-source/errors-and-recovery),
[ChatGPT and Codex usage limits](https://help.openai.com/en/articles/20001625-understanding-chatgpt-and-codex-usage-limits),
[model usage ranges](https://help.openai.com/en/articles/20001516-managing-usage-with-gpt-6-astra-in-work-and-codex),
and [Pro tier limits](https://help.openai.com/en/articles/9793128-about-chatgpt-pro-tiers).

## Fixture-only UI preview — December 11, 2026

A separate ad-hoc bundle can be built with `Scripts/build_rust_preview_app.sh`. It packages the existing combined-app executable under `com.proxsyi.sessiontracker.rustpreview`; the bundle-ID guard supplies fixed Claude and GPT/Codex fixtures and isolated settings/history storage. Preview defaults-suite creation fails closed instead of falling back to the standard domain. The build is not a Rust-backed production refresh and does not establish parity. It disables login, Keychain, network, ping, wake, notification, update, and login-item side effects. The builder writes only under `$HOME/.hermes/cache/scratch/rust-preview-dist` because the repository's file-provider-backed `dist` folder attaches metadata that invalidates code signatures. It ignores `TMPDIR` and accepts no output-path override.

Offline side-by-side comparison was performed against a separate fixture-only legacy-UI baseline assembled from `origin/main` UI files, not against the installed app. The three provider menu captures and Codex General settings were pixel-identical. The small ChatGPT General and Menu Bar settings differences were traced to the same selected-text highlight on the Preview's `Say 1` field; no control/layout difference was observed in those captures. Claude General remains non-identical because the Preview adds a fixture-only sign-in-disabled notice and shifts lower controls by about 24 px. Native Codex popovers were pixel-identical. Claude differs by 427 pixels in the header logo's green intensity; a new active Preview retake preserves the same delta, while the Preview's original and active captures are identical to each other, so Preview activation alone does not explain it. Baseline activity at its Claude capture was not read back, so the pair is not proven active-state-matched. Thresholded mask analysis found exactly the same green shapes in both captures (366 pixels: 278 ring, 88 star; XOR 0); both shapes change color, not geometry. The three PNGs use Display P3. Both Swift source searches found no explicit appearance override, and both fixture Info.plists omit NSRequiresAquaSystemAppearance; effective drawing appearance at image creation is unknown. Cause remains unverified. Baseline and Preview StatusBarController.swift files are byte-identical and use the same dualUsageImage/system-green path. The initial ChatGPT popover pair was invalid because app-active states differed. After owner approval, the Preview was foregrounded and recaptured active; against the baseline's active capture, ChatGPT matched exactly (0 differing pixels at 864×1248 px). This is fixture-only visual evidence, not proof of live or production parity.

Codex Usage, Alerts, and App settings pairs were pixel-identical (0 differing pixels each at 938×1366 px). For System, the visible layout and controls align, including wake support “Setup required,” Launch at login off, and automatic updates on. The initial pair had mismatched AX focus (baseline Settings, Preview none). A later same-size retake had both fixture apps inactive and their Settings windows AX-focused; Hermes vs Finder was frontmost externally. In an RGB comparison of these captures, 1,277,343 pixels differ across the full frame. Preview-minus-baseline channel-delta medians are (5, 5, 6); offsets (5, 5, 6) at 737,204 pixels and (4, 4, 5) at 496,463 pixels cover 96.28% of all pixels. The near-uniform color lift remains unexplained. System screenshot parity therefore remains **inconclusive**; neither pixel equality nor a product mismatch is proven. No test notification, test connection, update check, or Refresh status control was activated. Real-account behavior and real `/conversation/init` response parity remain unverified. The installed app was not intentionally launched; an earlier ambiguous process-name status-item click may have reached it and triggered an automatic stale-usage refresh, but whether that occurred is unknown. No explicit Refresh/Ping, sign-in, Keychain, or pin action was taken. `.web` remains authoritative; no production wiring, merge, or release is claimed.

## App-server composition gate — December 14, 2026

The feature-branch Codex app-server source, model catalog, and device-code login are now behind the explicit `codexAppServerEnabled` opt-in in `GPTFeatureState`; its public initializer defaults this gate to `false`, and the app composition root does not enable it. With the gate off, the shipped `.web` path remains authoritative and the Rust app-server helper is not reached for usage or catalog refresh; the new Codex login action is disabled. An isolated fake-helper test proves the catalog path does not launch when the gate is off and still works when explicitly enabled for fixtures. This restores the fixture/parity sequencing boundary; it does **not** establish live protocol compatibility, visual parity, or release readiness. Before enabling the source, complete the offline behavior and side-by-side UI gates, resolve model-ranking evidence, then obtain separate approval for any live account read or allowance-spending ping. No installed-app or public-release changes were made.

### Scheduled app-server tool-denial gate — December 14, 2026

A static check of the pinned `codex-cli 0.166.0` app-server schema found `TurnStartParams` approval/sandbox controls and a `ToolsV2` object whose configurable field is `web_search`; it did not expose a documented per-turn switch or allowlist that guarantees all host-native tools are disabled. Schema omission alone is not proof of runtime denial. The locally cached upstream Rust source is version `0.177.4`, not the pinned `0.166.0`; in that newer source, `AskForApproval::Never` still allows non-dangerous shell commands under the configured sandbox, while some dangerous commands and approval-requiring MCP calls are denied. That is not equivalent to a blanket native-tool denylist and is not proof of `0.166.0` behavior. No pinned-server execution test currently demonstrates that every tool request is rejected before dispatch. Therefore scheduled Codex app-server sends remain fail-closed; do not treat prompts, sandbox settings, or omitted schema fields as tool denial. Reopen this gate only with exact-version implementation evidence and an offline fake-executor test proving zero native-tool dispatch. The feature's default-off composition gate remains in force.
