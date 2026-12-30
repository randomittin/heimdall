#!/usr/bin/env bash
# test/reuse-exit.test.sh — when a one-shot `hmd "task"` exits 7 ("low reuse"), and when it must not.
#
# Runs the REAL launcher in REAL git repos. The only stand-in is `claude` (the model, an external boundary): each journey is a script of the
# edits a run made. The asserted verdict is the launcher's own exit status, so the pre-run record, the measurement and the verdict are
# exercised together. Exit 7 means "the run added code that duplicates existing code"; every other successful run exits 0, and so does a run
# whose before-state could not be recorded or whose measurement ran out of time.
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
  printf 'not-a-real-secret-marker\n' > "$d/id_rsa"
  head -c 3000000 /dev/urandom > "$d/dump"
  printf '%s\n' "$d"
}

# run_task <name> <journey> [setup-fn] — a fresh repo (then arranged by setup-fn), one launcher run. Sets REPO_DIR, RC, LOG and REC (the
# reuse record the run emitted). RUN_DIR: the folder the run starts in. RUN_PATH: found before the real tools. RUN_ENV: extra variables.
RUN_DIR="" RUN_PATH="" RUN_ENV=()
run_task() {
  REPO_DIR="$(new_repo "$1")"
  [ -z "${3:-}" ] || "$3" "$REPO_DIR"
  LOG="$WORK/$1.log"
  ( cd "$REPO_DIR/$RUN_DIR" && env -i PATH="${RUN_PATH:+$RUN_PATH:}$SAFE_PATH" HOME="$WORK/home" HEIMDALL_HOME="$WORK/home/.heimdall" \
      TMPDIR="$WORK/tmp" JOURNEY="$WORK/$2.journey" HEIMDALL_NO_INTRO=1 HEIMDALL_NO_UPDATE_CHECK=1 HEIMDALL_NO_AUTOUPDATE=1 \
      HEIMDALL_NO_MODULES=1 HEIMDALL_NO_TEAM_AUTOSHARE=1 HEIMDALL_NO_DREAM_SCHEDULE=1 HEIMDALL_DEFAULT_CP_URL="http://127.0.0.1:9" \
      ${RUN_ENV[@]+"${RUN_ENV[@]}"} bash "$WORK/plugin/bin/heimdall" "please look at the totals" </dev/null >"$LOG" 2>&1 )
  RC=$?
  REC="$(ls "$REPO_DIR/$RUN_DIR"/.planning/reuse/*.json 2>/dev/null | head -1)"
  RUN_DIR="" RUN_PATH="" RUN_ENV=()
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
run_task question question
if [ "$RC" -eq 0 ] && ! grep -qi "low reuse" "$LOG" && rec_is '.units_total == 0'; then
  ok "(1) a question-only run exits 0: hmd's own files and files already there are not the run's code"
else
  bad "(1) question-only run"; why
fi
STORED=""
for f in scratch.py LICENSE id_rsa dump; do
  git -C "$REPO_DIR" cat-file -e "$(git -C "$REPO_DIR" hash-object "$f")" 2>/dev/null && STORED="$STORED $f"
done
if [ -z "$STORED" ] && [ -z "$(git -C "$REPO_DIR" diff --cached --name-only)" ] && ! ls -d "$WORK/tmp"/hmd-reuse.* >/dev/null 2>&1; then
  ok "(2) no untracked file entered the object database, the index is untouched, the private record is gone"
else
  bad "(2) stored:$STORED left: $(ls "$WORK/tmp" | tr '\n' ' ')"
fi

# ── (3) a one-line fix inside an existing function, committed by the run ──────
cat > "$WORK/fix.journey" <<'EOF'
sed -i.bak 's/xs\[1:\]/xs/' calc.py && rm -f calc.py.bak
git commit -qm "fix: total counts the first element" calc.py
EOF
run_task fix fix
if [ "$RC" -eq 0 ] && rec_is '.units_total == 1 and (.suspected_duplicates | length) == 0'; then
  ok "(3) editing an existing function exits 0: one unit measured, not flagged as a copy of itself"
else
  bad "(3) edit of an existing function"; why
fi

# ── (4) genuinely new code that uses nothing and copies nothing ───────────────
cat > "$WORK/novel.journey" <<'EOF'
printf 'def title(name):\n    return name.upper()\n\n\ndef border(width):\n    return "-" * width\n' > report.py
EOF
run_task novel novel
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
run_task duplicate duplicate
if [ "$RC" -eq 7 ] && grep -q "Low reuse" "$LOG" && grep -q "total" <<<"$(grep -i 'low reuse' "$LOG")"; then
  ok "(5) a second implementation of total() still exits 7 and names it"
else
  bad "(5) genuine duplicate did not halt"; why
fi

# ── (6) a tree git cannot fully read: a merge left unresolved, a file nobody can open ──
hard_to_read() {
  git -C "$1" checkout -qb theirs
  printf 'theirs\n' > "$1/README.md"; git -C "$1" add README.md; git -C "$1" commit -qm "theirs"
  git -C "$1" checkout -q -
  printf 'ours\n' > "$1/README.md"; git -C "$1" add README.md; git -C "$1" commit -qm "ours"
  git -C "$1" merge theirs >/dev/null 2>&1
  printf 'def total(n):\n    return n\n' > "$1/locked.py"; chmod 000 "$1/locked.py"
}
run_task hard question hard_to_read
if [ "$RC" -eq 0 ] && ! grep -qi "low reuse" "$LOG" && rec_is '.units_total == 0 and (.degraded | not)'; then
  ok "(6) a conflicted file and an unreadable one do not turn a question into a halt"
else
  bad "(6) question in a conflicted tree"; why
fi

# ── (7) the before-state cannot be recorded at all: no verdict without it ─────
mkdir -p "$WORK/broken-git" "$WORK/slow-git"
printf '#!/usr/bin/env bash\ncase " $* " in *" --no-optional-locks "*) exit 128 ;; esac\nexec "%s" "$@"\n' "$(command -v git)" > "$WORK/broken-git/git"
printf '#!/usr/bin/env bash\ncase " $* " in *" cat-file "*|*" show "*:*) sleep 8 ;; esac\nexec "%s" "$@"\n' "$(command -v git)" > "$WORK/slow-git/git"
chmod +x "$WORK/broken-git/git" "$WORK/slow-git/git"
RUN_PATH="$WORK/broken-git"
run_task unrecorded duplicate
if [ "$RC" -eq 0 ] && ! grep -qi "low reuse" "$LOG" && grep -q "reuse check skipped" "$LOG"; then
  ok "(7) no before-state: the check is skipped and said so, never exit 7"
else
  bad "(7) unrecorded before-state"; why
fi

# ── (8) from a subfolder, a measurement that would take too long is dropped ───
subfolder() { mkdir -p "$1/app"; }
RUN_DIR=app RUN_PATH="$WORK/slow-git" RUN_ENV=(HEIMDALL_REUSE_TIME_LIMIT=6)   # the record needs well under this; the slow git needs more
run_task bounded duplicate subfolder
if [ "$RC" -eq 0 ] && rec_is '.degraded == true and .reason == "time-limit"' && grep -q "reuse check skipped" "$LOG"; then
  ok "(8) the measurement stops at its time limit and the run is not halted"
else
  bad "(8) time limit after the run"; why
fi

echo
echo "  reuse-exit: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
