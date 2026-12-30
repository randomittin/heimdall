#!/usr/bin/env bash
#
# hmd-secret.test.sh — acceptance for `hmd secret set|list|run|push` (bin/heimdall-secret, bin/lib/hmd_secret.py): the safe way to keep a key
# out of the chat. The cases are in test/lib/hmd_secret_cases.py. Hermetic: scratch HOME and repositories under $TMP, values assembled at run
# time, `ssh` is a fake on PATH (no server is touched).
#
# Usage: bash test/hmd-secret.test.sh   (exit 0 = all hold)
set -uo pipefail

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$SELF_DIR/.." && pwd)"

PASS=0; FAIL=0
ok()  { printf '  \033[32mPASS\033[0m %s\n' "$1"; PASS=$((PASS+1)); }
bad() { printf '  \033[31mFAIL\033[0m %s\n' "$1"; FAIL=$((FAIL+1)); }

TMP="$(mktemp -d "${TMPDIR:-/tmp}/hmd-secret.XXXXXX")"
cleanup() { rm -rf "$TMP"; }
trap cleanup EXIT

OUT="$(python3 "$SELF_DIR/lib/hmd_secret_cases.py" "$REPO" "$TMP" 2>&1)"
while IFS= read -r line; do
  case "$line" in
    "PASS "*) ok "${line#PASS }" ;;
    "FAIL "*) bad "${line#FAIL }" ;;
    CASES-DONE) ok "every case ran to the end" ;;
    *) printf '  %s\n' "$line" ;;
  esac
done <<EOF_CASES
$OUT
EOF_CASES
# A crash half way through must not read as a short green run.
case "$OUT" in *CASES-DONE*) : ;; *) bad "the cases script stopped early" ;; esac

echo "--------------------------------------------------------------------"
printf 'RESULT: %d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
