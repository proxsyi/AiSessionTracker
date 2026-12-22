#!/bin/bash
# Build a local, ad-hoc-signed preview without launching it.
# Pass --live-dev for the separately identified, CLI-connected developer build.
# --production assembles but never installs or publishes a Developer ID bundle.
set -euo pipefail

APP_NAME="Session Tracker (Rust Preview)"
BUNDLE_ID="com.proxsyi.sessiontracker.rustpreview"
LIVE_DEV=false
PRODUCTION=false
if [[ "${1:-}" == "--live-dev" && "$#" == 1 ]]; then
    LIVE_DEV=true
    APP_NAME="Session Tracker Rust Dev"
    BUNDLE_ID="${BUNDLE_ID}.menubardev.signin"
elif [[ "${1:-}" == "--production" && "$#" == 1 ]]; then
    PRODUCTION=true
    APP_NAME="Session Tracker"
    BUNDLE_ID="com.proxsyi.sessiontracker"
elif [[ "$#" != 0 ]]; then
    echo "Usage: $0 [--live-dev|--production]" >&2
    exit 2
fi
EXECUTABLE="CombinedSessionTrackerRustPreview"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$SCRIPT_DIR"

BUILD_DIR=".build/release"
# Assemble and publish under Hermes scratch, outside file-provider folders.
# TMPDIR may point at the system temp tree, so do not use it for task artifacts.
SCRATCH_ROOT="${HOME}/.hermes/cache/scratch"
mkdir -p "${SCRATCH_ROOT}"
if [[ "$PRODUCTION" == true ]]; then
    : "${DIST_DIR:?Set DIST_DIR to a staging directory outside application folders}"
else
    DIST_DIR="${SCRATCH_ROOT}/rust-preview-dist"
fi
DIST_APP_DIR="${DIST_DIR}/${APP_NAME}.app"
WORK_DIR="$(mktemp -d "${SCRATCH_ROOT}/rust-preview-build.XXXXXX")"
APP_DIR="${WORK_DIR}/${APP_NAME}.app"
trap 'rm -rf "${WORK_DIR}"' EXIT

if [[ "$PRODUCTION" == true ]]; then
    swift build --disable-automatic-resolution -c release --product "${EXECUTABLE}" -Xswiftc -DTRACKER_PRODUCTION
elif [[ "$LIVE_DEV" == true ]]; then
    swift build --disable-automatic-resolution -c release --product "${EXECUTABLE}" \
        -Xswiftc -DRUST_PREVIEW_DEVELOPMENT_WINDOW -Xswiftc -DRUST_PREVIEW_ENABLE_CODEX_SIGN_IN
else
    swift build --disable-automatic-resolution -c release --product "${EXECUTABLE}"
fi

mkdir -p "${APP_DIR}/Contents/MacOS" "${APP_DIR}/Contents/Resources"
cp "${BUILD_DIR}/${EXECUTABLE}" "${APP_DIR}/Contents/MacOS/${EXECUTABLE}"
if [[ "$PRODUCTION" == true ]]; then
    cp "Resources/Info.plist" "${APP_DIR}/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c "Set :CFBundleExecutable $EXECUTABLE" "$APP_DIR/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c "Set :CFBundleName Ai Session Tracker" "$APP_DIR/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c "Add :TrackerCLIRuntime bool true" "$APP_DIR/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c "Add :TrackerSourceRevision string $(git rev-parse HEAD)" "$APP_DIR/Contents/Info.plist"
else
    cp "Resources/RustPreviewInfo.plist" "${APP_DIR}/Contents/Info.plist"
fi
cp "Resources/AppIcon.icns" "${APP_DIR}/Contents/Resources/AppIcon.icns"
if [[ "$LIVE_DEV" == true ]]; then
    /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $BUNDLE_ID" "$APP_DIR/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c "Set :CFBundleName $APP_NAME" "$APP_DIR/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c "Set :CFBundleDisplayName $APP_NAME" "$APP_DIR/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c "Set :NSHumanReadableCopyright Local development build. Not a release." "$APP_DIR/Contents/Info.plist"
fi
if [[ "$LIVE_DEV" == true || "$PRODUCTION" == true ]]; then
    (cd RustCore && cargo build --release --locked --bin ais-claude-usage --bin ais-multi-account-menu --bin ais-codex-transport --bin ais-codex-cli-ping --bin ais-claude-cli-ping)
    for helper in ais-claude-usage ais-multi-account-menu ais-codex-transport ais-codex-cli-ping ais-claude-cli-ping; do
        install -m 755 "RustCore/target/release/$helper" "$APP_DIR/Contents/Resources/$helper"
    done
    mkdir "$WORK_DIR/claude-cli-build"
    cp Scripts/claude-cli/{package.json,package-lock.json,read.mjs} "$WORK_DIR/claude-cli-build/"
    (cd "$WORK_DIR/claude-cli-build" && npm ci --omit=optional --ignore-scripts --no-fund --no-audit &&
        bun build ./read.mjs --compile --outfile "$APP_DIR/Contents/Resources/ais-claude-cli")
    wake_flags=(-DTRACKER_CLI_WAKE -DTRACKER_PREVIEW_WAKE)
    if [[ "$PRODUCTION" == true ]]; then wake_flags+=(-DTRACKER_PRODUCTION_WAKE); fi
    xcrun clang "${wake_flags[@]}" -O2 -framework CoreFoundation -framework IOKit \
        Sources/SessionPingerWakeHelper/main.c -o "$APP_DIR/Contents/Resources/SessionTrackerPreviewWakeHelper"
    signing=(--force --sign -)
    if [[ "$PRODUCTION" == true ]]; then
        identity="${CODESIGN_IDENTITY:-$(security find-identity -v -p codesigning | sed -n 's/.*"\(Developer ID Application:.* (7JX38C53N8)\)"/\1/p' | head -n 1)}"
        [[ "$identity" == Developer\ ID\ Application:* ]] || { echo "Developer ID Application required." >&2; exit 1; }
        signing=(--force --options runtime --timestamp --sign "$identity")
    fi
    for helper in ais-claude-cli ais-claude-usage ais-multi-account-menu ais-codex-transport ais-codex-cli-ping ais-claude-cli-ping SessionTrackerPreviewWakeHelper; do
        if [[ "$PRODUCTION" == true && "$helper" == ais-claude-cli ]]; then
            codesign "${signing[@]}" --entitlements Resources/ClaudeHelper.entitlements "$APP_DIR/Contents/Resources/$helper"
        else
            codesign "${signing[@]}" "$APP_DIR/Contents/Resources/$helper"
        fi
    done
    if [[ "$PRODUCTION" == true ]]; then
        # Empty input reaches the argument guard without using a CLI account.
        if probe="$("$APP_DIR/Contents/Resources/ais-claude-cli" </dev/null 2>/dev/null)"; then
            echo "ERROR: signed Claude helper unexpectedly accepted empty input." >&2; exit 1
        fi
        [[ "$probe" == '{"error":"invalid_request"}' ]] || {
            echo "ERROR: signed Claude helper failed its startup smoke check." >&2; exit 1;
        }
    fi
fi

PLIST_EXECUTABLE="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "${APP_DIR}/Contents/Info.plist")"
PLIST_BUNDLE_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "${APP_DIR}/Contents/Info.plist")"
[[ "${PLIST_EXECUTABLE}" == "${EXECUTABLE}" ]] || { echo "ERROR: preview plist executable mismatch: ${PLIST_EXECUTABLE}" >&2; exit 1; }
[[ "${PLIST_BUNDLE_ID}" == "$BUNDLE_ID" ]] || { echo "ERROR: preview bundle identifier mismatch: ${PLIST_BUNDLE_ID}" >&2; exit 1; }

xattr -cr "${APP_DIR}"
find "${APP_DIR}" -name "._*" -delete

if [[ "$PRODUCTION" == true ]]; then
    codesign "${signing[@]}" "${APP_DIR}"
    details="$(codesign -d --verbose=4 "${APP_DIR}" 2>&1)"
    grep -qx 'TeamIdentifier=7JX38C53N8' <<< "$details"
else
    codesign --force --sign - "${APP_DIR}"
fi
codesign --verify --deep --strict --verbose=2 "${APP_DIR}"

# Replace only this preview's own bundle; the real app's bundle is untouched.
mkdir -p "${DIST_DIR}"
if [[ "$PRODUCTION" == true && -e "$DIST_APP_DIR" ]]; then
    echo "Production staging path already exists; refusing to replace it." >&2; exit 1
fi
if [[ "$PRODUCTION" != true ]]; then rm -rf "${DIST_APP_DIR}"; fi
COPYFILE_DISABLE=1 ditto --norsrc --noextattr --noqtn "${APP_DIR}" "${DIST_APP_DIR}"

verified=false
for attempt in 1 2 3; do
    xattr -cr "${DIST_APP_DIR}"
    find "${DIST_APP_DIR}" -name "._*" -delete
    if codesign --verify --deep --strict --verbose=2 "${DIST_APP_DIR}"; then
        verified=true
        break
    fi
    sleep 0.2
done
if [[ "${verified}" != true ]]; then
    echo "ERROR: the copied preview app failed strict signature verification." >&2
    exit 1
fi

echo "Built (not launched): ${DIST_APP_DIR}"
echo "Bundle ID: $BUNDLE_ID"
echo "Launch it yourself from Finder when ready."
