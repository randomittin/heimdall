#!/usr/bin/env bash
# test/heimdall-cli-routing.test.sh — CLI routing contract for bin/heimdall
#
# WHAT THIS GATES. The top-level dispatcher (bin/heimdall) must route named
# subcommands to their real bins and forward all args verbatim, while a task
# prompt (two or more words, or one quoted sentence) falls through to the Claude
# launch path. A LONE unknown word is a mistyped command, not a prompt: it exits 2
# (section 8a here; the full rule is pinned by test/heimdall-unknown-command.test.sh).
# The three routing gaps fixed: `hmd team`, `hmd invite`, `hmd presence`
# (including `off`, `on`, `on --global`, `on --no-files`, `status`, `roster`, etc.).
#
# HOW THE HARNESS WORKS.
#   Routed cases  — we COPY bin/heimdall into a temp fake plugin dir so
#     PLUGIN_DIR resolves to the fake dir (readlink -f on a plain copy, not a
#     symlink, returns the copy's own path). Stub bins placed there intercept
#     exec calls and record their argv to STUB_OUT. We assert the stub was
#     called and the args were forwarded.
#
#   Fall-through — HEIMDALL_TRACE_ORDER=$TRACE_FILE causes bin/heimdall to
#     append "launch:task" to the file and exit 0 just before the real `claude`
#     exec (line 2641-2644). This short-circuits without a live model call.
#     HEIMDALL_HOME points to a dir with a pre-written setup-done marker so
#     first_run_setup is a no-op. A stub `claude` on PATH satisfies ensure_claude.
#
# EXIT: 0 = all assertions pass; 1 = any FAIL.

set -uo pipefail

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$SELF_DIR/.." && pwd)"
REAL_BIN="$REPO/bin/heimdall"

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf "  \033[32mPASS\033[0m %s\n" "$1"; }
bad() { FAIL=$((FAIL+1)); printf "  \033[31mFAIL\033[0m %s\n" "$1"; }

# ── build fake plugin dir ─────────────────────────────────────────────────────
FAKE_DIR="$(mktemp -d /tmp/test-heimdall-routing-XXXXXX)"
FAKE_BIN="$FAKE_DIR/bin"
FAKE_HOME="$FAKE_DIR/home"
mkdir -p "$FAKE_BIN" "$FAKE_HOME" "$FAKE_DIR/.claude-plugin"

# COPY (not symlink) the real script so readlink -f resolves to the copy;
# PLUGIN_DIR inside the copy therefore equals $FAKE_DIR.
cp "$REAL_BIN" "$FAKE_BIN/heimdall"
chmod +x "$FAKE_BIN/heimdall"

# The interactive and --resume launches call the supervisor library (bin/lib/hmd_supervise.sh), which a real install ships beside bin/heimdall; the copy has no
# tree around it, so without this the launch dies with "command not found" before it reaches the stub claude.
mkdir -p "$FAKE_BIN/lib"
cp "$REPO/bin/lib/hmd_supervise.sh" "$FAKE_BIN/lib/hmd_supervise.sh"

# Mark setup done → first_run_setup returns immediately without network calls.
touch "$FAKE_HOME/setup-done"

# Stub `claude` so ensure_claude passes and the trace-order exit works.
cat > "$FAKE_BIN/claude" <<'EOBIN'
#!/usr/bin/env bash
exit 0
EOBIN
chmod +x "$FAKE_BIN/claude"

# Files shared across tests: reset per-run.
STUB_OUT="$(mktemp /tmp/test-hmd-stub-XXXXXX)"
TRACE_FILE="$(mktemp /tmp/test-hmd-trace-XXXXXX)"

cleanup() {
  rm -rf "$FAKE_DIR" "$STUB_OUT" "$TRACE_FILE" 2>/dev/null || true
}
trap cleanup EXIT

# make_stub NAME — place a stub in $FAKE_BIN that records its argv to STUB_OUT.
make_stub() {
  local name="$1"
  # The stub appends "NAME ARGS: <args>" to $HMD_STUB_OUT (exported at run time).
  cat > "$FAKE_BIN/$name" <<EOBIN
#!/usr/bin/env bash
printf '%s ARGS: %s\n' "$name" "\$*" >> "\${HMD_STUB_OUT:-/dev/null}"
exit 0
EOBIN
  chmod +x "$FAKE_BIN/$name"
}

# run_hmd CMD [ARGS…] — run the fake heimdall with a sanitised environment.
# stdout/stderr both suppressed so banner/animation noise stays out of test output.
run_hmd() {
  PATH="$FAKE_BIN:$PATH" \
  HEIMDALL_HOME="$FAKE_HOME" \
  HEIMDALL_NO_INTRO=1 \
  HEIMDALL_NO_UPDATE_CHECK=1 \
  HMD_STUB_OUT="$STUB_OUT" \
  HEIMDALL_TRACE_ORDER="$TRACE_FILE" \
  bash "$FAKE_BIN/heimdall" "$@" >/dev/null 2>&1 || true
}

# Predicates used in assertions.
stub_called()     { grep -q "$1" "$STUB_OUT" 2>/dev/null; }       # $1 = stub name
args_contain()    { grep -qF -- "$1" "$STUB_OUT" 2>/dev/null; }   # $1 = expected substring
claude_reached()  { grep -q "launch:task" "$TRACE_FILE" 2>/dev/null; }

reset() { : > "$STUB_OUT"; : > "$TRACE_FILE"; }

# Ensure stubs are in place for all bins under test.
make_stub heimdall-team
make_stub heimdall-invite
make_stub heimdall-presence
make_stub heimdall-connect
make_stub heimdall-report
make_stub designmatch
make_stub heimdall-check
make_stub heimdall-redum

# ══════════════════════════════════════════════════════════════════════════════
# 1. `hmd team new --force` → execs heimdall-team, args forwarded, no fall-through
# ══════════════════════════════════════════════════════════════════════════════
reset
run_hmd team new --force

if stub_called "heimdall-team"; then
  ok "team routes to heimdall-team"
else
  bad "team routes to heimdall-team"
fi

if args_contain "new --force"; then
  ok "team forwards args verbatim (new --force)"
else
  bad "team forwards args verbatim (new --force)"
  cat "$STUB_OUT" >&2
fi

if ! claude_reached; then
  ok "team does NOT fall through to Claude"
else
  bad "team MUST NOT reach the Claude fall-through"
fi

# ══════════════════════════════════════════════════════════════════════════════
# 2. `hmd team show --json` — second team subcommand variant
# ══════════════════════════════════════════════════════════════════════════════
reset
run_hmd team show --json

if stub_called "heimdall-team" && args_contain "show --json"; then
  ok "team show --json forwarded verbatim"
else
  bad "team show --json forwarded verbatim"
  cat "$STUB_OUT" >&2
fi

# ══════════════════════════════════════════════════════════════════════════════
# 3. `hmd invite` → execs heimdall-invite, args forwarded, no fall-through
# ══════════════════════════════════════════════════════════════════════════════
reset
run_hmd invite --qr

if stub_called "heimdall-invite"; then
  ok "invite routes to heimdall-invite"
else
  bad "invite routes to heimdall-invite"
fi

if args_contain "--qr"; then
  ok "invite forwards --qr verbatim"
else
  bad "invite forwards --qr verbatim"
  cat "$STUB_OUT" >&2
fi

if ! claude_reached; then
  ok "invite does NOT fall through to Claude"
else
  bad "invite MUST NOT reach the Claude fall-through"
fi

# ══════════════════════════════════════════════════════════════════════════════
# 4. `hmd presence off` → execs heimdall-presence, no fall-through
# ══════════════════════════════════════════════════════════════════════════════
reset
run_hmd presence off

if stub_called "heimdall-presence"; then
  ok "presence routes to heimdall-presence"
else
  bad "presence routes to heimdall-presence"
fi

if args_contain "off"; then
  ok "presence off forwarded verbatim"
else
  bad "presence off forwarded verbatim"
  cat "$STUB_OUT" >&2
fi

if ! claude_reached; then
  ok "presence does NOT fall through to Claude"
else
  bad "presence MUST NOT reach the Claude fall-through"
fi

# ══════════════════════════════════════════════════════════════════════════════
# 5. `hmd presence on --global` — global kill-switch variant
# ══════════════════════════════════════════════════════════════════════════════
reset
run_hmd presence on --global

if stub_called "heimdall-presence" && args_contain "on --global"; then
  ok "presence on --global forwarded verbatim"
else
  bad "presence on --global forwarded verbatim"
  cat "$STUB_OUT" >&2
fi

# ══════════════════════════════════════════════════════════════════════════════
# 6. `hmd presence on --no-files` — per-repo no-files variant
# ══════════════════════════════════════════════════════════════════════════════
reset
run_hmd presence on --no-files

if stub_called "heimdall-presence" && args_contain "on --no-files"; then
  ok "presence on --no-files forwarded verbatim"
else
  bad "presence on --no-files forwarded verbatim"
  cat "$STUB_OUT" >&2
fi

# ══════════════════════════════════════════════════════════════════════════════
# 7. `hmd presence status` — status subcommand
# ══════════════════════════════════════════════════════════════════════════════
reset
run_hmd presence status

if stub_called "heimdall-presence" && args_contain "status"; then
  ok "presence status forwarded verbatim"
else
  bad "presence status forwarded verbatim"
  cat "$STUB_OUT" >&2
fi

# ══════════════════════════════════════════════════════════════════════════════
# 7b. `hmd join <secret>` → execs heimdall-team with `join` PREPENDED, no fall-through
#     (the third user-facing command; the secret rides argv as the documented entry).
# ══════════════════════════════════════════════════════════════════════════════
reset
run_hmd join "abc123secretsecretsecretsecretsecret"

if stub_called "heimdall-team" && args_contain "join abc123secretsecretsecretsecretsecret"; then
  ok "join routes to heimdall-team with 'join' prepended + secret forwarded"
else
  bad "join routes to heimdall-team with 'join' prepended + secret forwarded"
  cat "$STUB_OUT" >&2
fi

if ! claude_reached; then
  ok "join does NOT fall through to Claude"
else
  bad "join MUST NOT reach the Claude fall-through"
fi

# ══════════════════════════════════════════════════════════════════════════════
# 7c. `hmd connect --status` → execs heimdall-connect, args forwarded, no fall-through
# ══════════════════════════════════════════════════════════════════════════════
reset
run_hmd connect --status

if stub_called "heimdall-connect" && args_contain "--status"; then
  ok "connect routes to heimdall-connect (--status forwarded)"
else
  bad "connect routes to heimdall-connect (--status forwarded)"
  cat "$STUB_OUT" >&2
fi

if ! claude_reached; then
  ok "connect does NOT fall through to Claude"
else
  bad "connect MUST NOT reach the Claude fall-through"
fi

# ══════════════════════════════════════════════════════════════════════════════
# 7d. `hmd beat` → execs heimdall-presence with `beat` PREPENDED, no fall-through.
#     Shortcut so a teammate never types the raw ~/.heimdall/bin/heimdall-presence path.
# ══════════════════════════════════════════════════════════════════════════════
reset
run_hmd beat

if stub_called "heimdall-presence" && args_contain "beat"; then
  ok "beat routes to heimdall-presence with 'beat' prepended"
else
  bad "beat routes to heimdall-presence with 'beat' prepended"
  cat "$STUB_OUT" >&2
fi

if ! claude_reached; then
  ok "beat does NOT fall through to Claude"
else
  bad "beat MUST NOT reach the Claude fall-through"
fi

# ══════════════════════════════════════════════════════════════════════════════
# 7e. `hmd beat --strict` — flags forwarded verbatim after the prepended verb.
# ══════════════════════════════════════════════════════════════════════════════
reset
run_hmd beat --strict

if stub_called "heimdall-presence" && args_contain "beat --strict"; then
  ok "beat forwards flags verbatim (beat --strict)"
else
  bad "beat forwards flags verbatim (beat --strict)"
  cat "$STUB_OUT" >&2
fi

# ══════════════════════════════════════════════════════════════════════════════
# 7f. `hmd roster` → execs heimdall-presence with `roster` PREPENDED, no fall-through.
# ══════════════════════════════════════════════════════════════════════════════
reset
run_hmd roster

if stub_called "heimdall-presence" && args_contain "roster"; then
  ok "roster routes to heimdall-presence with 'roster' prepended"
else
  bad "roster routes to heimdall-presence with 'roster' prepended"
  cat "$STUB_OUT" >&2
fi

if ! claude_reached; then
  ok "roster does NOT fall through to Claude"
else
  bad "roster MUST NOT reach the Claude fall-through"
fi

# ══════════════════════════════════════════════════════════════════════════════
# 7g. `hmd report <run_id> --json` → execs heimdall-report, args forwarded,
#     no fall-through. README's "Telemetry report" row names `hmd report`
#     Shipped; before the dispatcher arm existed it fell through to the
#     goal-driven Claude task prompt instead (the overclaim this section pins).
# ══════════════════════════════════════════════════════════════════════════════
reset
run_hmd report abc123 --json

if stub_called "heimdall-report"; then
  ok "report routes to heimdall-report"
else
  bad "report routes to heimdall-report"
fi

if args_contain "abc123 --json"; then
  ok "report forwards args verbatim (abc123 --json)"
else
  bad "report forwards args verbatim (abc123 --json)"
  cat "$STUB_OUT" >&2
fi

if ! claude_reached; then
  ok "report does NOT fall through to Claude"
else
  bad "report MUST NOT reach the Claude fall-through"
fi

# ══════════════════════════════════════════════════════════════════════════════
# 7h. `hmd designmatch diff a.png b.png` → execs designmatch, args forwarded,
#     no fall-through. README's "Design match" row names `hmd designmatch`
#     Shipped; before the dispatcher arm existed it fell through to the
#     goal-driven Claude task prompt instead (the overclaim this section pins).
# ══════════════════════════════════════════════════════════════════════════════
reset
run_hmd designmatch diff a.png b.png

if stub_called "designmatch"; then
  ok "designmatch routes to designmatch"
else
  bad "designmatch routes to designmatch"
fi

if args_contain "diff a.png b.png"; then
  ok "designmatch forwards args verbatim (diff a.png b.png)"
else
  bad "designmatch forwards args verbatim (diff a.png b.png)"
  cat "$STUB_OUT" >&2
fi

if ! claude_reached; then
  ok "designmatch does NOT fall through to Claude"
else
  bad "designmatch MUST NOT reach the Claude fall-through"
fi

# ══════════════════════════════════════════════════════════════════════════════
# 7i. `hmd check --tier basic` → execs heimdall-check, args forwarded, no
#     fall-through. README's "Redum / conformance checker" row names
#     `heimdall-check` Shipped, but bin/heimdall had no dispatch arm for it and
#     install.sh never puts bare `heimdall-*` tool names on PATH (only `hmd`/
#     `heimdall` are symlinked into BIN_DIR) — so the bare name README shows is
#     unreachable either way; this arm makes `hmd check` the real, working route.
# ══════════════════════════════════════════════════════════════════════════════
reset
run_hmd check --tier basic

if stub_called "heimdall-check"; then
  ok "check routes to heimdall-check"
else
  bad "check routes to heimdall-check"
fi

if args_contain "--tier basic"; then
  ok "check forwards args verbatim (--tier basic)"
else
  bad "check forwards args verbatim (--tier basic)"
  cat "$STUB_OUT" >&2
fi

if ! claude_reached; then
  ok "check does NOT fall through to Claude"
else
  bad "check MUST NOT reach the Claude fall-through"
fi

# ══════════════════════════════════════════════════════════════════════════════
# 7j. `hmd redum factor --task "add auth"` → execs heimdall-redum, args
#     forwarded, no fall-through. Same README row as 7i names `heimdall-redum`
#     Shipped; before this arm existed `hmd redum` fell through to the
#     goal-driven task prompt instead of dispatching.
# ══════════════════════════════════════════════════════════════════════════════
reset
run_hmd redum factor --task "add auth"

if stub_called "heimdall-redum"; then
  ok "redum routes to heimdall-redum"
else
  bad "redum routes to heimdall-redum"
fi

if args_contain "factor --task add auth"; then
  ok "redum forwards args verbatim (factor --task add auth)"
else
  bad "redum forwards args verbatim (factor --task add auth)"
  cat "$STUB_OUT" >&2
fi

if ! claude_reached; then
  ok "redum does NOT fall through to Claude"
else
  bad "redum MUST NOT reach the Claude fall-through"
fi

# ══════════════════════════════════════════════════════════════════════════════
# 7k. `hmd 529-scan` → execs heimdall-529-scan, args forwarded, no fall-through.
#     bin/heimdall-529-scan (read-only scan of this repo's session transcripts
#     for API-overload / connection-reset records) was reachable from NO live
#     entry point: its only mentions were comments and docstrings, the
#     reachability gate carried it as a DEAD exemption row, and that row expired
#     2026-09-27. install.sh puts only `hmd`/`heimdall` on PATH, so an installed
#     operator could not run it at all, and typing `hmd 529-scan` fell through
#     to the goal-driven task prompt (a real `claude -p` spawn). The tool
#     requires a verb and, by its never-fails contract, exits 0 SILENTLY when
#     given none — so a bare `hmd 529-scan` defaults to its `scan` verb instead
#     of looking like a no-op, while an explicit verb is never rewritten.
# ══════════════════════════════════════════════════════════════════════════════
make_stub heimdall-529-scan

reset
run_hmd 529-scan scan --window-secs 600 --json

if stub_called "heimdall-529-scan"; then
  ok "529-scan routes to heimdall-529-scan"
else
  bad "529-scan routes to heimdall-529-scan"
fi

if args_contain "scan --window-secs 600 --json"; then
  ok "529-scan forwards args verbatim (scan --window-secs 600 --json)"
else
  bad "529-scan forwards args verbatim (scan --window-secs 600 --json)"
  cat "$STUB_OUT" >&2
fi

if ! claude_reached; then
  ok "529-scan does NOT fall through to Claude"
else
  bad "529-scan MUST NOT reach the Claude fall-through"
fi

# Bare invocation → the `scan` verb and nothing else.
reset
run_hmd 529-scan

if grep -qxF 'heimdall-529-scan ARGS: scan' "$STUB_OUT" 2>/dev/null; then
  ok "bare 529-scan defaults to the scan verb (argv is exactly: scan)"
else
  bad "bare 529-scan defaults to the scan verb (argv is exactly: scan)"
  cat "$STUB_OUT" >&2
fi

# An explicit verb is forwarded as given — the default must never rewrite it.
reset
run_hmd 529-scan where --dir /no/such/transcripts

if grep -qxF 'heimdall-529-scan ARGS: where --dir /no/such/transcripts' "$STUB_OUT" 2>/dev/null; then
  ok "529-scan with an explicit verb forwards it untouched (no scan prepended)"
else
  bad "529-scan with an explicit verb forwards it untouched (no scan prepended)"
  cat "$STUB_OUT" >&2
fi

# The REAL scanner, not the stub, driven through the arm. hmd_capture is
# run_hmd's exact environment with the output kept, so a verbatim-forwarded
# `scan --dir … --since … --json` can be checked against what the tool reports.
hmd_capture() {
  PATH="$FAKE_BIN:$PATH" \
  HEIMDALL_HOME="$FAKE_HOME" \
  HEIMDALL_NO_INTRO=1 \
  HEIMDALL_NO_UPDATE_CHECK=1 \
  HMD_STUB_OUT="$STUB_OUT" \
  HEIMDALL_TRACE_ORDER="$TRACE_FILE" \
  bash "$FAKE_BIN/heimdall" "$@"
}

reset
cp "$REPO/bin/heimdall-529-scan" "$FAKE_BIN/heimdall-529-scan"
chmod +x "$FAKE_BIN/heimdall-529-scan"
T529="$FAKE_DIR/transcripts-529"
mkdir -p "$T529"
printf '%s\n' '{"type":"assistant","model":"<synthetic>","isApiErrorMessage":true,"apiErrorStatus":529,"error":"server_error","sessionId":"s529","requestId":"r529","timestamp":"2020-01-01T00:00:00.000Z"}' > "$T529/session.jsonl"
REPORT="$(hmd_capture 529-scan scan --dir "$T529" --since 2019-01-01T00:00:00Z --json 2>/dev/null)"
SUMMARY="$(printf '%s' "$REPORT" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d["count"], d["events"][0]["kind"])' 2>/dev/null || true)"

if [ "$SUMMARY" = "1 overloaded_error" ]; then
  ok "the real scanner runs through the arm and reports the fixture 529 (1 overloaded_error)"
else
  bad "the real scanner runs through the arm and reports the fixture 529 (got: '$SUMMARY')"
fi

if ! claude_reached; then
  ok "529-scan (real scanner) does NOT fall through to Claude"
else
  bad "529-scan (real scanner) MUST NOT reach the Claude fall-through"
fi

# Target missing: a plain error and a non-zero exit — never the Claude fall-through.
reset
rm -f "$FAKE_BIN/heimdall-529-scan"
ERR="$(hmd_capture 529-scan scan 2>&1 >/dev/null)"; RC=$?

if [ "$RC" -eq 1 ] && printf '%s' "$ERR" | grep -q 'heimdall-529-scan not found'; then
  ok "529-scan with the target missing exits 1 with a not-found error"
else
  bad "529-scan with the target missing exits 1 with a not-found error (rc=$RC err='$ERR')"
fi

if ! claude_reached; then
  ok "529-scan with the target missing does NOT fall through to Claude"
else
  bad "529-scan with the target missing MUST NOT reach the Claude fall-through"
fi

# ══════════════════════════════════════════════════════════════════════════════
# 7l. The reachability-triage arms: `hmd board|ast|md|checkpoint-share|
#     registry-hygiene` and `hmd queue mcp`. Each bin was reachable from NO live
#     entry point (their bin/lib/reachability-exemptions.tsv rows expired
#     2026-11-08 and the 2026-11-12 triage wired them rather than re-date them),
#     and install.sh puts only `hmd`/`heimdall` on PATH, so an installed operator
#     could not run any of them: `hmd board --plain` fell through to the
#     goal-driven task prompt (a real `claude -p` spawn). Per arm: routes to its
#     bin, forwards args verbatim, never reaches the Claude fall-through, and a
#     missing target is a plain exit-1 error. `queue mcp` is a verb of the
#     existing `queue` arm: it reaches the MCP server with `mcp` consumed, while
#     every other queue verb still reaches heimdall-queue. `hmd send` (hand a doc
#     to a teammate by GitHub login) is the same shape and rides this table.
# ══════════════════════════════════════════════════════════════════════════════
while IFS='|' read -r arm_words arm_bin arm_args; do
  make_stub "$arm_bin"

  reset
  # shellcheck disable=SC2086  # arm_words / arm_args are deliberately word-split
  run_hmd $arm_words $arm_args </dev/null

  if grep -qxF "$arm_bin ARGS: $arm_args" "$STUB_OUT" 2>/dev/null; then
    ok "hmd $arm_words routes to $arm_bin and forwards args verbatim ($arm_args)"
  else
    bad "hmd $arm_words routes to $arm_bin and forwards args verbatim ($arm_args)"
    cat "$STUB_OUT" >&2
  fi

  if ! claude_reached; then
    ok "hmd $arm_words does NOT fall through to Claude"
  else
    bad "hmd $arm_words MUST NOT reach the Claude fall-through"
  fi

  # Target missing: a plain error and a non-zero exit — never the Claude fall-through.
  reset
  rm -f "$FAKE_BIN/$arm_bin"
  # shellcheck disable=SC2086
  ERR="$(hmd_capture $arm_words $arm_args 2>&1 >/dev/null </dev/null)"; RC=$?

  if [ "$RC" -eq 1 ] && printf '%s' "$ERR" | grep -q "$arm_bin not found"; then
    ok "hmd $arm_words with the target missing exits 1 with a not-found error"
  else
    bad "hmd $arm_words with the target missing exits 1 with a not-found error (rc=$RC err='$ERR')"
  fi

  if ! claude_reached; then
    ok "hmd $arm_words with the target missing does NOT fall through to Claude"
  else
    bad "hmd $arm_words with the target missing MUST NOT reach the Claude fall-through"
  fi
done <<'ARMS'
board|heimdall-board|--leaderboard --plain
ast|heimdall-ast|symbols some/file.py --lang py
md|heimdall-md|report.pdf -o out.md
checkpoint-share|heimdall-checkpoint-share|precheck src/a.py src/b.py
registry-hygiene|heimdall-registry-hygiene|--max-idle-days 30 --json
queue mcp|heimdall-queue-mcp|--verbose
restart|heimdall-restart|defer 30
send|heimdall-send|docs/a.md --to @bob --yes
ARMS

# The carve-out must not swallow the queue's own verbs: they still reach heimdall-queue.
make_stub heimdall-queue
make_stub heimdall-queue-mcp
reset
run_hmd queue list --json </dev/null

if grep -qxF 'heimdall-queue ARGS: list --json' "$STUB_OUT" 2>/dev/null \
   && ! grep -q 'heimdall-queue-mcp ARGS' "$STUB_OUT" 2>/dev/null; then
  ok "hmd queue list still routes to heimdall-queue, not the MCP server"
else
  bad "hmd queue list still routes to heimdall-queue, not the MCP server"
  cat "$STUB_OUT" >&2
fi

# ══════════════════════════════════════════════════════════════════════════════
# 8. FALSIFIER — a task prompt falls through to Claude launch path
#    A routed name must NOT reach fall-through; a multi-word prompt MUST. (A lone
#    unknown word is not a prompt at all — 8a.)
# ══════════════════════════════════════════════════════════════════════════════
reset
run_hmd "build something xyz unknown task abcdef"

if claude_reached; then
  ok "a task prompt falls through to Claude launch path"
else
  bad "a task prompt must reach the Claude launch path (launch:task trace missing)"
  cat "$TRACE_FILE" >&2
fi

if ! stub_called "heimdall-team" && ! stub_called "heimdall-invite" && ! stub_called "heimdall-presence" && ! stub_called "heimdall-connect" && ! stub_called "heimdall-report" && ! stub_called "designmatch"; then
  ok "a task prompt does NOT route to team/invite/presence/connect/report/designmatch stubs (falsifier)"
else
  bad "a task prompt must NOT be intercepted by any routing stub"
  cat "$STUB_OUT" >&2
fi

# 8a. The other side of the same falsifier: ONE unknown word with no whitespace is a
#     command attempt, not a prompt. It must exit 2 and must NOT reach the launch
#     path — the old fall-through started an autonomous agent on a typo (`hmd attack`).
#     Same environment as run_hmd, but the exit code is kept.
reset
PATH="$FAKE_BIN:$PATH" \
HEIMDALL_HOME="$FAKE_HOME" \
HEIMDALL_NO_INTRO=1 \
HEIMDALL_NO_UPDATE_CHECK=1 \
HMD_STUB_OUT="$STUB_OUT" \
HEIMDALL_TRACE_ORDER="$TRACE_FILE" \
bash "$FAKE_BIN/heimdall" "build-something-xyz-unknown-task-abcdef" >/dev/null 2>&1
LONE_RC=$?

if [ "$LONE_RC" -eq 2 ]; then
  ok "a lone unknown word exits 2"
else
  bad "a lone unknown word must exit 2 (got $LONE_RC)"
fi

if ! claude_reached; then
  ok "a lone unknown word does NOT reach the Claude launch path"
else
  bad "a lone unknown word MUST NOT reach the Claude launch path (launch:task trace present)"
  cat "$TRACE_FILE" >&2
fi

# ══════════════════════════════════════════════════════════════════════════════
# 8b. LAUNCH-PATH HELPER DEGRADATION — a missing bin/heimdall-model-resolve must
#     NOT brick the launcher, and its presence must still be honoured.
#
#     bin/heimdall runs under `set -euo pipefail`. Every other launch-path helper
#     is guarded (`[ -x "$SKILL_MGR" ]`, `[ -x "$face" ] || return 0`), but the
#     model-tier resolver was called bare inside a command substitution:
#         MODEL_FLAG="--model $("$PLUGIN_DIR/bin/heimdall-model-resolve" opus)"
#     With the helper absent (partial install, lost +x bit, older layout) the
#     substitution exits 127 and `set -e` aborted the WHOLE launcher — the user's
#     task never ran. That is the defect this section pins, from both sides:
#       A. resolver ABSENT  → launcher still reaches launch:task (degrades to the
#          bare tier alias, which is byte-identical to what the helper prints
#          when no HEIMDALL_MODEL_<TIER> pin is set).
#       B. resolver PRESENT → launcher still CALLS it (a fallback that silently
#          replaced the resolver would defeat float-to-latest / pin overrides).
# ══════════════════════════════════════════════════════════════════════════════

# A. resolver absent — this is the state every other case in this file runs in.
reset
rm -f "$FAKE_BIN/heimdall-model-resolve"
run_hmd "some unknown task resolver absent"

if claude_reached; then
  ok "launch survives a MISSING heimdall-model-resolve (no 127 abort)"
else
  bad "missing heimdall-model-resolve aborted the launcher before launch:task"
  cat "$TRACE_FILE" >&2
fi

# B. resolver present, NO project override — assert launch still reaches the
#    task AND that the main agent is left UNPINNED (CLAUDE.md "Model routing":
#    "hmd does not hardcode opus — or anything else — for the main agent").
#    select_model() must not call the resolver at all here: there is no tier to
#    resolve when the launch is meant to inherit the operator's own default.
#    Hermetic: cd into an isolated empty dir before launching. WORK_DIR is
#    literally $(pwd) (bin/heimdall:24), so without this a bare `run_hmd` here
#    inherits THIS test's own cwd — which is $REPO when run via run-all.sh or
#    directly from the repo root. A prior version of this assertion read
#    $REPO/.planning/settings.json by accident: it passed in a worktree that
#    happens to lack that file and failed for real on a checkout that has one
#    committed. cd is required; mktemp alone does not change $(pwd).
reset
make_stub heimdall-model-resolve
NO_OVERRIDE_DIR="$(mktemp -d /tmp/test-heimdall-no-override-XXXXXX)"
( cd "$NO_OVERRIDE_DIR" && run_hmd "some unknown task resolver present" )
rm -rf "$NO_OVERRIDE_DIR"

if claude_reached; then
  ok "launch reaches launch:task with heimdall-model-resolve present"
else
  bad "launch failed to reach launch:task with the resolver present"
  cat "$TRACE_FILE" >&2
fi

if stub_called "heimdall-model-resolve"; then
  bad "heimdall-model-resolve was invoked with no project override present — the main agent must stay unpinned"
  cat "$STUB_OUT" >&2
else
  ok "present resolver is NOT invoked absent an override — main agent inherits the operator's default, unpinned"
fi

# B2. resolver present AND a .planning/settings.json project override — the
#     main agent must STILL stay unpinned. default_code used to be read here
#     and applied to THIS launch (a second, subtler instance of the exact bug
#     CLAUDE.md's directive forbids, merely gated behind an opt-in file
#     instead of being unconditional): no code path anywhere in this repo
#     ever applied default_code to a DELEGATED coding subagent spawn, so
#     pinning the main agent was its entire real mechanical effect. Removed
#     from select_model() (bin/heimdall) and re-documented in
#     commands/save.md — the file is still injected verbatim into the
#     preamble by load_checkpoint_context(), so default_code remains visible
#     to the orchestrator as advisory text for ITS OWN subagent spawns,
#     exactly like parallelism/governance/avoid_dirs. It must never again
#     reach this launch's own MODEL_FLAG. Hermetic for the same reason as B:
#     cd into the dir that owns the constructed settings.json.
reset
OVERRIDE_DIR="$(mktemp -d /tmp/test-heimdall-override-XXXXXX)"
mkdir -p "$OVERRIDE_DIR/.planning"
cat > "$OVERRIDE_DIR/.planning/settings.json" <<'EOJSON'
{"model_routing": {"default_code": "opus"}}
EOJSON
( cd "$OVERRIDE_DIR" && run_hmd "some unknown task resolver present with override" )
rm -rf "$OVERRIDE_DIR"

if claude_reached; then
  ok "launch reaches launch:task with a project override present"
else
  bad "launch failed to reach launch:task with a project override present"
  cat "$TRACE_FILE" >&2
fi

if stub_called "heimdall-model-resolve"; then
  bad "heimdall-model-resolve was invoked for the main agent's own launch despite CLAUDE.md's unconditional 'never pinned' — a project-level default_code must stay advisory-only, never a mechanical override of THIS launch"
  cat "$STUB_OUT" >&2
else
  ok "project override present but main agent still unpinned — resolver not invoked, default_code is advisory-only (commands/save.md)"
fi

rm -f "$FAKE_BIN/heimdall-model-resolve"

# ══════════════════════════════════════════════════════════════════════════════
# 8c. THE WHOLE BUG CLASS, NOT JUST ONE INSTANCE — every launch-path helper must
#     be survivable, both ABSENT and PRESENT-BUT-NOT-EXECUTABLE.
#
#     8b pins ONE helper (heimdall-model-resolve). The defect it pins is a CLASS:
#     under `set -euo pipefail` an unguarded helper call kills the launcher. The
#     shapes that are fatal (measured on bash 3.2.57, not assumed):
#         X="$(helper)"        plain assignment          → FATAL
#         helper | while read  pipeline head (pipefail)  → FATAL
#         helper               bare simple command       → FATAL
#     and the shapes that are NOT:
#         local X="$(helper)"  (local's own status is 0) → survives
#         cmd "$(helper)"      (outer status governs)    → survives
#         helper || fallback / if helper / done < <(helper)
#     NOTE `2>/dev/null` silences the MESSAGE, never the exit status — it makes a
#     fatal call SILENT, not safe.
#
#     A lost +x bit is a distinct failure state from an absent file (chmod 000
#     survives a `[ -f ]` test but not `[ -x ]`), so both are exercised here.
# ══════════════════════════════════════════════════════════════════════════════
LAUNCH_HELPERS="heimdall-model-resolve skill-manager heimdall-face heimdall-reuse-metric heimdall-persona heimdall-frontdoor heimdall-comprehend heimdall-telemetry heimdall-haid"

for helper in $LAUNCH_HELPERS; do
  # ABSENT
  reset
  rm -f "$FAKE_BIN/$helper"
  run_hmd "unknown task absent $helper"
  if claude_reached; then
    ok "launch survives ABSENT $helper"
  else
    bad "ABSENT $helper aborted the launcher before launch:task"
    cat "$TRACE_FILE" >&2
  fi

  # PRESENT BUT NOT EXECUTABLE (lost +x bit — a partial/interrupted install)
  reset
  printf '#!/usr/bin/env bash\nexit 0\n' > "$FAKE_BIN/$helper"
  chmod 000 "$FAKE_BIN/$helper"
  run_hmd "unknown task noexec $helper"
  if claude_reached; then
    ok "launch survives NON-EXECUTABLE $helper (lost +x bit)"
  else
    bad "NON-EXECUTABLE $helper aborted the launcher before launch:task"
    cat "$TRACE_FILE" >&2
  fi
  rm -f "$FAKE_BIN/$helper"
done

# ══════════════════════════════════════════════════════════════════════════════
# 8d. `hmd --skills` MUST NOT die on a missing bin/skill-manager.
#
#     Sibling of the 8b defect, found by sweeping the class. Line ~2217 called the
#     helper as a PIPELINE HEAD:
#         "$PLUGIN_DIR/bin/skill-manager" status "$WORK_DIR" 2>/dev/null | while …
#     Under `pipefail` the pipeline inherits the helper's 127, `set -e` fires, and
#     `--skills` dies part-way — the entire "Commands:" help block below it never
#     prints. Worse than 8b: the `2>/dev/null` swallows the diagnostic, so the
#     user sees truncated output and NO error at all.
#
#     Pinned from both sides, same as 8b:
#       A. skill-manager ABSENT/non-exec → --skills still completes (rc 0) and
#          still prints the trailing Commands block.
#       B. skill-manager PRESENT         → it is still actually invoked with
#          `status`, so a guard can never silently shadow the real helper.
# ══════════════════════════════════════════════════════════════════════════════
# run_skills — like run_hmd but keeps stdout so we can assert the tail printed.
SKILLS_OUT="$(mktemp /tmp/test-hmd-skills-XXXXXX)"
run_skills() {
  PATH="$FAKE_BIN:$PATH" \
  HEIMDALL_HOME="$FAKE_HOME" \
  HEIMDALL_NO_INTRO=1 \
  HEIMDALL_NO_UPDATE_CHECK=1 \
  HMD_STUB_OUT="$STUB_OUT" \
  bash "$FAKE_BIN/heimdall" --skills >"$SKILLS_OUT" 2>/dev/null
}

# A1. absent
reset
rm -f "$FAKE_BIN/skill-manager"
if run_skills; then
  ok "--skills exits 0 with skill-manager ABSENT"
else
  bad "--skills died (rc $?) with skill-manager ABSENT"
fi
if grep -q "Install from registry" "$SKILLS_OUT"; then
  ok "--skills prints the trailing Commands block with skill-manager ABSENT"
else
  bad "--skills output truncated at the skill-manager pipeline (ABSENT)"
  tail -4 "$SKILLS_OUT" >&2
fi

# A2. present but not executable
reset
printf '#!/usr/bin/env bash\nexit 0\n' > "$FAKE_BIN/skill-manager"
chmod 000 "$FAKE_BIN/skill-manager"
if run_skills; then
  ok "--skills exits 0 with skill-manager NON-EXECUTABLE"
else
  bad "--skills died with a non-executable skill-manager"
fi
rm -f "$FAKE_BIN/skill-manager"

# B. present → still genuinely invoked (falsifier: a guard must not shadow it)
reset
make_stub skill-manager
if run_skills; then
  ok "--skills exits 0 with skill-manager PRESENT"
else
  bad "--skills failed with skill-manager present"
fi
if stub_called "skill-manager" && args_contain "skill-manager ARGS: status"; then
  ok "present skill-manager IS invoked with 'status' (guard does not shadow it)"
else
  bad "skill-manager present but never invoked with 'status'"
  cat "$STUB_OUT" >&2
fi
rm -f "$FAKE_BIN/skill-manager"
rm -f "$SKILLS_OUT"

# ══════════════════════════════════════════════════════════════════════════════
# 8e. MAIN-AGENT PIN GUARD — --resume and --team must never force --model either.
#
#     8b/8c pin select_model()'s own launch path (the bottom-of-file default
#     route). But bin/heimdall has THREE places that exec/spawn a `claude`
#     process for the main agent, and the pin bug this suite exists to catch
#     (CLAUDE.md "Model routing": "Main Claude Code agent: never pinned...
#     hmd does not hardcode opus — or anything else — for the main agent")
#     previously lived in ALL THREE:
#       - select_model()            (covered above, section 8b)
#       - --resume/--continue relaunch (`claude --continue ...`)
#       - --team tmux pane spawn       (`tmux send-keys ... claude --agent ...`)
#     A fix that only touched select_model() would leave --resume and --team
#     silently re-forcing opus on every relaunch/team pane — this section
#     closes that gap so the guard covers every operational spawn site, not
#     just one instance of the class.
# ══════════════════════════════════════════════════════════════════════════════

# --resume: claude --continue must carry no --model flag.
reset
make_stub claude
run_hmd --resume

if stub_called "claude" && args_contain "claude ARGS: --continue"; then
  ok "--resume reaches claude --continue"
else
  bad "--resume never invoked claude --continue"
  cat "$STUB_OUT" >&2
fi

if grep -q -- '--model' "$STUB_OUT" 2>/dev/null; then
  bad "--resume passed --model to claude — main agent must stay unpinned"
  cat "$STUB_OUT" >&2
else
  ok "--resume passes NO --model flag — main agent inherits the operator's default, unpinned"
fi

# --team: every spawned pane's claude invocation must carry no --model flag.
reset
make_stub tmux
run_hmd --team 2

if stub_called "tmux" && args_contain "tmux ARGS: new-session"; then
  ok "--team reaches tmux new-session"
else
  bad "--team never invoked tmux new-session"
  cat "$STUB_OUT" >&2
fi

if grep -q "claude --agent heimdall" "$STUB_OUT" 2>/dev/null; then
  ok "--team's send-keys carries the claude --agent heimdall launch line"
else
  bad "--team never sent a claude --agent heimdall launch line to any pane"
  cat "$STUB_OUT" >&2
fi

if grep -q -- '--model' "$STUB_OUT" 2>/dev/null; then
  bad "--team passed --model to a spawned pane — main agent must stay unpinned"
  cat "$STUB_OUT" >&2
else
  ok "--team panes get NO --model flag — main agent inherits the operator's default, unpinned"
fi
rm -f "$FAKE_BIN/tmux" "$FAKE_BIN/claude"

# ══════════════════════════════════════════════════════════════════════════════
# 9. Syntax check
# ══════════════════════════════════════════════════════════════════════════════
if bash -n "$REAL_BIN" 2>/dev/null; then
  ok "bin/heimdall passes bash -n syntax check"
else
  bad "bin/heimdall has syntax errors"
  bash -n "$REAL_BIN" >&2
fi

# ── summary ──────────────────────────────────────────────────────────────────
printf "\n  Results: %d passed, %d failed\n" "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ] || exit 1
