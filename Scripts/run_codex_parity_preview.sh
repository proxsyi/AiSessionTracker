#!/usr/bin/env bash
# Human-run, opt-in preview of the Rust Codex account observation.
#
# Run it yourself from a terminal. It is not part of any app build, release
# or test run, and nothing else calls it. It does exactly one live thing, and
# only after you type `yes` at a prompt: it starts the helper's
# `--observe-account` mode, which launches the Codex executable you name and
# reads your signed-in account over the app-server. The helper issues only
# the read-only methods `initialize`, `account/read` and
# `account/rateLimits/read`. No message is sent, so no allowance is spent
# beyond that read.
#
# It never confirms or pins anything for you. Pinning is a separate step you
# run yourself after checking the identity it prints.
#
#   Scripts/run_codex_parity_preview.sh --codex-executable /path/to/codex
#   Scripts/run_codex_parity_preview.sh --codex-executable /path/to/codex --dry-run
#   Scripts/run_codex_parity_preview.sh --help
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HELPER="${ROOT}/RustCore/target/release/ais-codex-transport"

usage() {
    cat <<'USAGE'
usage: run_codex_parity_preview.sh --codex-executable <path> [options] [-- <codex args>]

Builds the Rust helper in release mode, then (only after you type `yes`)
asks it to observe the account your Codex CLI is signed in to and prints
the UNCONFIRMED observation. It then prints, but does not run, the command
that confirms and pins that account.

WARNING: after you confirm, this contacts your real signed-in Codex account
through the Codex app-server. It uses read-only requests and sends no
messages. Run it only when you intend that.

options:
  --codex-executable <path>  The real local `codex` CLI to observe. Required.
  --timeout-secs <n>         Helper timeout, 1-300 (default 30).
  --dry-run                  Check the arguments and print what would happen,
                             then exit. Builds nothing and contacts nothing.
  --help                     Show this text.
  -- <codex args>            Arguments for the Codex executable
                             (default: app-server).

It needs an interactive terminal and refuses to run from a pipe, so it
cannot be answered on your behalf.
USAGE
}

fail() {
    echo "error: $1" >&2
    exit "${2:-2}"
}

CODEX_EXECUTABLE=""
TIMEOUT_SECS=30
DRY_RUN=0
CODEX_ARGS=()

while [ "$#" -gt 0 ]; do
    case "$1" in
        --help|-h) usage; exit 0 ;;
        --codex-executable)
            [ "$#" -ge 2 ] || fail "--codex-executable needs a path"
            CODEX_EXECUTABLE="$2"; shift 2 ;;
        --timeout-secs)
            [ "$#" -ge 2 ] || fail "--timeout-secs needs a number"
            TIMEOUT_SECS="$2"; shift 2 ;;
        --dry-run) DRY_RUN=1; shift ;;
        --) shift; CODEX_ARGS=("$@"); break ;;
        *) usage >&2; fail "unknown argument: $1" ;;
    esac
done

[ -n "${CODEX_EXECUTABLE}" ] || { usage >&2; fail "--codex-executable is required"; }
case "${TIMEOUT_SECS}" in
    ''|*[!0-9]*) fail "--timeout-secs must be a whole number from 1 to 300" ;;
esac
{ [ "${TIMEOUT_SECS}" -ge 1 ] && [ "${TIMEOUT_SECS}" -le 300 ]; } \
    || fail "--timeout-secs must be a whole number from 1 to 300"
[ -f "${CODEX_EXECUTABLE}" ] && [ -x "${CODEX_EXECUTABLE}" ] \
    || fail "not an executable file: ${CODEX_EXECUTABLE}"
CODEX_EXECUTABLE="$(cd "$(dirname "${CODEX_EXECUTABLE}")" && pwd)/$(basename "${CODEX_EXECUTABLE}")"
[ "${#CODEX_ARGS[@]}" -gt 0 ] || CODEX_ARGS=(app-server)

describe_plan() {
    cat <<PLAN
What this will do:
  1. Build the Rust helper (cargo build --release --locked, offline compile).
  2. Ask you to type yes.
  3. Run: ${HELPER} --observe-account ${CODEX_EXECUTABLE} ${CODEX_ARGS[*]}
     with a ${TIMEOUT_SECS}s timeout. This starts your Codex executable and
     contacts your REAL signed-in Codex account with read-only requests.
  4. Print the unconfirmed observation, then print (not run) the confirm command.
PLAN
}

if [ "${DRY_RUN}" -eq 1 ]; then
    echo "Dry run: nothing was built and nothing was contacted."
    describe_plan
    exit 0
fi

# Only a person at a terminal may continue. A pipe or a redirected file could
# be an automated answer, so it is refused before anything is built or run.
if [ ! -t 0 ] || [ ! -t 1 ]; then
    fail "needs an interactive terminal (stdin and stdout). Refusing to run from a pipe or redirect." 3
fi

command -v cargo >/dev/null 2>&1 || fail "cargo is required to build the helper." 1
(cd "${ROOT}/RustCore" && cargo build --release --locked --bin ais-codex-transport)
[ -x "${HELPER}" ] || fail "helper was not built at ${HELPER}" 1
echo "Helper built: ${HELPER}"
echo

describe_plan
echo
echo "This contacts your real signed-in Codex account. Nothing is pinned or"
echo "confirmed for you; you do that yourself afterwards."
printf 'Type yes (exactly) to continue, anything else aborts: '
ANSWER=""
read -r ANSWER || ANSWER=""
if [ "${ANSWER}" != "yes" ]; then
    echo "Aborted. Nothing was contacted."
    exit 1
fi

# The one live call in this script. The timeout travels on stdin as JSON.
set +e
OBSERVATION="$(printf '{"timeoutSecs":%s}' "${TIMEOUT_SECS}" \
    | "${HELPER}" --observe-account "${CODEX_EXECUTABLE}" "${CODEX_ARGS[@]}")"
STATUS=$?
set -e
if [ "${STATUS}" -ne 0 ]; then
    echo "The helper failed (exit ${STATUS}); see its message above. Nothing was pinned." >&2
    exit 1
fi

echo
echo "UNCONFIRMED observation (nothing is pinned):"
echo "${OBSERVATION}"
echo
echo "Check the email, workspace and plan above are the account you meant."
echo "Confirming is a separate manual step this script does not perform. The"
echo "helper's confirm step is pure: it starts no process and contacts nothing."
echo "It must repeat every field you were shown plus humanConfirmed:true, and"
echo "the pin should be made soon after observing (the harness refuses an"
echo "observation older than 10 minutes)."
echo
echo "To confirm, run this yourself. Running it IS your confirmation:"
echo
if command -v jq >/dev/null 2>&1 \
    && CONFIRM_JSON="$(printf '%s' "${OBSERVATION}" | jq -ce '{accountId, email, workspaceName, planType, humanConfirmed: true}' 2>/dev/null)"; then
    printf "  printf '%%s' '%s' | %s --confirm-pin\n" "${CONFIRM_JSON//\'/\'\\\'\'}" "${HELPER}"
else
    echo "  (jq not found, so fill the values from the observation above)"
    printf "  printf '%%s' '{\"accountId\":\"<accountId>\",\"email\":\"<email>\",\"workspaceName\":<name or null>,\"planType\":\"<planType>\",\"humanConfirmed\":true}' | %s --confirm-pin\n" "${HELPER}"
fi
echo
echo "It prints the expectedAccountScope for later bound --allowance reads."
