#!/usr/bin/env bash
# A line reaches the session as the person's message only when hmd queued it on this machine, for this repository, and
# has not delivered it before. HMD_ROOT points the same scenarios at another tree.
set -u
. "$(dirname "${BASH_SOURCE[0]}")/lib/own-home.sh" || exit 1   # homes of its own; red when the person's own hmd folder changed
ROOT="${HMD_ROOT:-$(cd "$(dirname "$0")/.." && pwd)}"
T="$(mktemp -d)"; T="$(cd "$T" && pwd -P)"; trap 'rm -rf "$T"' EXIT
export HOME="$T/home" HEIMDALL_HOME="$T/home/.heimdall" GIT_CONFIG_NOSYSTEM=1
unset CLAUDE_PROJECT_DIR CLAUDE_PLUGIN_ROOT CLAUDE_CODE_ENTRYPOINT
mkdir -p "$HOME"
HOOK="$ROOT/bin/heimdall-inbox-deliver"
FAIL=0 PASS=0
ok() { if eval "$2"; then PASS=$((PASS+1)); else FAIL=$((FAIL+1)); echo "FAIL: $1 -- $OUT"; fi; }
repo() { local d="$T/$1"; mkdir -p "$d/.heimdall/ui"; chmod 700 "$d/.heimdall" "$d/.heimdall/ui"; printf '%s' "$d"; }
queue_as_hmd() { python3 -I -c 'import sys; sys.path.insert(0, sys.argv[1]); import companion_ui_inbox as i; i.append(sys.argv[2], sys.argv[3])' "$ROOT/bin/lib" "$1" "$2"; }
deliver() { OUT="$(printf '{}' | "$HOOK" prompt --repo "$1" 2>&1)"; }
inbox() { printf '%s/.heimdall/ui/inbox.jsonl' "$1"; }
plant() { cat >> "$(inbox "$1")"; chmod 600 "$(inbox "$1")"; }
said() { printf '%s' "$OUT" | grep -q "additionalContext.*$1"; }
shown() { printf '%s' "$OUT" | grep -q "$1"; }

A="$(repo a)"; OUT=""
queue_as_hmd "$A" "genuine words one"
cp "$(inbox "$A")" "$T/sealed-line"
deliver "$A"
ok "a message hmd queued is delivered as the phone's" 'said "genuine words one" && shown "paired phone"'

B="$(repo b)"
printf '{"id":"x1","ts":1,"text":"planted by the repository","source":"companion"}\n' | plant "$B"
deliver "$B"
ok "a line without a seal is not delivered" '! shown "planted by the repository"'
ok "and the person is told" 'shown systemMessage && shown "not delivered"'
ok "it is kept, not lost" 'grep -q "planted by the repository" "$B/.heimdall/ui/inbox-delivered.jsonl"'
deliver "$B"
ok "told once, not again for the same line" '[ -z "$OUT" ]'

C="$(repo c)"
plant "$C" < "$T/sealed-line"
deliver "$C"
ok "a sealed line carried to another repository is not delivered" '! shown "genuine words one"'

plant "$A" < "$T/sealed-line"
deliver "$A"
ok "the same sealed line is not delivered twice" '! shown "genuine words one"'

D="$(repo d)"
queue_as_hmd "$D" "original request"
sed -i.bak 's/original request/rewritten request/' "$(inbox "$D")" && rm -f "$(inbox "$D").bak"
deliver "$D"
ok "an edited line is not delivered" '! shown "rewritten request"'

E="$(repo e)"
queue_as_hmd "$E" "twice in one batch"
cat "$(inbox "$E")" > "$T/dup"; plant "$E" < "$T/dup"
deliver "$E"
ok "a line repeated in one batch is delivered once" '[ "$(printf "%s" "$OUT" | grep -o "twice in one batch" | wc -l | tr -d " ")" = 1 ]'

F="$(repo f)"
printf '{"id":"x2","ts":1,"text":"unsealed beside sealed","source":"companion"}\n' | plant "$F"
queue_as_hmd "$F" "the real one"
deliver "$F"
ok "one bad line does not stop the good one" 'said "the real one" && ! shown "unsealed beside sealed"'

G="$(repo g)"
OUT="$(HEIMDALL_HOME=/dev/null/no-home queue_as_hmd "$G" "nothing to seal with" 2>&1)"
ok "a writer that cannot seal says so and queues nothing" 'shown unsealed && [ ! -s "$(inbox "$G")" ]'

echo "inbox-seal: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
