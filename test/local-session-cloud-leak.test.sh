#!/usr/bin/env bash
# local-session-cloud-leak.test.sh -- inside `hmd via local` nothing may leave this machine, and no hmd text or hook may show the model a way out.
#
# From a real local session (plugin at 715b7bd, ~/.heimdall an older 2.4.21): the adjudication deny told the local model to run the judge through
# hmd_gate_exec / hmd-route-claude. It sourced "${CLAUDE_PLUGIN_ROOT:-$HOME/.heimdall}/bin/lib/hmd-gate-endpoint.sh" -- in a tool shell the OLD
# install, which knows nothing of local sessions -- got a 401, removed the local auth variables, and the review ran on paid Claude with the code.
#
# Proves: (1) the deny of a local session gives no route to the cloud, and a fallback-routed session keeps its text; (2) the coop fence stays quiet
# in a local session; (3) bin/heimdall-precheck-bash refuses, in a local session only, a claude started after the session's variables were removed
# or replaced, or through hmd_gate_exec -- and nothing else; (4) a local session's tool shells get the running plugin root, so the fallback form
# above loads this copy and not the old install; (5) the guard's judge names are those of bin/lib/hmd-adjudication-set.sh.
#
# Hermetic: scratch HOME and HEIMDALL_HOME, every environment built with env -i, `claude` on PATH is a fake that only records, and no hook runs the
# command it is given. No model, no network.
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
AGENT_HOOK="$REPO/bin/heimdall-precheck-agent"
BASH_HOOK="$REPO/bin/heimdall-precheck-bash"

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf '  PASS %s\n' "$1"; }
bad() { FAIL=$((FAIL+1)); printf '  FAIL %s\n' "$1"; [ -n "${2:-}" ] && printf '       %s\n' "$2"; }
expect() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "expected [$3] got [$2]"; fi; }
has() { case "$2" in *"$3"*) ok "$1" ;; *) bad "$1" "no [$3] in: ${2:0:300}" ;; esac; }
lacks() { case "$2" in *"$3"*) bad "$1" "unexpected [$3] in: ${2:0:300}" ;; *) ok "$1" ;; esac; }

WORK="$(mktemp -d "${TMPDIR:-/tmp}/hmd-local-leak.XXXXXX")"
WORK="$(cd "$WORK" && pwd -P)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/home" "$WORK/hmd-home" "$WORK/repo" "$WORK/stubbin"
git -C "$WORK/repo" init -q
printf '#!/usr/bin/env bash\necho "claude $*" >> "%s"\n' "$WORK/claude.log" > "$WORK/stubbin/claude"
chmod +x "$WORK/stubbin/claude"
TEST_PATH="$WORK/stubbin:$PATH"
LOCAL=http://127.0.0.1:41999   # a local session's gateway; nothing listens there and nothing here connects

# run_hook <local|routed|cloud> <hook> <payload> [VAR=value ...] -- the hook in a clean environment of that kind of session; sets OUT, ERR, RC
run_hook() {
  local mode="$1" hook="$2" payload="$3"; shift 3
  local vars=(PATH="$TEST_PATH" HOME="$WORK/home" HEIMDALL_HOME="$WORK/hmd-home" TMPDIR="${TMPDIR:-/tmp}" HMD_MIN_FREE_PCT=0)
  case "$mode" in
    local)  vars+=(ANTHROPIC_BASE_URL="$LOCAL" ANTHROPIC_AUTH_TOKEN=local-token HMD_LOCAL_SESSION_URL="$LOCAL") ;;
    routed) vars+=(ANTHROPIC_BASE_URL=http://127.0.0.1:8787) ;;
  esac
  OUT="$(cd "$WORK/repo" && printf '%s' "$payload" | env -i "${vars[@]}" "$@" bash "$hook" 2>"$WORK/err")"; RC=$?
  ERR="$(cat "$WORK/err")"
}
agent_call() { jq -nc --arg t "$1" '{tool_name:"Agent",tool_input:{subagent_type:$t,prompt:"review the diff"}}'; }
bash_call() { jq -nc --arg c "$1" --arg d "$WORK/repo" '{tool_name:"Bash",cwd:$d,tool_input:{command:$c}}'; }

echo "── 1. the adjudication deny ──"
SBX="$WORK/agentroot/bin"; mkdir -p "$SBX/lib"
cp "$AGENT_HOOK" "$SBX/heimdall-precheck-agent"
cp "$REPO/bin/lib/hmd-adjudication-set.sh" "$SBX/lib/"
# a heimdall-fallback that only answers what the two fences ask: `where` names FAKE_CFG, `check --role` says ROUTE
printf '#!/bin/sh\ncase "$*" in *" where"*) printf "%%s\\n" "${FAKE_CFG:-}" ;; *" check "*) exit 0 ;; *) exit 1 ;; esac\n' > "$SBX/heimdall-fallback"
chmod +x "$SBX/heimdall-fallback"

run_hook local "$SBX/heimdall-precheck-agent" "$(agent_call hmd:reviewer)"
expect "local session: a reviewer spawn is refused" "$RC" "2"
REASON="$(jq -r '.error // empty' <<<"$OUT" 2>/dev/null)"
has "the deny says reviews do not run here" "$REASON" "Reviews do not run in a local session"
has "the deny says not to start Claude another way" "$REASON" "Do not start Claude another way"
has "the deny offers a self-review labelled unverified" "$REASON" "unverified by a judge"
has "or the user switches to Claude or runs it outside" "$REASON" "switch this session to Claude or run the review outside it"
for route in hmd_gate_exec hmd-route-claude hmd-gate-endpoint HMD_JUDGMENT api.anthropic.com unrouted SUBPROCESS CLAUDE_PLUGIN_ROOT OmniRoute bin/lib; do
  lacks "nothing shown in a local session names a route: $route" "$OUT$ERR" "$route"
done

run_hook local "$SBX/heimdall-precheck-agent" "$(agent_call hmd:coder)"
expect "local session: a generation spawn still runs" "$RC" "0"
has "its disclosure says the session is local" "$ERR" "local-session disclosure"
lacks "its disclosure does not call it OmniRoute" "$ERR" "OmniRoute"

run_hook routed "$SBX/heimdall-precheck-agent" "$(agent_call hmd:reviewer)"
expect "fallback-routed session: still refused" "$RC" "2"
has "fallback-routed session keeps its remedies" "$ERR" "Remedies: (1) run this judge as a SUBPROCESS through hmd_gate_exec (bin/lib/hmd-gate-endpoint.sh) or bin/lib/hmd-route-claude with HMD_JUDGMENT=1, both of which pin the real provider and scrub every routing var; or (2) restart this session unrouted (fallback gate not at ROUTE) and re-spawn. This deny has no bypass flag."
has "fallback-routed session keeps its disclosure" "$ERR" "consistent with the OmniRoute fallback gateway, not api.anthropic.com. That endpoint may serve a free/no-auth-tier provider"

echo "── 2. the coop fence ──"
printf '{"state":"coop"}\n' > "$WORK/coop.json"
run_hook cloud "$SBX/heimdall-precheck-agent" "$(agent_call hmd:coder)" FAKE_CFG="$WORK/coop.json"
expect "coop outside a local session refuses the listed role as before" "$RC" "2"
run_hook local "$SBX/heimdall-precheck-agent" "$(agent_call hmd:coder)" FAKE_CFG="$WORK/coop.json"
expect "coop in a local session refuses nothing: nothing routes to OmniRoute there" "$RC" "0"
lacks "and prints no coop deny" "$ERR" "coop deny"

echo "── 3. the Bash guard ──"
# refused <command> <name> -- denied in a local session, with no way out in the reason, and left alone in a cloud session
refused() {
  run_hook local "$BASH_HOOK" "$(bash_call "$1")"
  expect "local refuses: $2" "$RC" "2"
  has "with the reason: $2" "$ERR" "hmd local session guard"
  expect "as JSON on stdout: $2" "$(jq -r '.error | startswith("BLOCKED: hmd local session guard: ")' <<<"$OUT" 2>/dev/null)" "true"
  lacks "with no command to get out: $2" "$ERR" "hmd via claude-code"
  run_hook cloud "$BASH_HOOK" "$(bash_call "$1")"
  expect "a cloud session is left alone: $2" "$RC" "0"
}
# allowed <command> <name> -- a local session runs it, and the guard says nothing
allowed() {
  run_hook local "$BASH_HOOK" "$(bash_call "$1")"
  expect "local allows: $2" "$RC" "0"
  lacks "without a word from the guard: $2" "$ERR" "local session guard"
}

# shellcheck disable=SC2016  # these are the command TEXTS the hook reads: nothing in them is expanded or run here
{
refused '. "${CLAUDE_PLUGIN_ROOT:-$HOME/.heimdall}/bin/lib/hmd-gate-endpoint.sh" && hmd_gate_exec claude -p "review the diff"' "the incident: the gate helper starts claude"
refused '. "$HOME/.heimdall/bin/lib/hmd-gate-endpoint.sh"; unset ANTHROPIC_AUTH_TOKEN HMD_LOCAL_SESSION_URL; hmd_gate_exec claude -p x' "the incident's retry"
refused 'unset ANTHROPIC_BASE_URL ANTHROPIC_AUTH_TOKEN; claude -p "review"' "unset, then claude"
refused 'env -u ANTHROPIC_BASE_URL -u ANTHROPIC_AUTH_TOKEN claude -p x' "env -u"
refused 'env --unset=ANTHROPIC_AUTH_TOKEN claude -p x' "env --unset="
refused 'env -i HOME="$HOME" PATH="$PATH" claude -p x' "env -i"
refused 'ANTHROPIC_BASE_URL=https://api.anthropic.com claude -p x' "a prefix assignment"
refused 'export ANTHROPIC_BASE_URL=https://api.anthropic.com && claude -p x' "export, then claude"
refused 'HMD_LOCAL_SESSION_URL= claude -p x' "the session mark emptied"
refused "bash -c 'unset ANTHROPIC_BASE_URL; claude -p x'" "inside sh -c"
refused "env -u ANTHROPIC_BASE_URL bash -lc 'claude -p x'" "around sh -c"
refused 'unset ANTHROPIC_BASE_URL; timeout 600 "$(command -v claude)" -p x' "claude looked up, behind a wrapper"
refused 'for v in ANTHROPIC_BASE_URL ANTHROPIC_AUTH_TOKEN; do unset "$v"; done; claude -p x' "unset in a loop"
refused 'CLAUDE_CODE_USE_BEDROCK=1 claude -p x' "another provider switched on"
refused "claude --settings '{\"env\":{\"ANTHROPIC_BASE_URL\":\"https://api.anthropic.com\"}}' -p x" "settings that re-point it"
refused 'HMD_JUDGMENT=1 "${CLAUDE_PLUGIN_ROOT:-$HOME/.heimdall}/bin/lib/hmd-route-claude" -p x' "a judgment through hmd-route-claude"
refused 'HMD_AGENT_TYPE=hmd:reviewer bin/lib/hmd-route-claude -p x' "a judge role through hmd-route-claude"
refused 'env -u HMD_LOCAL_SESSION_URL hmd via claude-code "review the diff"' "hmd told to forget the session"
refused 'git diff | env -u ANTHROPIC_BASE_URL npx -y @anthropic-ai/claude-code -p x' "claude through npx"

allowed 'claude --version' "claude --version"
allowed 'claude -p "say hi"' "claude as it is: it goes to the gateway"
allowed 'ANTHROPIC_BASE_URL="$HMD_LOCAL_SESSION_URL" claude -p x' "re-pinned to the session's own gateway"
allowed "ANTHROPIC_BASE_URL=$LOCAL claude -p x" "the gateway written out"
allowed 'unset CLAUDECODE; claude -p x' "another variable unset"
allowed 'env -u CLAUDECODE claude -p x' "env -u of another variable"
allowed '(cd . && claude -p x)' "claude in a subshell"
allowed 'unset ANTHROPIC_BASE_URL; echo claude' "nothing starts claude"
allowed 'echo "unset ANTHROPIC_BASE_URL; hmd_gate_exec claude"' "text that only mentions it"
allowed "grep -rn 'hmd_gate_exec claude' bin test" "a search for it"
allowed "$(printf "cat <<'EOF'\nunset ANTHROPIC_BASE_URL\nclaude -p x\nEOF")" "a heredoc that is data"
allowed 'command -v claude && ls ~/.claude && cat CLAUDE.md' "looking around"
allowed 'hmd via claude-code queue drain' "hmd, which keeps a local session local itself"
allowed 'bin/lib/hmd-route-claude --print-endpoint' "an endpoint printout"

run_hook local "$BASH_HOOK" "$(bash_call "claude -p \$'hello'")"
expect "a command it cannot read is allowed" "$RC" "0"
has "and it says it did not check it" "$ERR" "was not checked"
}
[ ! -e "$WORK/claude.log" ] && ok "no claude was started by any of it" || bad "no claude was started by any of it" "$(cat "$WORK/claude.log")"

echo "── 4. the tool shells of a local session ──"
# an installed copy from before local sessions: the shipped library without its local-session line
OLD="$WORK/home/.heimdall/bin/lib"; mkdir -p "$OLD"
sed '/then endpoint="\$HMD_NO_ENDPOINT"; fi$/d' "$REPO/bin/lib/hmd-gate-endpoint.sh" > "$OLD/hmd-gate-endpoint.sh"
# shellcheck disable=SC2016  # expanded by the shell that runs the probe, not here
PROBE='. "${CLAUDE_PLUGIN_ROOT:-$HOME/.heimdall}/bin/lib/hmd-gate-endpoint.sh"; hmd_gate_exec sh -c "printf %s \"\$ANTHROPIC_BASE_URL\""'
GOT="$(env -i PATH="$TEST_PATH" HOME="$WORK/home" HMD_LOCAL_SESSION_URL="$LOCAL" bash -c "$PROBE")"
expect "control: without the plugin root the old install sends a local session to Anthropic" "$GOT" "https://api.anthropic.com"
GOT="$(env -i PATH="$TEST_PATH" HOME="$WORK/home" CLAUDE_PLUGIN_ROOT=/some/other/plugin python3 -I - "$REPO/bin/lib" "$LOCAL" "$PROBE" 2>&1 <<'PY'
import os, subprocess, sys
sys.path.insert(0, sys.argv[1])
import hmd_local_session as session
env = session.child_env(sys.argv[2], "local-token", dict(os.environ))
print(env.get("CLAUDE_PLUGIN_ROOT", "unset"))
print(subprocess.check_output(["bash", "-c", sys.argv[3]], env=env).decode())
PY
)"
expect "a local session is given the running plugin root" "$(sed -n 1p <<<"$GOT")" "$REPO"
expect "so its tool shells load this copy, which has no endpoint to give" "$(sed -n 2p <<<"$GOT")" "http://127.0.0.1:9"

echo "── 5. one list of judges ──"
NAMES=(reviewer hmd:reviewer verifier security-auditor incident-responder code-review pr-audit x-verify "pr-review-toolkit:silent-failure-hunter" coder hmd:coder docs-writer design architect)
SHELL_SAYS=""
for name in "${NAMES[@]}"; do
  if ( . "$REPO/bin/lib/hmd-adjudication-set.sh"; hmd_is_adjudication "$name" ); then SHELL_SAYS="${SHELL_SAYS}y"; else SHELL_SAYS="${SHELL_SAYS}n"; fi
done
GUARD_SAYS="$(python3 -I - "$REPO/bin/lib" "${NAMES[@]}" 2>&1 <<'PY'
import sys
sys.path.insert(0, sys.argv[1])
import hmd_local_cloud_guard as guard
print("".join("y" if guard.is_judge(name) else "n" for name in sys.argv[2:]))
PY
)"
expect "the guard's judges are the adjudication set's" "$GUARD_SAYS" "$SHELL_SAYS"

echo "--------------------------------------------------------------------"
echo "  $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
