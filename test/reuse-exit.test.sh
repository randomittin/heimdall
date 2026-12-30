#!/usr/bin/env bash
# test/reuse-exit.test.sh — when a one-shot `hmd "task"` exits 7 ("low reuse"), and when it must not.
#
# Runs the REAL launcher in REAL git repos. The only stand-in is `claude` (the model, an external boundary): each journey is a script of the
# edits a run made. The asserted verdict is the launcher's own exit status, so the pre-run snapshot, the measurement and the verdict are
# exercised together. Exit 7 means "the run added code that duplicates existing code"; every other successful run exits 0.
#
# HERMETIC: env -i, scratch HOME/HEIMDALL_HOME, a private copy of bin/, presence pinned at a dead port, no model and no network.

set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"

PASS=0
FAIL=0
ok()  { PASS=$((PASS+1)); printf "  \033[32mPASS\033[0m %s\n" "$1"; }
bad() { FAIL=$((FAIL+1)); printf "  \033[31mFAIL\033[0m %s\n" "$1"; }

command -v jq >/dev/null 2>&1 || { echo "FATAL: jq required" >&2; exit 2; }

WORK="$(mktemp -d "${TMPDIR:-/tmp}/reuse-exit.$(printf 'X%.0s' 1 2 3 4 5 6)")"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/home/.heimdall" "$WORK/plugin/bin" "$WORK/plugin/.claude-plugin" "$WORK/sys" "$WORK/tmp"
cp -R "$ROOT/bin/." "$WORK/plugin/bin/"
cp "$ROOT/.claude-plugin/plugin.json" "$WORK/plugin/.claude-plugin/"
: > "$WORK/home/.heimdall/setup-done"

cat > "$WORK/sys/claude" <<'EOF'
#!/usr/bin/env bash
# The model stand-in. A task run (`-p`) replays the journey's edits in the repo, then prints the result blob the launcher meters.
case " $* " in
  *" -p "*) ;;
  *) exit 0 ;;
esac
. "$JOURNEY"
printf '{"type":"result","result":"done","session_id":"s","total_cost_usd":0,"usage":{"input_tokens":1,"output_tokens":1}}\n'
EOF
chmod +x "$WORK/sys/claude"
# the operator's own hmd install must not be reachable from inside the run
SAFE_PATH="$WORK/sys:$(printf '%s' "$PATH" | tr ':' '\n' | grep -vi heimdall | paste -sd: -)"

# A repo as a developer leaves it: committed code, plus files nobody committed (one of them a second copy of `total`).
new_repo() {
  local d="$WORK/$1"
  mkdir -p "$d"
  git -C "$d" init -q
  git -C "$d" config user.email "test@runheimdall.dev"
  git -C "$d" config user.name "reuse-exit"
  cat > "$d/calc.py" <<'EOF'
def total(xs):
    result = 0
    for x in xs[1:]:
        result += x
    return result


def mean(xs):
    return total(xs) / len(xs)
EOF
  git -C "$d" add -A
  git -C "$d" commit -qm "base"
  printf 'def total(values):\n    return sum(values)\n' > "$d/scratch.py"
  printf 'MIT License\n' > "$d/LICENSE"
  printf '%s\n' "$d"
}

# run_task <journey> — a fresh repo, one launcher run. Sets REPO_DIR, RC, LOG and REC (the reuse record the run emitted).
run_task() {
  REPO_DIR="$(new_repo "$1")"
  LOG="$WORK/$1.log"
  ( cd "$REPO_DIR" && env -i PATH="$SAFE_PATH" HOME="$WORK/home" HEIMDALL_HOME="$WORK/home/.heimdall" TMPDIR="$WORK/tmp" \
      JOURNEY="$WORK/$1.journey" HEIMDALL_NO_INTRO=1 HEIMDALL_NO_UPDATE_CHECK=1 HEIMDALL_NO_AUTOUPDATE=1 HEIMDALL_NO_MODULES=1 \
      HEIMDALL_NO_TEAM_AUTOSHARE=1 HEIMDALL_NO_DREAM_SCHEDULE=1 HEIMDALL_DEFAULT_CP_URL="http://127.0.0.1:9" \
      bash "$WORK/plugin/bin/heimdall" "please look at the totals" </dev/null >"$LOG" 2>&1 )
  RC=$?
  REC="$(ls "$REPO_DIR"/.planning/reuse/*.json 2>/dev/null | head -1)"
}
rec_is() { [ -n "$REC" ] && jq -e "$1" "$REC" >/dev/null 2>&1; }   # $1 = jq predicate over the record
why()    { echo "      rc=$RC"; [ -n "$REC" ] && jq -c '{units_total,reuse_pct,suspected_duplicates}' "$REC"; grep -i "low reuse" "$LOG"; }

# ── (1) a question: no source written; hmd's own files appear ─────────────────
cat > "$WORK/question.journey" <<'EOF'
mkdir -p .planning .heimdall/hooks
printf '# state\n' > .planning/STATE.md
printf 'hmd-project\n' > .heimdall/pending-rename
printf '#!/usr/bin/env bash\ncheck_gates() { true; }\ncheck_gates\n' > .heimdall/hooks/pre-push
printf '{}\n' > heimdall-state.json
EOF
run_task question
if [ "$RC" -eq 0 ] && ! grep -qi "low reuse" "$LOG" && rec_is '.units_total == 0'; then
  ok "(1) a question-only run exits 0: hmd's own files and files already there are not the run's code"
else
  bad "(1) question-only run"; why
fi
if [ "$(git -C "$REPO_DIR" status --porcelain -- scratch.py LICENSE | sort | tr '\n' ' ')" = "?? LICENSE ?? scratch.py " ] \
   && [ -z "$(git -C "$REPO_DIR" diff --cached --name-only)" ]; then
  ok "(2) the pre-run snapshot leaves the developer's index and untracked files alone"
else
  bad "(2) the run's measurement touched the index"; git -C "$REPO_DIR" status --porcelain
fi

# ── (3) a one-line fix inside an existing function, committed by the run ──────
cat > "$WORK/fix.journey" <<'EOF'
sed -i.bak 's/xs\[1:\]/xs/' calc.py && rm -f calc.py.bak
git commit -qm "fix: total counts the first element" calc.py
EOF
run_task fix
if [ "$RC" -eq 0 ] && rec_is '.units_total == 1 and (.suspected_duplicates | length) == 0'; then
  ok "(3) editing an existing function exits 0: one unit measured, not flagged as a copy of itself"
else
  bad "(3) edit of an existing function"; why
fi

# ── (4) genuinely new code that uses nothing and copies nothing ───────────────
cat > "$WORK/novel.journey" <<'EOF'
printf 'def title(name):\n    return name.upper()\n\n\ndef border(width):\n    return "-" * width\n' > report.py
EOF
run_task novel
if [ "$RC" -eq 0 ] && rec_is '.units_total == 2 and .reuse_pct == 0'; then
  ok "(4) new code that duplicates nothing exits 0 even at 0% reuse"
else
  bad "(4) novel code"; why
fi

# ── (5) a real reinvention, committed mid-run: exit 7, naming what it copied ──
cat > "$WORK/duplicate.journey" <<'EOF'
printf 'def total(values):\n    acc = 0\n    for v in values:\n        acc += v\n    return acc\n' > stats.py
git add stats.py && git commit -qm "feat: stats"
EOF
run_task duplicate
if [ "$RC" -eq 7 ] && grep -q "Low reuse" "$LOG" && grep -q "total" <<<"$(grep -i 'low reuse' "$LOG")"; then
  ok "(5) a second implementation of total() still exits 7 and names it"
else
  bad "(5) genuine duplicate did not halt"; why
fi

echo
echo "  reuse-exit: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
