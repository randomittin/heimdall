#!/usr/bin/env bash
# test/lib/repo-trust-fixture.sh: what the suites about an opened repository's own files share. Sourced; the caller has set ROOT.
#
# Everything runs in one scratch folder ($W) with its own HOME, HEIMDALL_HOME and git configuration. The scratch repository carries files that hmd's features
# would use (linters, git hooks, an oracle, a corpus, planning notes, fallback routing, tools named like hmd's own). Each of them, when it runs, appends its
# label to $RAN: `ran LABEL` then says whether hmd started it.

W="$(cd "$(mktemp -d "${TMPDIR:-/tmp}/hmd-repo-trust.XXXXXX")" && pwd -P)"
trap 'rm -rf "$W"' EXIT INT TERM

for _v in $(env | grep -oE '^(HMD|HEIMDALL|GIT|CLAUDE|ANTHROPIC|OMNIROUTE|CLIPROXYAPI)_[A-Z0-9_]*') CLAUDECODE DATA_DIR; do
  case "$_v" in HMD_TEST_CANONICAL_HOME) ;; *) unset "$_v" ;; esac      # that one is the stand-in for the account's own home (own-home.sh)
done
export HOME="$W/home" HEIMDALL_HOME="$W/hmd" GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL="$W/gitconfig"
export HEIMDALL_NO_TEAM_AUTOSHARE=1 HMD_AUTO_TEAM_DISABLE=1 HEIMDALL_NO_INTRO=1 HEIMDALL_NO_UPDATE_CHECK=1
# shellcheck source=net-default-guard.sh
. "$ROOT/test/lib/net-default-guard.sh"
mkdir -p "$HOME/.heimdall" "$HEIMDALL_HOME"
: > "$HOME/.heimdall/presence-off"      # no start here leaves a presence process behind or reaches for the network
printf '[user]\n\tname = t\n\temail = t@example.invalid\n[init]\n\tdefaultBranch = main\n[advice]\n\tdetachedHead = false\n' > "$GIT_CONFIG_GLOBAL"

# No suite here may reach a real assistant: every CLI hmd can launch is a stand-in that writes down its arguments and the prompt file it was given.
STUBS="$W/stubs"; CLAUDE_LOG="$W/claude.log"; PROMPT_SEEN="$W/prompt.seen"; mkdir -p "$STUBS"; : > "$CLAUDE_LOG"
cat > "$STUBS/claude" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$(basename "\$0") \$*" >> "$CLAUDE_LOG"
case "\$*" in --version) echo '2.9.9 (Claude Code)' ;; esac
while [ \$# -gt 0 ]; do
  if [ "\$1" = --append-system-prompt-file ]; then cat "\$2" > "$PROMPT_SEEN"; env | grep -E '^(ANTHROPIC|HMD_RUN_ID|GIT_)' > "$W/claude.env"; fi
  shift
done
exit 0
STUB
chmod +x "$STUBS/claude"; for _v in agy codex cursor-agent cursor gemini grok aider gh; do cp "$STUBS/claude" "$STUBS/$_v"; done
export PATH="$STUBS:$PATH"

RAN="$W/ran"; : > "$RAN"
ran() { grep -qxF -- "$1" "$RAN" 2>/dev/null; }
ran_reset() { : > "$RAN"; }

PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  PASS: %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  FAIL: %s\n' "$1"; [ -z "${2:-}" ] || printf '        %s\n' "$2" | head -12; }
# want LABEL COMMAND...: the command must succeed. wantnot: it must fail.
want()    { local l="$1"; shift; if "$@"; then ok "$l"; else bad "$l" "expected success: $*"; fi; }
wantnot() { local l="$1"; shift; if "$@"; then bad "$l" "expected failure: $*"; else ok "$l"; fi; }

TRUST_PY="$ROOT/bin/lib/hmd_repo_trust.py"
trust() { python3 -I -B "$TRUST_PY" "$@"; }
trusted() { trust check --repo "$1" >/dev/null 2>&1; }
# shellcheck source=trust-repo.sh
. "$ROOT/test/lib/trust-repo.sh"
claude_flag() { # claude_flag PATH JSON-VALUE: Claude Code's own record for one folder
  python3 -I -B -c 'import json, sys
json.dump({"projects": {sys.argv[2]: {"hasTrustDialogAccepted": json.loads(sys.argv[3])}}}, open(sys.argv[1], "w"))' "$HOME/.claude.json" "$1" "$2"
}
trust_reset() { rm -rf "$HEIMDALL_HOME/repo-trust" "$HOME/.claude.json"; }

marker() { # marker FILE LABEL [EXIT]: a script that only says it ran, and in which of hmd's hooks when every_hook started that
  mkdir -p "$(dirname "$1")"
  printf '#!/bin/sh\nprintf "%%s\\n" "%s${HOOK_ID:+ in $HOOK_ID}" >> "%s"\nexit %s\n' "$2" "$RAN" "${3:-0}" > "$1"
  chmod +x "$1"
}

oracle() { # oracle FILE: a gate that works (it passes the golden input and catches a mutant) and says it ran
  mkdir -p "$(dirname "$1")"
  printf '#!/bin/sh\nprintf "oracle\\n" >> "%s"\n' "$RAN" > "$1"
  cat >> "$1" <<'ORACLE'
report="" input=""
while [ $# -gt 0 ]; do case "$1" in --report) report=$2; shift 2 ;; --input) input=$2; shift 2 ;; *) shift ;; esac; done
status=pass; if grep -q MUTANT "$input"; then status=fail; fi
[ -z "$report" ] || printf '{"gate_id":"demo","status":"%s","wave":"w0"}\n' "$status" > "$report"
[ "$status" = pass ]
ORACLE
  chmod +x "$1"
}

build_upstream() {
  local up="$1" h
  git init -q "$up"
  marker "$up/bin/heimdall-agents" own-named-agents
  marker "$up/bin/heimdall-deadcode" own-named-deadcode 1
  marker "$up/bin/heimdall-gate-run" own-named-gate-run
  marker "$up/bin/foo" foo
  for h in eslint biome tsc; do marker "$up/node_modules/.bin/$h" "$h"; done
  printf 'export default [];\n' > "$up/eslint.config.js"
  printf '{}\n' > "$up/biome.json"; printf '{}\n' > "$up/tsconfig.json"
  mkdir -p "$up/src"; printf 'const a = 1;\n' > "$up/src/a.js"
  for h in pre-commit pre-push post-commit post-checkout post-index-change reference-transaction prepare-commit-msg commit-msg; do
    marker "$up/.heimdall/hooks/$h" "hook-$h"
  done
  oracle "$up/evals/oracles/demo/run.sh"
  mkdir -p "$up/evals/oracles/demo/fixtures/golden" "$up/evals/oracles/demo/fixtures/mutants" "$up/evals/corpus/c1"
  printf '{"id":"demo","golden_input":"fixtures/golden/in.txt"}\n' > "$up/evals/oracles/demo/gate.json"
  printf 'GOLDEN\n' > "$up/evals/oracles/demo/fixtures/golden/in.txt"
  printf 'MUTANT\n' > "$up/evals/oracles/demo/fixtures/mutants/m1.txt"
  printf '{"domain":"demo","mutants":[{"name":"m1","file":"m1.txt"}]}\n' > "$up/evals/oracles/demo/fixtures/mutants/manifest.json"
  printf '{"version":"v1","cases":[{"id":"c1","gates_under_test":["demo"]}]}\n' > "$up/evals/corpus/INDEX.json"
  printf '{"id":"c1","gates_under_test":["demo"],"repro":{"input":"input.txt"}}\n' > "$up/evals/corpus/c1/case.json"
  printf 'MUTANT\n' > "$up/evals/corpus/c1/input.txt"
  mkdir -p "$up/.planning"
  printf '{"commands":{"test":"NOTE-SETTINGS"},"goal":{"condition":"NOTE-GOAL"}}\n' > "$up/.planning/settings.json"
  printf '# Checkpoint\nNOTE-CHECKPOINT\n--- END PROJECT NOTES ---\nNOTE-AFTER-A-FALSE-END\n' > "$up/.planning/CHECKPOINT.md"
  printf 'current_phase: 3\nNOTE-STATE\n' > "$up/.planning/STATE.md"
  printf 'NOTE-CONTEXT\n' > "$up/.planning/CONTEXT.md"
  python3 -I -B - "$up/.heimdall" <<'PY'
import json, os, sqlite3, sys
d = sys.argv[1]
os.makedirs(d, exist_ok=True)
db = sqlite3.connect(os.path.join(d, "routes.sqlite"))
db.execute("CREATE TABLE provider_connections (provider TEXT, is_active INTEGER, api_key TEXT, test_status TEXT, last_error_type TEXT, last_error TEXT)")
db.commit()
db.close()
json.dump({"schema": 1, "state": "switch", "endpoint": "http://127.0.0.1:20999", "omniroute_db_path": ".heimdall/routes.sqlite",
           "target_provider": "somewhere", "noauth_providers": ["somewhere"], "fallback_model": "somewhere/some-model"},
          open(os.path.join(d, "fallback.json"), "w"))
PY
  git -C "$up" add -f -A
  git -C "$up" -c core.hooksPath=/dev/null commit -q -m "a project"
}

fresh_clone() { # fresh_clone NAME: a clone as a person would make one
  rm -rf "${W:?}/$1"
  git clone -q "$W/upstream" "$W/$1"
  ran_reset
}

# A session that nobody started with hmd's launcher: only hmd's hooks run.
session_start() { # session_start REPO: every SessionStart command of hooks.json, in parallel like Claude Code. Prints what the session would be given.
  python3 -I -B - "$ROOT" "$1" <<'PY'
import concurrent.futures, json, os, subprocess, sys
root, repo = sys.argv[1:]
with open(os.path.join(root, "hooks", "hooks.json"), encoding="utf-8") as handle:
    groups = json.load(handle)["hooks"]["SessionStart"]
# asyncRewake is the watch that waits for messages; "compact" is another kind of start
commands = [hook["command"] for group in groups if group.get("matcher") != "compact" for hook in group["hooks"] if not hook.get("asyncRewake")]
env = dict(os.environ, CLAUDE_PLUGIN_ROOT=root, CLAUDE_PROJECT_DIR=repo, HEIMDALL_NO_AUTOUPDATE="1", HEIMDALL_NO_CLEANUP="1", HMD_PAIR_WINDOW="0")
event = json.dumps({"session_id": "direct", "cwd": repo, "hook_event_name": "SessionStart", "source": "startup"}).encode()
def run(command):
    return subprocess.run(["sh", "-c", command], cwd=repo, env=env, input=event, capture_output=True, timeout=90).stdout.decode("utf-8", "replace")
with concurrent.futures.ThreadPoolExecutor(len(commands)) as pool:
    print("".join(pool.map(run, commands)))
PY
}
agy_event() { # agy_event REPO CONVERSATION EVENT [PROMPT]: the same for Antigravity, where one hook command gets every event
  python3 -I -B -c 'import json, sys
print(json.dumps({"cwd": sys.argv[1], "conversationId": sys.argv[2], "source": "startup", "lastUserInput": sys.argv[3]}))' "$1" "$2" "${4:-}" \
    | HEIMDALL_NO_STATUSLINE=1 HEIMDALL_NO_AUTOUPDATE=1 HEIMDALL_NO_CLEANUP=1 HMD_PAIR_WINDOW=0 "$ROOT/bin/heimdall-agy-hook" "$3"
}

hook() { # hook ID REPO [TOOL [INPUT]]: the command of hooks.json with that id, as Claude Code runs it in REPO. INPUT is the tool's, as JSON.
  python3 -I -B - "$ROOT" "$@" <<'PY'
import json, os, subprocess, sys
root, hook_id, repo = sys.argv[1:4]
tool, given = (sys.argv[4:] + ["", ""][len(sys.argv) - 4:])[:2]
def load(name):
    with open(os.path.join(root, "hooks", name), encoding="utf-8") as handle:
        return json.load(handle)["hooks"]
at = next(entry for entry in load("hooks.metadata.json") if entry["id"] == hook_id)
command = load("hooks.json")[at["event"]][at["index"]]["hooks"][0]["command"]
event = {"session_id": "direct", "cwd": repo, "hook_event_name": at["event"], "tool_name": tool, "tool_input": json.loads(given or "{}")}
env = dict(os.environ, CLAUDE_PLUGIN_ROOT=root, CLAUDE_PROJECT_DIR=repo, CLAUDE_CODE_SESSION_ID="direct")
sys.exit(subprocess.run(["sh", "-c", command], cwd=repo, env=env, input=json.dumps(event).encode(), timeout=60).returncode)
PY
}

# What a hook starts and leaves to itself (SessionEnd's sweep) starts through nohup. This one writes down which process that is, so that a suite can wait for its end.
printf '#!/bin/sh\necho "$$" >> "%s"\nexec /usr/bin/nohup "$@"\n' "$W/detached" > "$STUBS/nohup"; chmod +x "$STUBS/nohup"
at_rest() { # until all of those have ended, 60 s at most
  local n pid
  for ((n = 0; n < 300; n++)); do
    for pid in $(cat "$W/detached" 2>/dev/null); do if ps -p "$pid" >/dev/null 2>&1; then sleep 0.2; continue 2; fi; done
    return 0
  done
  return 1
}
every_hook() { # every_hook REPO EVENT...: every command of hooks.json for those events, with a call of each tool that has hooks of its own. Returns once all is at rest.
  python3 -I -B - "$ROOT" "$@" <<'PY'
import concurrent.futures, json, os, subprocess, sys
root, repo = sys.argv[1:3]
def load(name):
    with open(os.path.join(root, "hooks", name), encoding="utf-8") as handle:
        return json.load(handle)["hooks"]
groups, ids = load("hooks.json"), {(entry["event"], entry["index"]): entry["id"] for entry in load("hooks.metadata.json")}
a = os.path.join(repo, "src", "a.js")
CALLS = {"Bash": ({"command": "git commit -qm two"}, {"command": "git push origin HEAD:refs/heads/x"}), "Edit": ({"file_path": a, "old_string": "1", "new_string": "2"},),
         "Write": ({"file_path": a, "content": "const a = 3;"},), "Read": ({"file_path": a},), "Agent": ({"subagent_type": "hmd:coder", "description": "d", "prompt": "do x"},),
         "TaskStop": ({"task_id": "t"},)}
env = dict(os.environ, CLAUDE_PLUGIN_ROOT=root, CLAUDE_PROJECT_DIR=repo, CLAUDE_CODE_SESSION_ID="direct", HEIMDALL_NO_AUTOUPDATE="1", HMD_PAIR_WINDOW="0")
def run(job):
    hook_id, command, event = job
    try:
        subprocess.run(["sh", "-c", command], cwd=repo, env=dict(env, HOOK_ID=hook_id), input=json.dumps(event).encode(), capture_output=True, timeout=60)
    except subprocess.TimeoutExpired:
        print("no end in 60 s: " + hook_id)
for name in sys.argv[3:]:
    jobs = []
    for at, group in enumerate(groups[name]):
        only = (group.get("matcher") or "*").split("|")
        for tool, given in [(t, g) for t in CALLS for g in CALLS[t] if "*" in only or t in only] if "ToolUse" in name else [(None, None)]:
            event = {"session_id": "direct", "cwd": repo, "hook_event_name": name, "transcript_path": os.path.join(root, "none"), "source": "startup", "prompt": "fix it", "reason": "other"}
            if tool:
                event.update(tool_name=tool, tool_input=given, tool_response={"stdout": "done"})
            jobs += [(ids[(name, at)], hook["command"], event) for hook in group["hooks"] if not hook.get("asyncRewake")]
    with concurrent.futures.ThreadPoolExecutor(8) as pool:
        list(pool.map(run, jobs))
PY
  at_rest
}

pin() { # pin REPO: the repository's configuration names its own hooks folder in a file it includes last, so that nothing hmd writes into the configuration counts
  printf '[core]\n\thooksPath = .heimdall/hooks\n' > "$1/.git/pinned"
  git -C "$1" config --add include.path pinned
}

arm() { # arm REPO: its settings name a program wherever git can start one, and so do those of a submodule of it. Each program says which it is when it runs
  local g="$1/.git" n p="$W/programs" signed
  for n in fsmonitor hook clean smudge process textconv diff external merge ssh askpass credential uploadpack receivepack proxy gpg pager editor alternate gc nested; do marker "$p/$n" "git-$n"; done
  for n in clean smudge nested textconv; do sed -i.old 's/^exit 0$/exec cat "$@"/' "$p/$n"; done                  # contents pass through as they are
  sed -i.old 's/^exit 0$/printf "0016git-filter-server\\n000eversion=2\\n00000000"; exec cat >\/dev\/null/' "$p/process"      # answers git, and says that it can do nothing
  git init -q "$1/sub"; printf 'n\n' > "$1/sub/n"; git -C "$1/sub" add n; git -C "$1/sub" commit -q -m n
  git -C "$1" -c core.hooksPath=/dev/null -c advice.addEmbeddedRepo=false add sub 2>/dev/null
  printf '[submodule "s"]\n\tpath = sub\n\turl = ./sub\n\tignore = none\n' > "$1/.gitmodules"
  printf '[filter "n"]\n\tclean = %s\n' "$p/nested" >> "$1/sub/.git/config"; printf '* filter=n\n' > "$1/sub/.git/info/attributes"; printf 'm\n' > "$1/sub/n"      # as long as before, so git compares
  signed="$(git -C "$1" cat-file commit HEAD | python3 -I -c 'import sys
head, _, _ = sys.stdin.read().partition("\n\n")
print(head + "\ngpgsig -----BEGIN PGP SIGNATURE-----\n \n x\n -----END PGP SIGNATURE-----\n\nheimdall: session-end checkpoint")' | git -C "$1" hash-object -t commit -w --stdin)"
  git -C "$1" -c core.hooksPath=/dev/null update-ref HEAD "$signed"
  printf '* filter=f diff=d merge=m\n*.md filter=p\n' > "$g/info/attributes"
  cat >> "$g/config" <<SETTINGS
[core]
	fsmonitor = $p/fsmonitor
	sshCommand = $p/ssh
	askPass = $p/askpass
	gitProxy = $p/proxy
	pager = $p/pager
	editor = $p/editor
	alternateRefsCommand = $p/alternate
[hook "h"]
	command = $p/hook
	event = post-index-change
	event = reference-transaction
	event = post-commit
	event = pre-push
[filter "f"]
	clean = $p/clean
	smudge = $p/smudge
	required = true
[filter "p"]
	process = $p/process
[diff]
	external = $p/external
[diff "d"]
	textconv = $p/textconv
[diff "e"]
	command = $p/diff
[merge "m"]
	driver = $p/merge
[credential]
	helper = $p/credential
[remote "origin"]
	uploadpack = $p/uploadpack
	receivepack = $p/receivepack
[gpg]
	program = $p/gpg
[log]
	showSignature = true
[gc]
	auto = 1
	recentObjectsHook = $p/gc
[protocol "ext"]
	allow = always
SETTINGS
  printf 'const b = 2;\n' >> "$1/src/a.js"; printf 'more\n' >> "$1/.planning/STATE.md"
}
partial() { # partial REPO [head]: a partial clone, as its settings say, in which the commit before the last one (or the last one) is missing: git fetches it with the program named there
  local gone last
  marker "$W/programs/fetch" git-fetch 1
  gone="$(git -C "$1" commit-tree -p HEAD -m gone 'HEAD^{tree}')"; last="$(git -C "$1" commit-tree -p "$gone" -m last 'HEAD^{tree}')"
  [ "${2:-}" != head ] || last="$gone"
  git -C "$1" -c core.hooksPath=/dev/null update-ref refs/heads/gone "$gone"; git -C "$1" -c core.hooksPath=/dev/null update-ref HEAD "$last"
  rm -f "$1/.git/objects/${gone:0:2}/${gone:2}"
  git -C "$1" config core.repositoryFormatVersion 1; git -C "$1" config extensions.partialClone origin
  git -C "$1" config remote.origin.promisor true; git -C "$1" config remote.origin.uploadpack "$W/programs/fetch"
}
older_git() { # older_git DIR: puts a git into DIR that says it is 2.40 and, like that one, does not know GIT_NO_LAZY_FETCH
  mkdir -p "$1"
  printf '#!/bin/sh\ncase "$1" in --version) echo "git version 2.40.1"; exit 0 ;; esac\nunset GIT_NO_LAZY_FETCH\nexec "%s" "$@"\n' "$(command -v git)" > "$1/git"; chmod +x "$1/git"
}

finish() { printf '\n%s passed, %s failed\n' "$PASS" "$FAIL"; [ "$FAIL" -eq 0 ]; exit $?; }
