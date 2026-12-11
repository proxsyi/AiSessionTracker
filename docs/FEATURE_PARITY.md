# Claude and Codex feature parity

This describes the mixed app's implemented controls, not a claim that every operating-system interaction has been manually tested.

| Feature | Claude | Codex |
| --- | --- | --- |
| Browser login, re-login, logout | Yes | Yes |
| Provider model picker, refresh, low-usage choice | Yes | Yes |
| Custom ping message and test connection | Yes | Yes |
| Dedicated saved chat, open chat, start fresh | Yes | Yes |
| Schedule enabled independently of usage tracking | Yes | Yes |
| Hour/minute editor, add/remove time, spacing validation | Shared editor | Shared editor |
| Scheduled and next-possible countdowns, main focus | Shared controls | Shared controls |
| Start when available | Yes | Yes |
| Success rate, last result, last successful model | Yes | Yes |
| Individual usage-bar visibility | Yes | Yes |
| Usage thresholds: 25, 50, 75, 90, 95, 100 percent | Yes | Yes |
| Failure, available-session, sent, scheduled-sent alerts | Shared controls | Shared controls |
| Outage/degraded alerts and test notification | Yes | Yes |
| Weekly trend toggle and clear local history | Shared chart | Shared chart |
| Per-provider wake opt-in and closed-lid test | Yes | Yes |
| Shortcut and glass preference | Yes | Yes |
| Save/Cancel and retained settings navigation | Yes | Yes |

Wake-helper installation, launch at login, and combined-app updates belong to **System**. Provider schedules, histories, and chat identifiers stay separate.

The provider settings use `TrackerSettingsWindow`, `TrackerSettingsSection`, and the same account, ping, activity, usage-alert, service-alert, and wake controls from `TrackerDesignSystem`. Provider views supply bindings and callbacks; they do not duplicate those layouts. The shared schedule editor and session-display controls also remain the only implementations for both providers.

Wake scheduling uses one `TrackerWakeSchedule` transaction with distinct Claude and Codex owners. Refreshing schedules preserves pending test wakes. Codex claims a scheduled wake even when its timer fires before the wake notification, and the app waits for every active provider ping before returning to sleep. Explicit wake tests bypass the ordinary five-hour automatic-ping cooldown.

## Intentional provider differences

- Claude and Codex retain their own reported usage windows and allowances. Codex-only credit, workspace, and code-review counters are not fabricated for Claude.
- Codex sends to **Work**; ChatGPT sends to a separate regular chat. Their model catalogs are filtered accordingly.
- Effort controls use the provider's own options. Claude's current lightweight ping transport does not expose the same effort selector as Work; it must not show a nonfunctional duplicate.
- Work's existing Light compatibility option is retained and checked against response metadata during live verification. Other effort labels come from the account catalog, not API terminology.
- Regular ChatGPT currently supports manual pings, not Claude/Codex-style automatic session scheduling or a fabricated five-hour countdown.

## Regression checks

`ProviderFeatureParityTests`, `ModelPresentationTests`, `SessionTimingTests`, and `SharedDesignContractTests` cover common controls, labels, schedule independence, and provider distinctions. Signed-app diagnostics verify the live catalog, chosen model/effort, and saved-chat reuse without logging credentials. Visual inspection and physical sleep/wake testing remain separate checks.

`SettingsPersistenceTests` round-trip provider preferences in isolated defaults domains without reading or changing Keychain credentials. `WakePolicyTests` compare identical provider wake times, isolated commands, preservation of pending tests, partial-failure cleanup, and protection against sleeping during another ping. Saving Codex's counter preferences changes only Codex's counters, not ChatGPT's.

### Feature-branch verification — August 30, 2026

- 120 automated tests passed with Thread Sanitizer; the release build passed with warnings treated as errors.
- Two live pings per OpenAI mode reused the previously saved chats. Codex confirmed **5.6 Luna · Light**; regular ChatGPT confirmed **5.3 Mini**. The latter is non-reasoning in this account's catalog and omits effort metadata.
- The signed local update retains bundle ID `com.proxsyi.sessiontracker` and Developer ID team `7JX38C53N8`. This is not a public, notarized release train.
- Computer Use was unavailable for this verification. No new claim of visual, click-by-click, or physical closed-lid wake verification is made.

### Feature-branch verification — August 31, 2026

- 130 automated tests passed with Thread Sanitizer; the release build passed with warnings treated as errors. Settings persistence is tested without real credentials or real schedule changes.
- Claude's live ping succeeded in its existing chat. Both providers' wake events are registered under their separate helper owners. Wake scheduling, pending tests, and cross-provider sleep protection were verified in code/tests; the Mac was not physically put to sleep.
- **Codex live verification remains blocked.** Both 5.6 Luna Light and 5.5 Light reached the saved Work chat but returned a browser network error or timed out without a fresh saved reply. Neither successful pinging nor full completion is claimed. The saved default and both active chat IDs were preserved.
- Fixed a false-success bug: a browser error card can no longer count as a completed ping. Confirmation now requires a fresh, finished cloud reply and supports the current flat-message response as well as the legacy mapping format. Three unconfirmed diagnostic successes were corrected in local history, including their false last-success timestamp.
- All eight previously identified development chats returned HTTP 404 in fresh checks. The active Codex Work chat and separate ChatGPT chat returned HTTP 200. No additional chats were deleted in this pass.
- The shared controls are verified by source-contract and state tests, not manual pixel comparison. Computer Use remains unavailable. This local signed feature build is not a public notarized release.

### Feature-branch verification — September 1, 2026

- Claude and Codex General, Usage, Alerts, and App pages were opened from the installed signed app and visually compared. They use the same rails, cards, rows, spacing, footer, and provider-specific accent treatment; only real provider data and controls differ.
- The selected settings page is now shared across Claude, Codex, and ChatGPT. Switching providers retains General, Usage, Alerts, or App instead of resetting to General; each mounted provider view continues to retain its own scroll position.
- Both provider App pages show the same wake controls and local weekly-history action. The installed helper remains root-owned/setuid, and matching Claude/Codex wake events are registered under separate owners.
- The installed app completed two fresh Codex pings in the same existing Work chat with **5.6 Luna · Light**. Both replies were confirmed from finished cloud records, the Work conversation ID stayed unchanged, and the separate ChatGPT conversation ID also stayed unchanged.
- Computer Use was not exposed in this run, so the visual check used the installed app's accessibility-visible Settings window and screenshots. Physical closed-lid wake remains unclaimed.

### Codex allowance parity check — December 11, 2026

- Verified by fixture tests (`CodexAllowanceParityTests`): for the Codex rolling 5-hour and weekly windows, the Rust allowance readings map to the same track identity, title, rounded used percent, reset date, window length, blocked state and ping-suppression decision as the `.web` path, including fractional values, 0 and 100 percent, and rounding up to 100. An omitted reset stays unknown, empty or single-window results never invent a window, and helper failure, scope mismatch and session-only readings return nothing so the last verified values stay in place. 7 tests added.
- Not verified: no live-account or live app-server run, and no visual comparison of the menu bar or settings.
- **The Rust path is still dormant and not wired into the shipped refresh.** `.web` stays authoritative, and `UsageChecker.codexTracks(fromAllowance:)` has no production caller. Missing before it can be wired in:
  1. The readings carry only `session` and `weekly` remaining percent. `.web` also shows purchased credits, code-review windows, workspace spend control and plan type, so replacing it would remove visible rows. The Rust path would have to supplement `.web`, not replace it.
  2. The web path honors an explicit `limit_reached` flag. Readings cannot express it, so a window below 100 percent but reported as reached would show as available.
  3. A track has no observation time, but readings carry one. A stale reading would be displayed as fresh at the refresh time unless stale data is surfaced as stale.
  4. The app has no source for `expectedAccountScope`. It must be shown to equal the identity the terminal account reports, not the web account ID, before a bound snapshot can be accepted.
  5. The helper must be bundled and launched with a configured Codex executable. Alert, history and threshold behavior has not been compared against a live account for this source.

### Claude status-line parity check — December 11, 2026

This is an analysis of the code, not a fixture-test pass. No code or tests were added: nothing Claude-side is buildable as a parity-safe mapping today.

- Verified by reading the code and the existing Rust unit tests: `claude::RateLimits::from_status_line_json` and `quotas()` map `five_hour` to the session window and `seven_day` to the weekly window, with `remaining = 100 - used_percentage`. Values outside 0–100 or non-finite are skipped, `resets_at` passes through as epoch seconds, the gateway `spend_limit` is never mapped, and the caller supplies the observation time because the payload has none. It is library code only. `main.rs` has no Claude subcommand (`--plan`, `--allowance`, `--models` and the default read all drive Codex), and nothing under `Sources`, `Tests`, `Package.swift` or `Scripts` refers to the status line.
- The shipped Claude display comes from `UsageChecker.fetchUsage`, which reads the claude.ai usage endpoint with the stored session. It produces `ClaudeUsage`: plan type, session and weekly percent as rounded, clamped integers, both reset dates, and a fetch time. Those feed the menu-bar rings and popover, the settings plan label, the next-possible-session countdown, the `claude-weekly` history track, session and weekly threshold alerts, session-available alerts, start-when-available (which needs data under 30 seconds old) and the scheduled-ping exhaustion check (either window at 100).
- Field comparison, by inspection and not yet tested:
  - **Session and weekly percent** can be mapped: shipped used percent is `round(100 - remaining)`, clamped to 0–100. Rust skips an out-of-range window where the shipped parser clamps it, so those inputs would differ.
  - **Reset dates** match for epoch seconds. The shipped parser also accepts milliseconds and ISO strings and drops values at or below 10^9, while Rust passes any value through.
  - **Blocked state** has no Codex-style gap. Claude has no explicit `limit_reached` flag, and the shipped check is the rounded percent reaching 100, which the mapping reproduces once it rounds first.
  - **Plan type** has no status-line source. Replacing the web read would lose the settings plan label and plan badge.
  - **Windows present** differ: the status line omits a window whose reset has passed or that has not been reported yet, while the shipped path reports an error when neither window parses.
- **The Rust path is not wired in, and no Swift consumer exists.** `.web` stays authoritative. Missing before it could be:
  1. A bridge or command that reads status-line data. This is a separate increment, and none was built here. Claude Code only emits the data through a configured `statusLine` command, which the app does not set up or read.
  2. On-demand reads. The status line is produced by a running Claude Code session after its first API response, so the app cannot refresh it when the popover opens or before a ping. The shipped path can, and the scheduled-ping plan requires fresh limits before sending.
  3. Account binding. The status line describes whichever account the Claude Code CLI is signed in to, and the mirrored `rate_limits` object carries no identity. Nothing proves it is the claude.ai organization the app is signed in to, so a reading could be shown for the wrong account.
  4. Plan type, an observation time that survives staleness, and the zero-window behavior would all have to be supplied or changed visibly. The Rust path could at most supplement `.web`, not replace it.
  5. Alert, history and threshold behavior has not been compared against a live account for this source, and no live Claude Code session was read.
- Not verified: no live Claude Code or claude.ai run, and no visual comparison of the menu bar or settings. Both test suites are unchanged and passed before this entry: 193 XCTest cases (107 in `GPTTrackerFeatureTests`, 86 in `CombinedSessionTrackerTests`) plus 3 Swift Testing cases, and 192 Rust tests.

### Codex per-field fallback harness — December 11, 2026

The owner chose a separate, side-by-side build that keeps `.web` for any field the Rust path cannot supply, not a swap. This increment covers Codex only and changes no production file.

- **Added:** the `CodexParityHarness` target (`Sources/CodexParityHarness`), a dependency-free library that no production target, script or other test target references. It takes decoded Rust readings, each with its observation time, and the `.web` values for the same windows, and returns one merged window per session and weekly. Every field (used percent, reset, blocked) is decided on its own, and each result names its source. A Rust field is used only when it is present and fresh; otherwise the `.web` value for that exact field is used, and a field neither source has stays unknown. Stale Rust data is never shown as fresh and never blended in silently. The observation time was already decoded by `CodexAllowanceReading.observedAtUnix`, so the harness carries it as its own field instead of changing the decoder.
- **Staleness policy:** a reading older than 20 minutes, the shipped usage refresh interval, or stamped in the future, counts as unavailable. The policy is a value type, so a developer build can change it.
- **Design choice:** a new target, not a file in `GPTTrackerFeature`. The app's allowance types are internal, so reaching them from a new target would have meant loosening production access levels. Giving the harness its own types leaves production untouched, and tests bridge the two. `HarnessIsolationTests` checks that no shipped source, other test target or script mentions the harness and that only its own test target depends on it. The `CombinedSessionTracker` app does not link it.
- **Correction, December 11 2026, same day:** the claim below that `limit_reached` and plan type/credits are external-data-source limits is wrong and is kept only for the record. Running `codex app-server generate-json-schema` directly against the installed `codex-cli 0.166.0` binary (the same version the December 9 check cites) shows `RateLimitSnapshot` also carries `rateLimitReachedType` (an enum: `rate_limit_reached`, `workspace_owner_credits_depleted`, `workspace_member_credits_depleted`, `workspace_owner_usage_limit_reached`, `workspace_member_usage_limit_reached`), `planType`, `credits` (`CreditsSnapshot`), and `individualLimit` (`SpendControlLimitSnapshot`). `RustCore/src/codex.rs`'s mirror struct deliberately omits all four ("Credits, spend-control limits, and upsells are not allowance windows and are ignored") — a scoping choice made in earlier work, not a gap in what the app-server actually reports. The December 9 check that both passages below rely on evidently did not surface these fields. `limit_reached`, plan type, and credits are therefore addressable by extending the Rust mirror, not external-data-source limits. The paragraphs immediately below predate this correction and are superseded by it; the next increment should extend `RateLimitSnapshot` and redo this analysis.
- ~~`limit_reached` cannot be derived from Rust.~~ The app-server response mirrored in `RustCore/src/codex.rs` (schema from codex-cli 0.166.0, checked on December 9, 2026) has only `usedPercent`, `resetsAt` and `windowDurationMins` per window, plus `limitId` and `limitName`. It has no reached or blocked flag. The one honest signal is used percent at 100, which the app's Rust mapping and the harness already apply. A window below 100 percent that `.web` reports as reached is an external-data-source limit that more Rust code cannot fix, so the harness takes the blocked state from `.web` there and a fresh Rust reading never lowers it. This pass could not re-read the live docs page or run the local `codex app-server generate-json-schema`, because web and shell access were denied, so the field list rests on the repo's earlier schema check. Re-confirm it against a newer Codex build before relying on it.
- ~~Still external-data-source limits (gap 1 and the blocked flag):~~ purchased credits, code-review windows, workspace spend control and plan type exist only on `.web`. The harness merges only the session and weekly windows, so those rows keep coming from `.web`.
- **Verified by tests:** 19 new tests in `CodexParityHarnessTests`. Fresh Rust wins each field it supplies. Stale Rust falls back to `.web` field by field. A fresh reading without a reset takes only the reset from `.web`. Session and weekly are decided independently. Invalid and duplicate readings are handled. An explicit `.web` block survives a fresh Rust reading. A stale 100 percent reading cannot set a block. All-fresh output equals `UsageChecker.codexTracks(fromAllowance:)`, and web-only output equals the web parser. The production refresh path is untouched: `refreshCodexTracksFromRustBridge` and `UsageChecker.fetchUsage` do not mention the harness, which the isolation tests confirm.
- **Not verified:** no live account, no live app-server run, no visual comparison.
- **Still needed before this could be a real side-by-side build** (the other Codex gaps, untouched here, and see the December 11 entry below for the fields that are now captured): (4) `expectedAccountScope` resolution, which must be shown to equal the identity the terminal account reports and not the web account ID; (5) bundling and launching the helper with a configured Codex executable; and an app-side entry point, outside the shipped scheme, that feeds the harness from both sources and shows the merged result next to the shipped one. Alert, history and threshold behavior still needs comparing against a live account.

### Codex reached type, plan and credits captured — December 11, 2026

This corrects the earlier framing of `limit_reached`, plan type and credits as external-data-source limits. They were never missing from the app-server; `RustCore/src/codex.rs` simply did not read them. The schema was generated from the installed `codex-cli 0.166.0` by the task owner, and this entry rests on that schema, not on a live run.

- **Now parsed in Rust:** on the account-wide `rateLimits` snapshot, `rateLimitReachedType` (five values), `planType` (20 values), `credits` (`hasCredits`, `unlimited`, nullable `balance`) and `individualLimit` (workspace spend control: `limit`, `remainingPercent`, `resetsAt`, `used`). On the response, `ordinaryUsageAllowed`, with null kept as unavailable. A reached type or plan type from a newer binary degrades to `other` or `unknown` instead of failing the read; reached stays true. Not captured on purpose: `normalModelSlug` and `rateLimitUpsell`, which are not allowance values.
- **`limit_reached` derivation:** true for any reported reached type; false only when the field is an explicit null and every reported window is validly below 100 percent used; otherwise unknown. An absent field (an older binary), a window at 100 percent with no reported type, or no windows at all stay unknown, so percent alone never decides it. The parser keeps absent and null apart to make this possible.
- **Boundary:** the helper envelope gains an optional `snapshot` object (reached flag and type, plan, credits, spend limit, `ordinaryUsageAllowed`, and the same receipt time as the window rows). The window rows, schema version and identity rules are unchanged. `CodexAllowanceEnvelopeDecoder.boundSnapshotSignals` decodes it with the same bound-and-matching-scope gate as `boundObservations`, rejects unknown keys, wrong types, out-of-range or oversized values and a reached type that contradicts a "not reached" flag. No production call site was changed; `UsageChecker` does not use it.
- **Harness:** `CodexAllowanceFallback.mergeSnapshot` merges `limitReached`, `planType` and `credits` field by field, with a source per field. A fresh Rust field wins, otherwise `.web`, and stale or future-dated Rust data supplies nothing. As with windows, an explicit `.web` reached survives a fresh Rust "not reached", and a fresh Rust "reached" always shows.
- **Verified by tests:** Rust unit tests for every reached type, every plan type, the explicit-null and ambiguous cases, credits and spend-limit shapes, `ordinaryUsageAllowed`, and the envelope render. Swift decoder tests for the same render, fail-closed cases and scope gating, and harness tests for per-field fallback, staleness and an envelope-to-merge pass.
- **Still genuine limits:**
  - Code-review windows are a separate `rateLimitsByLimitId` bucket, not the account-wide `rateLimits` snapshot. That map is still not mapped, deliberately: its buckets can be model- or feature-scoped, and this increment did not establish which bucket id is the code-review one. This is a scoping gap that more Rust could close, not a missing server field.
  - Spend control and credits are captured and decoded, but the harness merge covers only `limitReached`, `planType` and `credits`. There is no `.web` counterpart or merge for `individualLimit` or `ordinaryUsageAllowed` yet, and no UI shows them.
  - Gaps 4 and 5 above are unchanged: account-scope resolution, helper bundling and an app-side entry point. Nothing is wired into the shipped refresh.
  - Not verified: no live account, no live app-server run, no visual comparison.

### Codex account pin: explicit observe, then human confirm — December 11, 2026

**This is a security-relevant trust decision and is open for human review and veto before anything live uses it.** It addresses gap 4 (`expectedAccountScope` resolution) as far as the app-server allows, and it does not close the gap on its own.

**Why a pin is needed.** The task owner's schema check of `codex-cli 0.166.0` found no app-server method that supplies a trusted scope in the format of `account/rateLimits/read`'s `accountId` before the first read. `account/read` returns `email`, `planType` and `workspaceName`, none of which is comparable to that id. The only place the id appears is the still-unscoped rate-limits response. The existing code deliberately never trusts a scope taken from the response it is meant to validate (`EmptyScope`, `AccountMismatch`), and this work keeps that rule.

**Trust model implemented:**

1. **Observe — no trust.** `ais-codex-transport --observe-account` reads `account/rateLimits/read` with no expected-scope enforcement, so it takes `accountId` as unbound, and reads `account/read` on the same live session. It prints the raw `accountId` with `email`, `workspaceName` and `planType`, labeled `confirmed: false` and with the notice "unconfirmed -- requires a human to confirm this is the intended account before it can be pinned." It is observation only: it returns no quota data, and it has no `accountScope`, `route` or `observations` key and a distinct `status` (`unconfirmedObservation`). The existing bound-allowance decoders (`decode`, `boundObservations`, `boundSnapshotSignals`) therefore reject it even when handed its own id as the expected scope. Auth is proven before any rate-limit read, API-key, signed-out, identity-less and usage-based accounts are refused, and a response with no usable `accountId` fails closed. Only the same four read-only methods as `--allowance` are issued, and the timeout arrives as bounded JSON on stdin.
2. **Confirm — a human.** `--confirm-pin` is pure (no child process, no provider contact). Its stdin must repeat every field the person was shown (`accountId`, `email`, `workspaceName` with an explicit null allowed but not omitted, `planType`) and `humanConfirmed: true`. A bare id, a missing field, an unknown key, a non-boolean or false flag, a blank or control-character field or an unknown plan type exits non-zero with no output. Only then does it print the `expectedAccountScope` for later bound `--allowance` reads. In Rust, `ConfirmedAccountPin` can only be built by `confirm_account_pin`.
3. **Swift harness mirror.** `CodexAccountPinBook.confirmAndPin` requires the decoded observation, the same account id, the same `CodexShownIdentity` and `humanConfirmed: true`, and the observation must be no older than 10 minutes and not future-dated. Any difference between what is passed and what was observed fails, so the call cannot carry data that was not displayed. `CodexConfirmedAccountPin` has a file-private initializer. `expectedAccountScope` is `nil` until a pin exists, and observing never sets it.
4. **Account switch.** A later observation with a different `accountId` yields `.accountSwitched` and changes nothing: the old pin stays, and bound reads for the new account are refused under it. Only a fresh observe plus an explicit confirmation of the new account replaces the pin. The Rust `ConfirmedAccountPin::matches` follows the same rule.

**Residual trust, stated plainly.** The pin is only as good as the person's check. The helper cannot prove that the shown email belongs to the shown `accountId` beyond both coming from the same live session, and between observe and confirm the signed-in account could change, which is why the observation age is bounded and why later bound reads still compare the id on every read. No pin is persisted anywhere: the Swift book is in memory, and where and how a pin is stored is undecided.

**Status.** Rust and harness only, with zero UI today. No settings screen, menu, sign-in flow or shipped call path was touched, and `HarnessIsolationTests` now also checks that no shipped source mentions `CodexAccountPin`, `observe-account` or `confirm-pin`. **A real settings UI for the confirmation step is unbuilt and is flagged as a separate, human-reviewed increment** that must exist before any live use, because it is a user-facing identity-trust surface.

**Verified by tests:** 9 Rust unit tests (identity gating, id required, human flag, field requirements, invalid fields, account switch, redacted `Debug`), 4 end-to-end helper tests against a fake app-server (labeled output, read-only methods and auth before rate limits, fail-closed cases, stdin validation, confirm requirements), and 6 harness tests (decoder strictness, observation never read as bound, pin requirements, pin used by the existing scope matching and merge, account switch needing fresh confirmation). Rust tests went from 203 to 216 and harness tests from 25 to 31. No live account or live app-server run.

**Still not live-testable end to end.** Helper bundling and launching with a configured Codex executable (gap 5) is untouched, so nothing can run this against a real account from the app yet.
