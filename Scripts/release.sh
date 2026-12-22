#!/bin/bash
set -euo pipefail

# Only the combined Session Tracker is distributed. The other app products are
# retained in repository history, not built, tagged, or published here.
cd "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MODE="${1:---prepare}"
[[ "$#" -le 1 && ( "$MODE" == "--prepare" || "$MODE" == "--publish" ) ]] || {
    echo "Usage: NOTARY_PROFILE=profile $0 [--prepare|--publish]" >&2; exit 2;
}
[[ -z "$(git status --porcelain --untracked-files=no)" ]] || {
    echo "Commit tracked changes before packaging." >&2; exit 1;
}
[[ -n "${NOTARY_PROFILE:-}" ]] || { echo "Set NOTARY_PROFILE to your stored notarytool profile label." >&2; exit 1; }
if [[ "$MODE" == "--publish" ]]; then
    [[ "$(git branch --show-current)" == "main" ]] || { echo "Publish only from main." >&2; exit 1; }
    [[ "$(git ls-remote --exit-code origin refs/heads/main | cut -f1)" == "$(git rev-parse HEAD)" ]] || {
        echo "Local main must match GitHub main exactly." >&2; exit 1;
    }
fi

REPO="proxsyi/AiSessionTracker"
VERSION=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Resources/Info.plist)
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "Invalid release version." >&2; exit 1; }
TAG="tracker-v$VERSION"
SHA="$(git rev-parse HEAD)"
NOTES="$(awk -v heading="## v$VERSION" '$0 == heading || index($0, heading " ") == 1 { active=1; next } /^## / { active=0 } active' CHANGELOG.md)"
[[ -n "$NOTES" ]] || { echo "Missing changelog for $TAG." >&2; exit 1; }
xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" >/dev/null

mkdir -p "$HOME/.hermes/cache/scratch"
ROOT="$(mktemp -d "$HOME/.hermes/cache/scratch/session-tracker-release.XXXXXX")"
APP="$ROOT/build/Session Tracker.app"
ASSET="SessionTracker.app.zip"
ZIP="$ROOT/$ASSET"
VERIFY="$ROOT/verify"

swift test --parallel
cargo test --manifest-path RustCore/Cargo.toml --locked
DIST_DIR="$ROOT/build" Scripts/build_rust_preview_app.sh --production

plist() { /usr/libexec/PlistBuddy -c "Print :$2" "$1/Contents/Info.plist"; }
verify_bundle() {
    local app="$1" details
    [[ "$(plist "$app" CFBundleIdentifier)" == "com.proxsyi.sessiontracker" ]]
    [[ "$(plist "$app" CFBundleShortVersionString)" == "$VERSION" ]]
    [[ "$(plist "$app" TrackerSourceRevision)" == "$SHA" ]]
    [[ "$(plist "$app" TrackerCLIRuntime)" == "true" ]]
    codesign --verify --deep --strict "$app"
    details="$(codesign -d --verbose=4 "$app" 2>&1)"
    grep -qx 'TeamIdentifier=7JX38C53N8' <<< "$details"
    grep -q '^Authority=Developer ID Application:' <<< "$details"
    grep -q '^Runtime Version=' <<< "$details"
}
verify_bundle "$APP"
package() { COPYFILE_DISABLE=1 ditto -c -k --norsrc --noextattr --noqtn --noacl --keepParent "$APP" "$ZIP"; }
package
xcrun notarytool submit "$ZIP" --keychain-profile "$NOTARY_PROFILE" --wait
xcrun stapler staple "$APP"
rm "$ZIP"
package
mkdir "$VERIFY"
ditto -x -k --norsrc --noextattr --noqtn "$ZIP" "$VERIFY"
EXTRACTED="$VERIFY/Session Tracker.app"
verify_bundle "$EXTRACTED"
xcrun stapler validate "$EXTRACTED"
spctl --assess --type execute --verbose=4 "$EXTRACTED"
shasum -a 256 "$ZIP"
printf 'Verified %s at %s\n' "$TAG" "$ZIP"

if [[ "$MODE" == "--publish" ]]; then
    if git ls-remote --exit-code origin "refs/tags/$TAG" >/dev/null; then
        echo "Tag already exists. Refusing to overwrite it or an existing release." >&2; exit 1
    fi
    gh release create "$TAG" "$ZIP" --repo "$REPO" --target "$SHA" --title "Ai Session Tracker $VERSION" --notes "$NOTES" --draft
    mkdir "$ROOT/download"
    gh release download "$TAG" --repo "$REPO" --pattern "$ASSET" --dir "$ROOT/download"
    cmp "$ZIP" "$ROOT/download/$ASSET"
    gh release edit "$TAG" --repo "$REPO" --draft=false
    gh release view "$TAG" --repo "$REPO" --json url,isDraft,tagName,assets
fi
