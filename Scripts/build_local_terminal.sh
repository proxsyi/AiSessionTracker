#!/bin/bash
set -euo pipefail

# Local combined candidate only. The public release train remains separate.
here="$(cd "$(dirname "$0")" && pwd)"
export BUNDLE_IDENTIFIER_OVERRIDE=com.proxsyi.sessiontracker.appserver-candidate
export BUNDLE_TERMINAL_METADATA=1
export INSTALLABLE_TERMINAL_CANDIDATE=1
exec "$here/build_app.sh"
