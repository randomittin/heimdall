#!/usr/bin/env bash
# own-home.test.sh: a suite that sources test/lib/own-home.sh runs in homes of its own, and is red when the person's own hmd folder changed meanwhile.
#
# Every run below is given a folder that plays the account's own home (HMD_TEST_ACCOUNT_HOME, the seam test/run-all.sh has for its own guard) and one that plays
# the caller's HOME, so neither this suite nor a helper that has stopped working reaches the home of the person running it: a fixture goes no further when the
# helper is not there, or when hmd does not take the stand-in it was given for the account's own home.
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
HELPER="$REPO/test/lib/own-home.sh"
W="$(cd "$(mktemp -d "${TMPDIR:-/tmp}/hmd-own-home-test.XXXXXX")" && pwd -P)"
trap 'rm -rf "$W"' EXIT

PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  PASS: %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  FAIL: %s\n' "$1"; [ -z "${2:-}" ] || printf '%s\n' "$2" | head -12 | sed 's/^/        /'; }

ACCOUNT="$W/account"; CALLER="$W/caller"; NAMED="$W/named"; mkdir -p "$W/tmp" "$W/suites"
fresh() { rm -rf "$ACCOUNT" "$CALLER" "$NAMED"; mkdir -p "$ACCOUNT/.heimdall/app" "$CALLER/.heimdall" "$NAMED"; }
listing() { ( cd "$W" && find account caller named -exec ls -ldT {} + 2>/dev/null || find account caller named -exec ls -ld --time-style=full-iso {} + ) | LC_ALL=C sort; }

# suite NAME: a small suite, its body on stdin, as test/*.test.sh source the helper.
suite() { { printf '#!/usr/bin/env bash\nset -uo pipefail\n. "%s" || exit 99\nREPO="%s"; ACCOUNT="%s"; CALLER="%s"; NAMED="%s"; W="%s"\n' "$HELPER" "$REPO" "$ACCOUNT" "$CALLER" "$NAMED" "$W"; cat; } > "$W/suites/$1"; }
# run NAME [ARG...]: that suite as a person starts it: OUT, RC. RUN_ENV: more settings for it.
RUN_ENV=()
run() {
  local name="$1"; shift
  OUT="$(env -u HMD_TEST_OWN_HOME -u HMD_TEST_CANONICAL_HOME -u RUN_ALL_LEAK_FILE HMD_TEST_ACCOUNT_HOME="$ACCOUNT" HOME="$CALLER" HEIMDALL_HOME="$NAMED" TMPDIR="$W/tmp" \
    ${RUN_ENV[@]+"${RUN_ENV[@]}"} bash "$W/suites/$name" "$@" 2>&1)"; RC=$?
}

echo "== the suite gets homes of its own =="
fresh
suite homes <<'EOF'
printf 'HOME=%s\nHEIMDALL_HOME=%s\nSTANDIN=%s\nARGS=%s\nSTDIN=%s\n' "$HOME" "${HEIMDALL_HOME-(unset)}" "$HMD_TEST_CANONICAL_HOME" "$*" "$(cat)"
python3 -I -B -c 'import sys; sys.path.insert(0, sys.argv[1]); import hmd_pair_optin as p; print("OWN=%s" % p._own_home())' "$REPO/bin/lib"
exit 7
EOF
run homes one 'two words' <<<'typed in'
value() { printf '%s\n' "$OUT" | sed -n "s/^$1=//p"; }
case "$(value HOME)" in "$W/tmp/"*/home) ok "HOME is a folder of its own" ;; *) bad "HOME is not a folder of its own" "$OUT" ;; esac
[ "$(value HEIMDALL_HOME)" = "(unset)" ] && ok "HEIMDALL_HOME is not passed on: hmd uses the .heimdall of the HOME a scenario has" || bad "HEIMDALL_HOME was passed on" "$OUT"
[ -n "$(value STANDIN)" ] && [ "$(value OWN)" = "$(value STANDIN)" ] && ok "hmd takes the stand-in for the account's own home" || bad "hmd does not take the stand-in for the account's own home" "$OUT"
[ "$(value ARGS)" = "one two words" ] && [ "$(value STDIN)" = "typed in" ] && ok "arguments and stdin reach the suite" || bad "arguments or stdin did not reach the suite" "$OUT"
[ "$RC" -eq 7 ] && ok "the suite's own exit status is passed on" || bad "the suite exited 7, its caller saw $RC" "$OUT"
[ -z "$(ls -A "$W/tmp")" ] && ok "nothing of it stays behind" || bad "left behind: $(ls -A "$W/tmp")"

echo "== what hmd records goes there =="
fresh; before="$(listing)"
suite records <<'EOF'
own="$(python3 -I -B -c 'import sys; sys.path.insert(0, sys.argv[1]); import hmd_pair_optin as p; print(p._own_home())' "$REPO/bin/lib")"
[ -n "$HMD_TEST_CANONICAL_HOME" ] && [ "$own" = "$HMD_TEST_CANONICAL_HOME" ] || { echo "no believed stand-in: $own"; exit 98; }
D="$HOME/repo"; mkdir -p "$D/.heimdall/ui" && git init -q "$D" || exit 97
python3 -I -B "$REPO/bin/lib/hmd_pair_optin.py" off --repo "$D" || exit 96
. "$REPO/test/lib/trust-repo.sh" && trust_repo "$D" || exit 95
printf '{"id":"a1","ts":1,"text":"hello there","source":"test"}\n' | HEIMDALL_HOME="$HOME/.heimdall" python3 -I "$REPO/test/lib/seal-line.py" "$D" > "$D/.heimdall/ui/inbox.jsonl"
printf '{"hook_event_name":"UserPromptSubmit","cwd":"%s"}' "$D" | "$REPO/bin/heimdall-inbox-deliver" prompt --repo "$D" | grep -q 'hello there' || exit 94
count() { find "$@" -type f 2>/dev/null | wc -l | tr -d ' '; }
echo "records: pairing $(count "$HOME/.heimdall/app/pair-optin" "$HMD_TEST_CANONICAL_HOME/app/pair-optin"), trust $(count "$HOME/.heimdall/repo-trust" -name '*.json'), seals $(count "$HOME/.heimdall/app/inbox-seals")"
EOF
run records
[ "$RC" -eq 0 ] && printf '%s\n' "$OUT" | grep -qx 'records: pairing 2, trust 1, seals 1' && ok "a refused pairing, a trusted repository and a delivered message are recorded in the suite's homes" || bad "the records are not where they belong (exit $RC)" "$OUT"
[ "$before" = "$(listing)" ] && ok "the account's home, HOME and HEIMDALL_HOME of the caller are as they were" || bad "a folder of the caller changed" "$(diff <(printf '%s\n' "$before") <(listing))"

echo "== a suite that reaches the person's folder is red =="
suite writes <<'EOF'
mkdir -p "$(dirname "$1")" && printf 'x\n' >> "$1"
EOF
STORES="app/pair-optin/0123456789abcdef app/relay-approved/0123456789abcdef app/inbox-seals app/inbox-seals.lock app/inbox-answer.key repo-trust/0123.json context-sync.consent context-sync.told skills-config.json plugin-suggest.json ai-backend"
said() { [ "$RC" -eq 1 ] && printf '%s\n' "$OUT" | grep -F -- "$2 " | grep -q "^ *$1 "; }   # said WORD FILE: the suite is red, and says of FILE that it is new, changed or gone
missed=""
for store in $STORES; do
  fresh; run writes "$ACCOUNT/.heimdall/$store"; said new "$ACCOUNT/.heimdall/$store" || missed="$missed $store(exit $RC)"
done
[ -z "$missed" ] && ok "a new record in the account's home, in each of its stores: red, and named" || bad "not noticed:$missed" "$OUT"
fresh; run writes "$CALLER/.heimdall/skills-config.json"
said new "$CALLER/.heimdall/skills-config.json" && ok "...also under the caller's HOME" || bad "a write under the caller's HOME was not noticed" "$OUT"
fresh; run writes "$NAMED/app/inbox-seals"
said new "$NAMED/app/inbox-seals" && ok "...and in the folder HEIMDALL_HOME named" || bad "a write in the caller's HEIMDALL_HOME was not noticed" "$OUT"
fresh; printf 'mine\n' > "$ACCOUNT/.heimdall/app/inbox-seals"; run writes "$ACCOUNT/.heimdall/app/inbox-seals"
said changed "$ACCOUNT/.heimdall/app/inbox-seals" && ok "a record written again: red" || bad "a record written again was not noticed (exit $RC)" "$OUT"
[ "$(cat "$ACCOUNT/.heimdall/app/inbox-seals")" = "$(printf 'mine\nx')" ] && ok "...and nothing there is restored or removed" || bad "the check changed the record"
suite removes <<'EOF'
rm -f "$1"
EOF
fresh; printf 'mine\n' > "$ACCOUNT/.heimdall/ai-backend"; run removes "$ACCOUNT/.heimdall/ai-backend"
said gone "$ACCOUNT/.heimdall/ai-backend" && ok "a record that is gone: red" || bad "a removed record was not noticed (exit $RC)" "$OUT"
fresh; mkdir -p "$ACCOUNT/.heimdall/app/sessions"; run writes "$ACCOUNT/.heimdall/app/sessions/live.json"
[ "$RC" -eq 0 ] && ok "what a running session keeps writing there by itself is not held against the suite" || bad "a live session's record made the suite red" "$OUT"
fresh; RUN_ENV=(RUN_ALL_LEAK_FILE="$W/leak"); run writes "$ACCOUNT/.heimdall/skills-config.json"; RUN_ENV=()
[ "$RC" -eq 0 ] && ok "in a sweep other suites run beside it: there the runner compares, not each suite" || bad "a suite in a sweep was blamed for what may be another's" "$OUT"

echo "== stopping it =="
fresh
suite waits <<'EOF'
trap 'echo stopped > "$W/stopped"; exit 143' TERM
echo $$ > "$W/started"
n=0; while [ $((n += 1)) -lt 100 ]; do sleep 0.1; done      # ends by itself, should the TERM not come
EOF
( env -u HMD_TEST_OWN_HOME HMD_TEST_ACCOUNT_HOME="$ACCOUNT" HOME="$CALLER" TMPDIR="$W/tmp" bash "$W/suites/waits" & echo $! > "$W/outer"; wait $!; echo $? > "$W/waited" ) >/dev/null 2>&1 &
job=$!
n=0; until [ -s "$W/started" ] || [ $((n += 1)) -gt 200 ]; do sleep 0.05; done
kill -TERM "$(cat "$W/outer")" 2>/dev/null; wait "$job" 2>/dev/null
[ -e "$W/stopped" ] && [ "$(cat "$W/waited")" = 143 ] && ok "a TERM reaches the suite, and its caller sees it" || bad "a TERM did not reach the suite (caller saw: $(cat "$W/waited" 2>/dev/null))"
[ -z "$(ls -A "$W/tmp")" ] && ok "...and its folder is gone" || bad "left behind: $(ls -A "$W/tmp")"

echo "== a HOME that does not hold =="
fresh; : > "$W/starts"
printf 'export HOME="%s"\necho x >> "%s"\n[ "$(wc -l < "%s")" -lt 6 ] || exit 77\n' "$CALLER" "$W/starts" "$W/starts" > "$W/bash-env"
RUN_ENV=(BASH_ENV="$W/bash-env"); run homes </dev/null; RUN_ENV=()
[ "$RC" -eq 1 ] && printf '%s\n' "$OUT" | grep -q '^own-home: ' && ! printf '%s\n' "$OUT" | grep -q '^HOME=' && ok "something puts the caller's HOME back: the suite does not run, and is not started again and again" \
  || bad "a HOME that is put back was not noticed (exit $RC after $(wc -l < "$W/starts" | tr -d ' ') starts)" "$OUT"

echo "== the suites whose records are kept per person =="
missing=""
for f in "$REPO"/test/heimdall-inbox-*.test.sh "$REPO"/test/repo-trust*.test.sh "$REPO/test/context-sync.test.sh" "$REPO/test/heimdall-route.test.sh" "$REPO/test/app-pair-confirm.test.sh"; do
  second="$(grep -vE '^[[:space:]]*(#|$)' "$f" | sed -n 2p)"
  case "$second" in '. "$(dirname "${BASH_SOURCE[0]}")/lib/own-home.sh" || exit 1'*) ;; *) missing="$missing $(basename "$f")" ;; esac
done
[ -z "$missing" ] && ok "each sources it as its first act after \`set\`" || bad "without it, or not first:$missing"

printf '\nown-home: %s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
