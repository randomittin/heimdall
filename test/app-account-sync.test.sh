#!/usr/bin/env bash
# test/app-account-sync.test.sh -- the laptop relay client's half of GitHub auto-login (docs/superpowers/specs/2026-12-26-github-auto-login.md,
# task L2): the REAL bin/heimdall-relay-client against the fake relay (test/lib/fake_relay_code.py), and the fake relay against
# relay/contract/account-sessions.json. Hermetic: a throwaway HOME that is also the account database's home (pwd is patched in the case
# processes and in every client they start), a loopback relay, obviously fake tokens; nothing reads or writes the real ~/.heimdall, the live
# relay or the real GitHub. The cases are test/lib/app_account_sync_cases.py, each a process of its own, six at a time (test/lib/case_pool.py).
set -u

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CASES="$REPO/test/lib/app_account_sync_cases.py"
RUNNER="$REPO/test/lib/case_pool.py"
CLIENT="$REPO/bin/heimdall-relay-client"

PASS=0
FAIL=0
N=0
ok()  { N=$((N + 1)); PASS=$((PASS + 1)); printf '  ok   %d. %s\n' "$N" "$1"; }
bad() { N=$((N + 1)); FAIL=$((FAIL + 1)); printf '  FAIL %d. %s\n' "$N" "$1"; }

echo "app-account-sync (bin/heimdall-relay-client: GitHub auto-login)"

for f in "$CASES" "$RUNNER" "$CLIENT" "$REPO/test/lib/fake_relay_code.py" "$REPO/test/lib/pair_code_harness.py" "$REPO/test/lib/private-tmp.sh" \
         "$REPO/bin/lib/hmd_account_sync.py" "$REPO/relay/contract/account-sessions.json"; do
  if [ ! -e "$f" ]; then
    printf 'FATAL: required file missing: %s\n' "$f" >&2
    printf '\n0 passed, 1 failed\n'
    exit 1
  fi
done
for tool in python3 git openssl; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    printf 'FATAL: required tool missing: %s\n' "$tool" >&2
    printf '\n0 passed, 1 failed\n'
    exit 1
  fi
done

# shellcheck source=lib/private-tmp.sh disable=SC1091  # the default run never opens sourced files
. "$REPO/test/lib/private-tmp.sh" && hmd_private_tmp app-account-sync || exit 1
unset HMD_ACCOUNT_SYNC HMD_TEST_CANONICAL_HOME SSL_CERT_FILE SSL_CERT_DIR SSLKEYLOGFILE

if grep -q 'hmd_account_sync' "$CLIENT"; then
  ok "the relay client uses bin/lib/hmd_account_sync.py"
else
  bad "bin/heimdall-relay-client does not load hmd_account_sync"
fi
if grep -nE 'create_default_context\(|_create_default_https_context' "$CLIENT" >"$TMPDIR/tls.out"; then
  bad "the relay client builds a TLS context the environment can steer: $(head -2 "$TMPDIR/tls.out")"
else
  ok "the relay client builds no TLS context the environment can steer"
fi

python3 "$RUNNER" "$TMPDIR" "account=$CASES" >"$TMPDIR/pool.log" 2>&1
pool_rc=$?
grep -E '^  (ok|FAIL) ' "$TMPDIR/account.out" 2>/dev/null
tally="$(grep -E '^[0-9]+ passed, [0-9]+ failed$' "$TMPDIR/account.out" 2>/dev/null | tail -1)"
if [ "$pool_rc" = 0 ] && printf '%s' "$tally" | grep -q ' 0 failed$'; then
  ok "cases: $tally"
else
  bad "cases failed (pool exit $pool_rc, tally '${tally:-none}')"
  grep -vE '^  (ok|FAIL) ' "$TMPDIR/account.out" "$TMPDIR/pool.log" 2>/dev/null | grep -E 'Traceback|Error|^  ' | head -30
fi

echo ""
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
