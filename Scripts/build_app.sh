#!/bin/bash
set -euo pipefail

APP_NAME="Session Tracker"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$SCRIPT_DIR"

BUILD_DIR=".build/release"
DIST_DIR="${DIST_DIR:-dist}"
BUNDLE_IDENTIFIER_OVERRIDE="${BUNDLE_IDENTIFIER_OVERRIDE:-}"
if [[ -n "${BUNDLE_IDENTIFIER_OVERRIDE}" && ! "${BUNDLE_IDENTIFIER_OVERRIDE}" =~ ^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$ ]]; then
    echo "ERROR: BUNDLE_IDENTIFIER_OVERRIDE must be a reverse-DNS identifier." >&2
    exit 1
fi
if [[ "${INSTALLABLE_TERMINAL_CANDIDATE:-0}" == "1" ]] &&
   [[ "${BUNDLE_TERMINAL_METADATA:-0}" != "1" || "${BUNDLE_IDENTIFIER_OVERRIDE}" != "com.proxsyi.sessiontracker.appserver-candidate" || "${DISTRIBUTION:-0}" == "1" ]]; then
    echo "ERROR: a local terminal install requires the isolated development build and terminal helpers." >&2
    exit 1
fi
DIST_APP_DIR="${DIST_DIR}/${APP_NAME}.app"
WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/session-pinger-build.XXXXXX")"
APP_DIR="${WORK_DIR}/${APP_NAME}.app"
trap 'rm -rf "${WORK_DIR}"' EXIT

swift build -c release

# Rust local-data helpers are built from the in-repo RustCore crate and
# bundled beside the wake helper. The Claude status-line exporter reads only
# user-provided JSON on stdin; it makes no provider calls. Fails the build if
# cargo or either helper is unavailable — never package a stale or missing
# binary. Neither helper changes the production web usage path by itself.
command -v cargo >/dev/null 2>&1 || { echo "ERROR: cargo is required to build the Rust helpers." >&2; exit 1; }
(cd RustCore && cargo build --release --locked --bin ais-codex-transport --bin ais-claude-statusline)
for helper in ais-codex-transport ais-claude-statusline; do
    test -x "RustCore/target/release/${helper}" || { echo "ERROR: ${helper} helper was not built." >&2; exit 1; }
done

# The combined tracker is a third, separately identified product. Building it
# never removes either standalone app from dist or /Applications.
rm -rf "${DIST_APP_DIR}"
mkdir -p "${APP_DIR}/Contents/MacOS"
mkdir -p "${APP_DIR}/Contents/Resources"

cp "${BUILD_DIR}/CombinedSessionTracker" "${APP_DIR}/Contents/MacOS/CombinedSessionTracker"
cp "${BUILD_DIR}/SessionPingerWakeHelper" "${APP_DIR}/Contents/Resources/SessionPingerWakeHelper"
chmod 755 "${APP_DIR}/Contents/Resources/SessionPingerWakeHelper"
cp "RustCore/target/release/ais-codex-transport" "${APP_DIR}/Contents/Resources/ais-codex-transport"
chmod 755 "${APP_DIR}/Contents/Resources/ais-codex-transport"
cp "RustCore/target/release/ais-claude-statusline" "${APP_DIR}/Contents/Resources/ais-claude-statusline"
chmod 755 "${APP_DIR}/Contents/Resources/ais-claude-statusline"
if [[ "${BUNDLE_TERMINAL_METADATA:-0}" == "1" ]]; then
    if [[ "${BUNDLE_IDENTIFIER_OVERRIDE}" != "com.proxsyi.sessiontracker.appserver-candidate" || "${DISTRIBUTION:-0}" == "1" ]]; then
        echo "ERROR: CLI metadata packaging is restricted to the isolated candidate." >&2
        exit 1
    fi
    xcrun clang -DTRACKER_CLI_WAKE -O2 -framework CoreFoundation -framework IOKit \
        Sources/SessionPingerWakeHelper/main.c -o "${APP_DIR}/Contents/Resources/SessionTrackerCLIWakeHelper"
    command -v npm >/dev/null 2>&1 && command -v bun >/dev/null 2>&1 || { echo "ERROR: npm and Bun are required on the build machine." >&2; exit 1; }
    (cd RustCore && cargo build --release --locked --bin ais-claude-usage --bin ais-claude-cli-ping --bin ais-codex-cli-ping)
    for helper in ais-claude-usage ais-claude-cli-ping ais-codex-cli-ping; do
        cp "RustCore/target/release/${helper}" "${APP_DIR}/Contents/Resources/${helper}"
        chmod 755 "${APP_DIR}/Contents/Resources/${helper}"
    done
    mkdir "${WORK_DIR}/claude-cli-build"
    cp Scripts/claude-cli/{package.json,package-lock.json,read.mjs} "${WORK_DIR}/claude-cli-build/"
    (cd "${WORK_DIR}/claude-cli-build" && npm ci --omit=optional --ignore-scripts --no-fund --no-audit &&
        bun build ./read.mjs --compile --outfile "${APP_DIR}/Contents/Resources/ais-claude-cli")
    chmod 755 "${APP_DIR}/Contents/Resources/ais-claude-cli"
fi
cp "Resources/Info.plist" "${APP_DIR}/Contents/Info.plist"
if [[ -n "${BUNDLE_IDENTIFIER_OVERRIDE}" ]]; then
    /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier ${BUNDLE_IDENTIFIER_OVERRIDE}" "${APP_DIR}/Contents/Info.plist"
fi
if [[ "${INSTALLABLE_TERMINAL_CANDIDATE:-0}" == "1" ]]; then
    /usr/libexec/PlistBuddy -c "Add :TrackerInstalledTerminalCandidate bool true" "${APP_DIR}/Contents/Info.plist"
    REVISION="$(git rev-parse HEAD)"
    /usr/libexec/PlistBuddy -c "Add :TrackerSourceRevision string ${REVISION}" "${APP_DIR}/Contents/Info.plist"
fi
cp "Resources/AppIcon.icns" "${APP_DIR}/Contents/Resources/AppIcon.icns"

# Strip Finder metadata / extended attributes before signing. codesign
# refuses to sign a bundle containing them ("resource fork, Finder
# information, or similar detritus not allowed"). Newer macOS versions add
# provenance/quarantine xattrs to copied files, so always clean first.
xattr -cr "${APP_DIR}"
find "${APP_DIR}" -name "._*" -delete

# Distribution builds require Developer ID Application signing; development
# builds may use the local Apple Development identity for on-device testing.
AVAILABLE_IDENTITIES="$(security find-identity -v -p codesigning)"
if [[ -n "${CODESIGN_IDENTITY:-}" ]]; then
    SIGN_IDENTITY="${CODESIGN_IDENTITY}"
elif [[ "${DISTRIBUTION:-0}" == "1" && "${AVAILABLE_IDENTITIES}" == *"Developer ID Application:"* ]]; then
    SIGN_IDENTITY="$(printf '%s\n' "${AVAILABLE_IDENTITIES}" | sed -n 's/.*"\(Developer ID Application:.*\)"/\1/p' | head -n 1)"
elif [[ "${AVAILABLE_IDENTITIES}" == *"Apple Development:"* ]]; then
    SIGN_IDENTITY="$(printf '%s\n' "${AVAILABLE_IDENTITIES}" | sed -n 's/.*"\(Apple Development:.*\)"/\1/p' | head -n 1)"
else
    SIGN_IDENTITY="Session Pinger Signing"
fi
if [[ "${DISTRIBUTION:-0}" == "1" && "${SIGN_IDENTITY}" != Developer\ ID\ Application:* ]]; then
    echo "ERROR: distribution builds require a Developer ID Application certificate." >&2
    exit 1
fi
if printf '%s\n' "${AVAILABLE_IDENTITIES}" | grep -Fq "${SIGN_IDENTITY}"; then
    echo "Signing with identity: ${SIGN_IDENTITY}"
    if [[ "${DISTRIBUTION:-0}" == "1" ]]; then
        codesign --force --options runtime --timestamp --sign "${SIGN_IDENTITY}" "${APP_DIR}/Contents/Resources/SessionPingerWakeHelper"
        codesign --force --options runtime --timestamp --sign "${SIGN_IDENTITY}" "${APP_DIR}/Contents/Resources/ais-codex-transport"
        codesign --force --options runtime --timestamp --sign "${SIGN_IDENTITY}" "${APP_DIR}/Contents/Resources/ais-claude-statusline"
        if [[ -x "${APP_DIR}/Contents/Resources/ais-claude-usage" ]]; then
            codesign --force --options runtime --timestamp --sign "${SIGN_IDENTITY}" "${APP_DIR}/Contents/Resources/ais-claude-usage"
            codesign --force --options runtime --timestamp --sign "${SIGN_IDENTITY}" "${APP_DIR}/Contents/Resources/ais-claude-cli-ping"
            codesign --force --options runtime --timestamp --sign "${SIGN_IDENTITY}" "${APP_DIR}/Contents/Resources/ais-codex-cli-ping"
            codesign --force --options runtime --timestamp --sign "${SIGN_IDENTITY}" "${APP_DIR}/Contents/Resources/ais-claude-cli"
        fi
        codesign --force --options runtime --timestamp --sign "${SIGN_IDENTITY}" "${APP_DIR}"
    else
        codesign --force --sign "${SIGN_IDENTITY}" "${APP_DIR}/Contents/Resources/SessionPingerWakeHelper"
        codesign --force --sign "${SIGN_IDENTITY}" "${APP_DIR}/Contents/Resources/ais-codex-transport"
        codesign --force --sign "${SIGN_IDENTITY}" "${APP_DIR}/Contents/Resources/ais-claude-statusline"
        if [[ -x "${APP_DIR}/Contents/Resources/ais-claude-usage" ]]; then
            codesign --force --sign "${SIGN_IDENTITY}" "${APP_DIR}/Contents/Resources/ais-claude-usage"
            codesign --force --sign "${SIGN_IDENTITY}" "${APP_DIR}/Contents/Resources/ais-claude-cli-ping"
            codesign --force --sign "${SIGN_IDENTITY}" "${APP_DIR}/Contents/Resources/ais-codex-cli-ping"
            codesign --force --sign "${SIGN_IDENTITY}" "${APP_DIR}/Contents/Resources/ais-claude-cli"
        fi
        if [[ -x "${APP_DIR}/Contents/Resources/SessionTrackerCLIWakeHelper" ]]; then
            codesign --force --sign "${SIGN_IDENTITY}" "${APP_DIR}/Contents/Resources/SessionTrackerCLIWakeHelper"
        fi
        codesign --force --sign "${SIGN_IDENTITY}" "${APP_DIR}"
    fi
else
    echo "WARNING: code-signing identity \"${SIGN_IDENTITY}\" not found -- using ad-hoc signing."
    echo "         The keychain will re-prompt on every update until this identity exists."
    codesign --force --sign - "${APP_DIR}/Contents/Resources/SessionPingerWakeHelper"
    codesign --force --sign - "${APP_DIR}/Contents/Resources/ais-codex-transport"
    codesign --force --sign - "${APP_DIR}/Contents/Resources/ais-claude-statusline"
        if [[ -x "${APP_DIR}/Contents/Resources/ais-claude-usage" ]]; then
            codesign --force --sign - "${APP_DIR}/Contents/Resources/ais-claude-usage"
            codesign --force --sign - "${APP_DIR}/Contents/Resources/ais-claude-cli-ping"
            codesign --force --sign - "${APP_DIR}/Contents/Resources/ais-codex-cli-ping"
            codesign --force --sign - "${APP_DIR}/Contents/Resources/ais-claude-cli"
        fi
    if [[ -x "${APP_DIR}/Contents/Resources/SessionTrackerCLIWakeHelper" ]]; then
        codesign --force --sign - "${APP_DIR}/Contents/Resources/SessionTrackerCLIWakeHelper"
    fi
    codesign --force --sign - "${APP_DIR}"
fi

codesign --verify --deep --strict --verbose=2 "${APP_DIR}"

# Assemble and sign outside Documents so Finder cannot race codesign by
# attaching com.apple.FinderInfo midway through signing. Copy the finished
# bundle back without resource forks or extended attributes, then verify the
# exact artifact the user will launch.
mkdir -p "${DIST_DIR}"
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
    echo "ERROR: the copied app failed strict signature verification." >&2
    exit 1
fi

echo "Built: ${DIST_APP_DIR}"
echo "Move it into /Applications, then double-click to launch."
