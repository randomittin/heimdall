#!/usr/bin/env bash
# test/python-isolated-hostile-repo.test.sh
# budget: 120s: every hook runs twice (clean, then under an empty PYTHONPATH entry), and five narrow mutants once.
#
# Hooks and status lines run with the open repository as current directory. test/python_isolated_hooks.py builds one whose
# top directory ships a stand-in for every stdlib module name, sitecustomize and usercustomize, and runs every command of
# hooks/hooks.json and both status lines inside it.
#
# PROOFS: nothing is imported from the repository, with a clean environment and with a PYTHONPATH holding an empty entry.
# MUTANTS: an unisolated status line, the old PYTHONPATH construction, a missing entry guard and a vendored script started
#          inside the repository each let an import through.
#
# HOME, HEIMDALL_HOME and the repo live under one temp dir; claude, curl, gh and friends are stubs; the proxies point at a
# closed port, and where sandbox-exec can start (macOS, not already sandboxed) the network is denied too.

set -uo pipefail

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$SELF_DIR/.." && pwd)"
DRIVER="$SELF_DIR/python_isolated_hooks.py"

PASS=0; FAIL=0
ok()  { printf '  \033[32mPASS\033[0m %s\n' "$1"; PASS=$((PASS + 1)); }
bad() { printf '  \033[31mFAIL\033[0m %s\n' "$1"; FAIL=$((FAIL + 1)); }

command -v python3 >/dev/null 2>&1 || { echo "FATAL: python3 required"; exit 1; }
command -v jq >/dev/null 2>&1 || { echo "FATAL: jq required (hooks read their payload with it)"; exit 1; }
command -v git >/dev/null 2>&1 || { echo "FATAL: git required"; exit 1; }
PY="$(python3 -I -c 'import sys; print(sys.executable)')"
T="$(mktemp -d "${TMPDIR:-/tmp}/hmd-py-hostile.XXXXXX")" || exit 1
T="$(cd "$T" && pwd -P)" || exit 1
trap 'pkill -9 -f "$T/" 2>/dev/null; rm -rf "$T"' EXIT

SANDBOX=()
PROFILE='(version 1)(allow default)(deny network*)(allow network* (local unix-socket) (remote unix-socket))'
# sandbox-exec cannot apply a profile from inside another sandbox: use it only where it starts.
if command -v sandbox-exec >/dev/null 2>&1 && sandbox-exec -p "$PROFILE" true >/dev/null 2>&1; then
  SANDBOX=(sandbox-exec -p "$PROFILE")
fi

# plugin <dir>: a copy of the plugin, so that everything a hook leaves running names this temp dir and can be ended.
plugin() {
  mkdir -p "$1"
  ( cd "$REPO" && tar --exclude __pycache__ -cf - bin hooks sentinels sidecars .claude-plugin settings.json ) | tar -xf - -C "$1"
}
# drive <name> <plugin dir> [driver args]: prints the driver's report; status 0 only when nothing was imported.
drive() {
  local name="$1" dir="$2"; shift 2
  mkdir -p "$T/$name"
  ( cd "$T" && ${SANDBOX[@]+"${SANDBOX[@]}"} "$PY" -I "$DRIVER" "$dir" "$T/$name" "$@" 2>&1 )
}
# caught <what> <name> <plugin dir> [driver args]: the mutant must be seen importing from the repository.
caught() {
  local what="$1" out; shift
  out="$(drive "$@")" && { bad "mutant not caught: $what ($(printf '%s' "$out" | tail -1))"; return; }
  if printf '%s' "$out" | grep -q '^RAN'; then ok "mutant caught: $what"; else bad "mutant run broke: $what: $(printf '%s' "$out" | tail -3)"; fi
}

plugin "$T/plugin"
out="$(drive clean "$T/plugin" --no-bytecode)"; rc=$?
if [ "$rc" = 0 ]; then ok "every hook and status line: nothing imported from the repository ($(printf '%s' "$out" | tail -1))"
else bad "clean environment:"; printf '%s\n' "$out"; fi
# That run had PYTHONDONTWRITEBYTECODE set. -I drops it, so the isolated starts that load hmd modules hand it on as -B.
cached() { find "$1" -name '*.pyc' | head -3 | tr '\n' ' '; }
left="$(cached "$T/plugin")"
if [ -z "$left" ]; then ok "with PYTHONDONTWRITEBYTECODE set, no hook or status line writes a cache into hmd's tree"
else bad "caches written into hmd's own tree: $left"; fi
# hooks/subagent-statusline.sh is vendored from another repository (vendor/vendor.lock.json) and starts its renderer with the
# caller's PYTHONPATH as it is: it needs the entry guard upstream, so this environment leaves it out.
out="$(drive entry "$T/plugin" --pythonpath :/nonexistent --skip statusline:subagent)"; rc=$?
if [ "$rc" = 0 ]; then ok "the same under a PYTHONPATH with an empty entry ($(printf '%s' "$out" | tail -1))"
else bad "empty PYTHONPATH entry:"; printf '%s\n' "$out"; fi

GUARD_LINE='^case ":\${PYTHONPATH-}:" in '
plugin "$T/m1"
sed 's/" -I /" /g; s/python3 -I /python3 /g' "$REPO/bin/heimdall-ctx-meter" > "$T/m1/bin/heimdall-ctx-meter"
caught "the context meter's inline python without -I, reached from the status line" m1run "$T/m1" --only statusline:statusline.sh

plugin "$T/m2"
sed -e "/$GUARD_LINE/d" -e 's|PYTHONPATH="\$BINDIR/lib[^"]*"|PYTHONPATH="$BINDIR/lib:${PYTHONPATH:-}"|g' \
  "$REPO/bin/heimdall-maintain-loop" > "$T/m2/bin/heimdall-maintain-loop"
caught "the maintain loop's old PYTHONPATH (an empty entry)" m2run "$T/m2" --only maintain-resume-hint

plugin "$T/m3"
sed -e "/$GUARD_LINE/d" "$REPO/bin/lib/hook-enabled.sh" > "$T/m3/bin/lib/hook-enabled.sh"
caught "hooks without the entry guard, empty PYTHONPATH entry" m3run "$T/m3" --only phone-control-pretool --pythonpath :/nonexistent

plugin "$T/m4"
sed 's|(cd / && \\"\$SLREG\\" register >/dev/null)|\\"$SLREG\\" register >/dev/null|' "$REPO/hooks/hooks.json" > "$T/m4/hooks/hooks.json"
caught "the session bootstrap starting the vendored register script inside the repository" m4run "$T/m4" --only session-bootstrap

plugin "$T/m5"
grep -rlF '${PYTHONDONTWRITEBYTECODE:+-B}' "$T/m5/bin" "$T/m5/hooks" "$T/m5/sentinels" | tr '\n' '\0' |
  xargs -0 sed -i.orig 's/ \${PYTHONDONTWRITEBYTECODE:+-B}//g'
drive m5run "$T/m5" --only inbox-deliver --no-bytecode >/dev/null
if [ -n "$(cached "$T/m5")" ]; then ok "mutant caught: isolated hook code that drops PYTHONDONTWRITEBYTECODE"
else bad "mutant not caught: no cache written without the pass-through"; fi

printf '\npython-isolated-hostile-repo: %d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
