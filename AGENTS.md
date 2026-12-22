# AI Session Tracker contributor rules

Follow the project Coding Rules in Notion before editing or releasing. Keep
`main` deployable, work on a focused `feat/` or `fix/` branch, inspect the
working tree and file history before changes, and make atomic conventional
commits. Stage explicit paths only. Do not push unless the owner explicitly
asks for a push.

The GitHub repository is `proxsyi/AiSessionTracker`. Only the combined
Session Tracker is released from `main`; the separate Claude and GPT apps
are discontinued. Claude and Codex profiles are supported inside the combined
app. Do not tag or publish standalone apps.

Session Tracker uses `com.proxsyi.sessiontracker`, `tracker-v*`, and
`SessionTracker.app.zip`. Use Developer ID Application signing with hardened
runtime and notarization. Run `NOTARY_PROFILE="..." ./Scripts/release.sh --prepare`
for a non-publishing candidate or `--publish` from clean, synced main for an
approved release. Verify the updater repository, tag prefix, asset, bundle ID,
Team ID, signature, and notarization before release. Keep build artifacts outside
file-provider folders.

Do not migrate credentials by copying raw tokens or Keychain records. Preserve
the old app’s wake alarms until the user explicitly hands them off. The combined
CLI schedule must not cancel wake events owned by a different app or build.
