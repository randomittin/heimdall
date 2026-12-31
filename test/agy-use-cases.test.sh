#!/usr/bin/env bash
# test/agy-use-cases.test.sh — end-to-end user journeys for Heimdall on Antigravity CLI (`agy`).
#
# Reuses test/use-cases/lib.sh to snapshot the checkout and walk real user doors:
#   Journey A: clean install with `agy` present -> stages .agy-plugin, installs plugin & statusline config
#   Journey B: cold launch (`hmd --backend agy "task"`) -> auto-links native plugin, sets HMD_EXEC_BACKEND=agy, no CC sign-in nag
#   Journey C: resume (`hmd --backend agy --resume`) -> continues conversation & restores goal/state preamble,
#              in a repository the person trusts, and only there
#   Journey D: session-fork wave under HMD_EXEC_BACKEND=agy -> routes worker tasks through agy, never claude
#   Journey E: uninstall (`hmd --uninstall --yes`) -> cleans up ~/.heimdall, agy statusline, and plugins/hmd link
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=use-cases/lib.sh
. "$HERE/use-cases/lib.sh"
# shellcheck source=lib/trust-repo.sh
. "$HERE/lib/trust-repo.sh"

uc_begin 99_agy_use_cases
uc_need_crypto
uc_tree
uc_fakebin

# Add fake `agy` to UC_BIN alongside lib.sh's fake `claude` and `security`.
UC_AGY_LOG="$UC_ROOT/agy.log"
: > "$UC_AGY_LOG"
cat > "$UC_BIN/agy" <<'EOF'
#!/usr/bin/env bash
echo "agy $*" >> "${UC_AGY_LOG:-/dev/null}"
if [ "${1:-}" = "plugin" ] && [ "${2:-}" = "install" ]; then
  src="${3:-}"
  if [ -d "$src" ] && [ -f "$src/hooks.json" ]; then
    dst="$HOME/.gemini/config/plugins/hmd"
    mkdir -p "$(dirname "$dst")"
    rm -rf "$dst"
    cp -R "$src" "$dst"
    exit 0
  fi
  exit 1
fi
for a in "$@"; do
  if [ "$a" = "-p" ]; then
    echo '{"session_id":"agy-uc-sess","modelName":"flash","result":"fake agy finished the task","usageMetadata":{"promptTokenCount":42,"candidatesTokenCount":13,"cachedContentTokenCount":5}}'
    exit 0
  fi
done
if [ -n "${UC_PREAMBLE_COPY:-}" ] && [ -n "${HEIMDALL_AGY_PREAMBLE_FILE:-}" ] && [ -r "${HEIMDALL_AGY_PREAMBLE_FILE:-}" ]; then
  cp "$HEIMDALL_AGY_PREAMBLE_FILE" "$UC_PREAMBLE_COPY"
fi
exit 0
EOF
chmod +x "$UC_BIN/agy"

uc_sandbox agy_full

# ── Journey A: Clean install with agy on PATH ────────────────────────────────
uc_install "$UC_HOME" "$UC_WORK" SHELL=/bin/zsh UC_AGY_LOG="$UC_AGY_LOG"
uc_rc "A1 clean install completes with agy on PATH" 0
HMD="$UC_HOME/.local/bin/hmd"
HH="$UC_HOME/.heimdall"

if [ -x "$HMD" ]; then uc_ok "A2 hmd installed to ~/.local/bin"; else uc_bad "A2 missing $HMD"; fi
if [ -f "$HH/.agy-plugin/hooks.json" ] && [ -d "$HH/.agy-plugin/agents" ]; then
  uc_ok "A3 installer staged standalone .agy-plugin bundle"
else
  uc_bad "A3 installer did not stage .agy-plugin"
fi
if [ -f "$UC_HOME/.gemini/config/plugins/hmd/hooks.json" ]; then
  uc_ok "A4 installer ran agy plugin install cleanly"
else
  uc_bad "A4 plugin was not installed into ~/.gemini/config/plugins/hmd"
fi
uc_jq "A5 installer registered statusLine in agy settings.json" '.statusLine.command | contains("bin/heimdall-statusline")' "$UC_HOME/.gemini/antigravity-cli/settings.json"

# ── Journey B: Cold launch in an empty folder on --backend agy ───────────────
NEW_PROJ="$UC_ROOT/new-agy-proj"
mkdir -p "$NEW_PROJ"
: > "$UC_CLAUDE_LOG"
: > "$UC_AGY_LOG"

# Verify standalone checkout link auto-staging too using a fresh HOME without install
FRESH_HOME="$UC_ROOT/fresh-agy-home"
mkdir -p "$FRESH_HOME/.heimdall"
uc_run "$FRESH_HOME" "$NEW_PROJ" UC_AGY_LOG="$UC_AGY_LOG" HMD_AGY_BIN="$UC_BIN/agy" \
  -- "$UC_TREE/bin/heimdall" --backend agy --no-goal "build a file renamer"
uc_rc "B1 cold launch via --backend agy finishes cleanly" 0
uc_has "B4 HUD statusline renders on cold agy launch stderr" "$UC_ERR" "HEIMDALL|⛭|watching|PASS|FAIL|HEAD"
uc_lacks "B2 does not nag to sign in to Claude Code" "$UC_OUT" 'Not signed in to Claude Code'
uc_has "B3 invokes agy rather than claude" "$UC_AGY_LOG" 'build a file renamer'
if [ ! -s "$UC_CLAUDE_LOG" ]; then
  uc_ok "B4 zero calls leaked to claude"
else
  uc_bad "B4 claude was unexpectedly invoked" "$(cat "$UC_CLAUDE_LOG")"
fi
if [ -L "$FRESH_HOME/.gemini/config/plugins/hmd" ] && [ -f "$FRESH_HOME/.gemini/config/plugins/hmd/hooks.json" ]; then
  uc_ok "B5 cold launch auto-staged & symlinked native plugin for agy"
else
  uc_bad "B5 cold launch failed to auto-stage plugin for agy"
fi

# ── Journey C: Resume session + restore goal on --backend agy ────────────────
PROJ="$UC_WORK/app"
mkdir -p "$PROJ/.planning"
(cd "$PROJ" && git init -q && git config user.email dev@example.com && git config user.name Dev && touch a && git add a && git commit -q -m init)
uc_run "$UC_HOME" "$PROJ" -- "$UC_TREE/bin/heimdall-state" init
uc_rc "C0 state init" 0
GOAL="all checkout integration tests pass"
uc_run "$UC_HOME" "$PROJ" -- "$UC_TREE/bin/heimdall-state" goal-set "$GOAL" agent
uc_rc "C1 goal-set recorded" 0
printf '# State\nphase: integration\n' > "$PROJ/.planning/STATE.md"

# What a repository keeps in .planning reaches the session once the person trusts that repository, and then marked as project
# notes, not as the person's own instructions (f913da4, 2026-12-30). First the same resume without that yes.
PRE_UNTRUSTED="$UC_ROOT/resume-preamble-untrusted.txt"
uc_run "$UC_HOME" "$PROJ" UC_AGY_LOG="$UC_AGY_LOG" UC_PREAMBLE_COPY="$PRE_UNTRUSTED" \
  HMD_AGY_BIN="$UC_BIN/agy" -- "$HMD" --backend agy --resume
uc_has "(control) before the person trusts the repository, agy is handed hmd's preamble" "$PRE_UNTRUSTED" '^heimdall resumed\.$'
uc_lacks "...and the repository's goal is not in it" "$PRE_UNTRUSTED" "$GOAL"
HOME="$UC_HOME" HEIMDALL_HOME="$HH" trust_repo "$PROJ" || uc_bad "(setup) the person trusts the repository"

PRE_COPY="$UC_ROOT/resume-preamble.txt"
: > "$UC_AGY_LOG"
uc_run "$UC_HOME" "$PROJ" UC_AGY_LOG="$UC_AGY_LOG" UC_PREAMBLE_COPY="$PRE_COPY" \
  HMD_AGY_BIN="$UC_BIN/agy" -- "$HMD" --backend agy --resume
uc_rc "C2 --backend agy --resume exits 0" 0
uc_has "C3 calls agy --continue with --agent heimdall" "$UC_AGY_LOG" '^agy --continue --agent heimdall '
sed -n '/^--- PROJECT NOTES [0-9a-f]* ---$/,/^--- END PROJECT NOTES [0-9a-f]* ---$/p' "$PRE_COPY" > "$UC_ROOT/resume-notes.txt"
uc_has "C4 resume preamble carries restored goal, among the project notes" "$UC_ROOT/resume-notes.txt" "^ACTIVE GOAL: /goal ${GOAL}\$"

# ── Journey D: session-fork routes workers through agy when HMD_EXEC_BACKEND=agy ─
WAVES_JSON="$UC_ROOT/waves.json"
cat > "$WAVES_JSON" <<'EOF'
[
  [
    {"id": "t1", "prompt": "wave worker one", "role": "hmd:coder"},
    {"id": "t2", "prompt": "wave worker two", "role": "hmd:test-runner"}
  ]
]
EOF
: > "$UC_CLAUDE_LOG"
: > "$UC_AGY_LOG"
uc_run "$UC_HOME" "$PROJ" HMD_EXEC_BACKEND=agy HMD_AGY_BIN="$UC_BIN/agy" UC_AGY_LOG="$UC_AGY_LOG" \
  -- "$UC_TREE/bin/session-fork" run "$WAVES_JSON"
uc_rc "D1 session-fork runs wave under HMD_EXEC_BACKEND=agy" 0
uc_has "D2 session-fork routed workers via agy" "$UC_AGY_LOG" 'wave worker one'
if [ ! -s "$UC_CLAUDE_LOG" ]; then
  uc_ok "D3 session-fork made zero claude calls under agy backend"
else
  uc_bad "D3 session-fork leaked to claude" "$(cat "$UC_CLAUDE_LOG")"
fi

# ── Journey E: Uninstall leaves nothing behind ───────────────────────────────
uc_run "$FRESH_HOME" "$NEW_PROJ" -- "$UC_TREE/bin/heimdall" --uninstall --yes
uc_rc "E1 uninstall --yes exits 0" 0
if [ ! -e "$FRESH_HOME/.gemini/config/plugins/hmd" ]; then
  uc_ok "E2 uninstall removed Heimdall plugin link from ~/.gemini/config/plugins"
else
  uc_bad "E2 plugin link survived uninstall"
fi

uc_finish
