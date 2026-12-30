#!/usr/bin/env bash
#
# secret-intake.test.sh — acceptance for the ways into a model besides a typed prompt (phone text, quick-ask, dashboard questions, task text
# given to the launcher): each goes through the detector the prompt filter uses. The cases are in test/lib/secret_intake_cases.py.
# Hermetic: scratch HOME under $TMP, values assembled at run time, fake claude/tmux/curl on PATH (nothing is started or sent).
#
# Usage: bash test/secret-intake.test.sh   (exit 0 = all hold)
set -uo pipefail

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$SELF_DIR/.." && pwd)"

PASS=0; FAIL=0
ok()  { printf '  \033[32mPASS\033[0m %s\n' "$1"; PASS=$((PASS+1)); }
bad() { printf '  \033[31mFAIL\033[0m %s\n' "$1"; FAIL=$((FAIL+1)); }

TMP="$(mktemp -d "${TMPDIR:-/tmp}/secret-intake.XXXXXX")"
cleanup() { rm -rf "$TMP"; }
trap cleanup EXIT

OUT="$(python3 "$SELF_DIR/lib/secret_intake_cases.py" "$REPO" "$TMP" 2>&1)"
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
case "$OUT" in *CASES-DONE*) : ;; *) bad "the cases script stopped early" ;; esac

echo "--------------------------------------------------------------------"
printf 'RESULT: %d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
