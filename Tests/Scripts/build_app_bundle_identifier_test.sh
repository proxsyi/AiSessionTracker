#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SCRATCH_ROOT="${TMPDIR:-$HOME/.hermes/cache/scratch}"
TEST_ROOT="$(mktemp -d "${SCRATCH_ROOT%/}/session-pinger-bundle-validation.XXXXXX")"
trap 'rm -rf "$TEST_ROOT"' EXIT
mkdir -p "$TEST_ROOT/bin" "$TEST_ROOT/tmp"
printf '#!/bin/bash\nprintf "swift-build-reached\\n" >&2\nexit 42\n' > "$TEST_ROOT/bin/swift"
chmod 755 "$TEST_ROOT/bin/swift"

set +e
valid_output="$(env -i HOME="$HOME" PATH="$TEST_ROOT/bin:/usr/bin:/bin" TMPDIR="$TEST_ROOT/tmp" DIST_DIR="$TEST_ROOT/dist" BUNDLE_IDENTIFIER_OVERRIDE=com.proxsyi.sessiontracker.appserver-candidate /bin/bash "$ROOT/Scripts/build_app.sh" 2>&1)"
valid_status=$?
set -e
if [[ "$valid_status" -ne 42 || "$valid_output" != *"swift-build-reached"* || "$valid_output" == *"reverse-DNS"* ]]; then
    printf 'Expected valid bundle ID to reach the mocked Swift build (exit 42); got exit %s:\n%s\n' "$valid_status" "$valid_output" >&2
    exit 1
fi

set +e
invalid_output="$(env -i HOME="$HOME" PATH="$TEST_ROOT/bin:/usr/bin:/bin" TMPDIR="$TEST_ROOT/tmp" DIST_DIR="$TEST_ROOT/dist" BUNDLE_IDENTIFIER_OVERRIDE='bad id' /bin/bash "$ROOT/Scripts/build_app.sh" 2>&1)"
invalid_status=$?
set -e
if [[ "$invalid_status" -ne 1 || "$invalid_output" != *"must be a reverse-DNS identifier"* || "$invalid_output" == *"swift-build-reached"* ]]; then
    printf 'Expected invalid bundle ID to be rejected before build; got exit %s:\n%s\n' "$invalid_status" "$invalid_output" >&2
    exit 1
fi

printf 'PASS: valid candidate bundle ID passes validation; malformed ID is rejected before build.\n'
