#!/bin/bash
set -euo pipefail
# Retained entry point for existing callers; this now packages only Session Tracker.
exec "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/release.sh" "$@"
