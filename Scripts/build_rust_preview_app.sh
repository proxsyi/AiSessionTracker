#!/bin/bash
# Builds the fixture-only "Session Tracker (Rust Preview)" bundle and stops.
# It signs ad hoc, writes beside (never over) the real app's dist output, and
# never starts what it built: the owner launches the bundle themselves.
set -euo pipefail

APP_NAME="Session Tracker (Rust Preview)"
EXECUTABLE="CombinedSessionTrackerRustPreview"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$SCRIPT_DIR"

BUILD_DIR=".build/release"
# Assemble and publish under Hermes scratch, outside file-provider folders.
# TMPDIR may point at the system temp tree, so do not use it for task artifacts.
SCRATCH_ROOT="${HOME}/.hermes/cache/scratch"
mkdir -p "${SCRATCH_ROOT}"
DIST_DIR="${SCRATCH_ROOT}/rust-preview-dist"
DIST_APP_DIR="${DIST_DIR}/${APP_NAME}.app"
WORK_DIR="$(mktemp -d "${SCRATCH_ROOT}/rust-preview-build.XXXXXX")"
APP_DIR="${WORK_DIR}/${APP_NAME}.app"
trap 'rm -rf "${WORK_DIR}"' EXIT

swift build -c release --product "${EXECUTABLE}"

mkdir -p "${APP_DIR}/Contents/MacOS" "${APP_DIR}/Contents/Resources"
cp "${BUILD_DIR}/${EXECUTABLE}" "${APP_DIR}/Contents/MacOS/${EXECUTABLE}"
cp "Resources/RustPreviewInfo.plist" "${APP_DIR}/Contents/Info.plist"
cp "Resources/AppIcon.icns" "${APP_DIR}/Contents/Resources/AppIcon.icns"

PLIST_EXECUTABLE="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "${APP_DIR}/Contents/Info.plist")"
PLIST_BUNDLE_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "${APP_DIR}/Contents/Info.plist")"
[[ "${PLIST_EXECUTABLE}" == "${EXECUTABLE}" ]] || { echo "ERROR: preview plist executable mismatch: ${PLIST_EXECUTABLE}" >&2; exit 1; }
[[ "${PLIST_BUNDLE_ID}" == "com.proxsyi.sessiontracker.rustpreview" ]] || { echo "ERROR: preview bundle identifier mismatch: ${PLIST_BUNDLE_ID}" >&2; exit 1; }

xattr -cr "${APP_DIR}"
find "${APP_DIR}" -name "._*" -delete

# Ad-hoc signing only. No identity lookup and no keychain access.
codesign --force --sign - "${APP_DIR}"
codesign --verify --deep --strict --verbose=2 "${APP_DIR}"

# Replace only this preview's own bundle; the real app's bundle is untouched.
mkdir -p "${DIST_DIR}"
rm -rf "${DIST_APP_DIR}"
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
echo "Bundle ID: com.proxsyi.sessiontracker.rustpreview (fixture data only)"
echo "Launch it yourself from Finder when ready."
