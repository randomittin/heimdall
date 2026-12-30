#!/usr/bin/env bash
# local-lean-prompt.test.sh — what a local session tells its model: `full` (what a cloud session gets) or `lean`, by HMD_LOCAL_PROMPT or local.json.
# budget: 45 — seven real bin/heimdall launches, each local one with its own gateway.
#
# Proves: a cloud launch is the same with and without the setting (arguments, prompt, environment); without it a local session still gets the cloud's
# prompt; lean changes the agent, the prompt and three session settings and nothing else, so the plugin with its hooks, the routing and the answers of
# the guards stay; what the lean prompt says, what it carries over and how large it can get; a wrong value starts nothing; asking the strong model;
# the room a model needs before a session can move to it; the edge-case habit and its second look, which comes once and leaves the repository alone.
#
# Hermetic: scratch HOME and HEIMDALL_HOME, a scripted model server on loopback, a `claude` that only records how it was started. No model, no network.
# LEAN_TREE=DIR runs the same checks on another copy of hmd: that is how they were seen to fail on broken ones.
set -uo pipefail

SELF="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REPO="$(cd "${LEAN_TREE:-$SELF}" && pwd)"
BIN="$REPO/bin"
# shellcheck source=lib/net-default-guard.sh
. "$SELF/test/lib/net-default-guard.sh"

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf '  PASS %s\n' "$1"; }
bad() { FAIL=$((FAIL+1)); printf '  FAIL %s\n' "$1"; [ -n "${2:-}" ] && printf '       %s\n' "$2"; }
expect() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "expected [$3] got [$2]"; fi; }
has() { case "$2" in *"$3"*) ok "$1" ;; *) bad "$1" "no [$3] in: ${2:0:400}" ;; esac; }

WORK="$(mktemp -d "${TMPDIR:-/tmp}/hmd-lean-prompt.XXXXXX")"
WORK="$(cd "$WORK" && pwd -P)"
SERVER=""
cleanup() { [ -n "$SERVER" ] && kill "$SERVER" 2>/dev/null && wait "$SERVER" 2>/dev/null; rm -rf "$WORK"; }
trap cleanup EXIT

export HOME="$WORK/home" HEIMDALL_HOME="$WORK/hmd-home"
export HEIMDALL_NO_TEAM_AUTOSHARE=1 HEIMDALL_NO_INTRO=1 HEIMDALL_NO_UPDATE_CHECK=1 HMD_SUPERVISE=0 HMD_AUTO_RESTART=off HMD_HEADROOM_DISABLE=1
unset ANTHROPIC_BASE_URL ANTHROPIC_AUTH_TOKEN ANTHROPIC_API_KEY ANTHROPIC_CUSTOM_HEADERS CLAUDE_CODE_OAUTH_TOKEN 2>/dev/null || true
unset HMD_LOCAL_SESSION_URL HMD_LOCAL_PROMPT HMD_LOCAL_STRATEGY_FILE HMD_BACKEND HMD_EXEC_BACKEND HMD_JUDGMENT HMD_AGENT_TYPE HMD_CLAUDE_BIN 2>/dev/null || true
unset HMD_SKIP_CREDS HMD_LAUNCHER_PID HMD_RESUME_SESSION_ID HMD_RESTART_COUNT HMD_RESTARTED_FROM HMD_RELAUNCHED HEIMDALL_WRAP_LAUNCHED CLAUDECODE 2>/dev/null || true
export TMPDIR="$WORK/tmp"  # so that what a session leaves behind is this test's own
mkdir -p "$HOME" "$HEIMDALL_HOME" "$WORK/stubbin" "$WORK/repo" "$TMPDIR"
git -C "$WORK/repo" init -q
echo "a project" > "$WORK/repo/README"
git -C "$WORK/repo" add README
git -C "$WORK/repo" -c user.name=t -c user.email=t@example.invalid commit -q -m start

cat > "$WORK/stubbin/claude" <<'PY'
#!/usr/bin/env python3
"""claude, for this test: records how it was started and, with GUARDS set, what hmd's guards answer in its environment."""
import json
import os
import subprocess
import sys

argv = sys.argv[1:]
if "--agent" not in argv:
    print("2.1.358 (stub)")
    sys.exit(0)


def text_at(flag):
    if flag not in argv:
        return None
    with open(argv[argv.index(flag) + 1]) as stream:
        return stream.read()


settings = json.loads(text_at("--settings") or "{}")
guards = {}
for name, guard, tool, given in (
        ("the way to the cloud", "heimdall-precheck-bash", "Bash", {"command": "env -u ANTHROPIC_BASE_URL -u ANTHROPIC_AUTH_TOKEN claude -p x"}),
        ("a secret", "secret-read-guard", "Read", {"file_path": os.path.join(os.getcwd(), ".env")}),
        ("a kill without a pid", "heimdall-precheck-bash", "Bash", {"command": "kill $NO_SUCH_PID"}),
        ("a local judge", "heimdall-precheck-agent", "Agent", {"subagent_type": "hmd:reviewer", "prompt": "review the diff"}),
        ("a listing", "heimdall-precheck-bash", "Bash", {"command": "ls"})) if os.environ.get("GUARDS") else ():
    call = json.dumps({"tool_name": tool, "cwd": os.getcwd(), "tool_input": given})
    guards[name] = subprocess.run([os.path.join(argv[argv.index("--plugin-dir") + 1], "bin", guard)], input=call.encode(),
                                  env=dict(os.environ, **settings.get("env", {})), stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode
with open(os.environ["DUMP"], "w") as out:
    json.dump({"argv": argv, "env": dict(os.environ), "prompt": text_at("--append-system-prompt-file"), "settings": settings, "guards": guards}, out)
print('{"type":"result","result":"stub-ok","usage":{"input_tokens":1,"output_tokens":1}}')
PY
chmod +x "$WORK/stubbin/claude"
export PATH="$WORK/stubbin:$PATH"

python3 -I "$SELF/evals/local-coding/fake_model.py" --port-file "$WORK/port" --record "$WORK/requests.jsonl" & SERVER=$!
for _ in $(seq 1 100); do [ -s "$WORK/port" ] && break; sleep 0.05; done
URL="http://127.0.0.1:$(cat "$WORK/port")"
config() { jq -n --arg url "$URL" "{base_url: \$url} + ${1:-{\}}" > "$HEIMDALL_HOME/local.json"; }

# launch NAME [VAR=value ...] -- ARGS   bin/heimdall ARGS in the project: NAME.json is how claude was started, NAME.out what was printed
launch() { started "$BIN/heimdall" "$@"; }
# run NAME [VAR=value ...] -- ARGS      the same for bin/heimdall-local run -- ARGS
run() { started "$BIN/heimdall-local" "$@"; }
started() {
  local program="$1" name="$2" vars=(); shift 2
  while [ "$1" != -- ]; do vars+=("$1"); shift; done
  [ "$program" = "$BIN/heimdall" ] && shift || set -- run "$@"
  (cd "$WORK/repo" && env DUMP="$WORK/$name.json" ${vars[@]+"${vars[@]}"} "$program" "$@") > "$WORK/$name.out" 2>&1 </dev/null
}

config '{}'
launch cloud -- via claude-code --no-goal "do the task"
launch full GUARDS=1 -- via local --no-goal "do the task"
launch lean GUARDS=1 HMD_LOCAL_PROMPT=lean -- via local --no-goal "do the task"
config '{prompt: "lean", consult: true}'
launch cloud-set HMD_LOCAL_PROMPT=lean -- via claude-code --no-goal "do the task"
launch back HMD_LOCAL_PROMPT=full -- via local --no-goal "do the task"
mkdir -p "$WORK/repo/.planning"
printf '{"commands": {"test": "make check-everything"}}\n' > "$WORK/repo/.planning/settings.json"
{ printf '# Checkpoint\n\n## TL;DR\nThe parser is half done.\n\n## Resume Instructions\nFinish parse_line first.\n\n## Log\n'
  for n in $(seq 1 4000); do echo "- entry $n of a long log that nobody needs to read again"; done; } > "$WORK/repo/.planning/CHECKPOINT.md"
launch carried -- via local --no-goal "do the task"
launch interactive -- -b local
rm -rf "$WORK/repo/.planning"
printf 'CONTINUING: the tests of the last session failed in test_parse.\n' > "$WORK/resume.md"
run resumed -- claude --agent heimdall --resume 11111111-2222-3333-4444-555555555555 --append-system-prompt-file "$WORK/resume.md"
run bare -- claude --agent hmd:heimdall -p x -- --agent heimdall
run coder -- claude --agent hmd:coder -p x
config '{prompt: "lean", check: "text"}'; run habit -- claude --agent heimdall -p x
config '{prompt: "lean", check: "stop"}'; run look -- claude --agent heimdall -p x

cat > "$WORK/check.py" <<'PY'
import json
import os
import sys

work, plugin = sys.argv[1:]


def load(name):
    try:
        with open(os.path.join(work, name + ".json")) as stream:
            return json.load(stream)
    except OSError:
        with open(os.path.join(work, name + ".out")) as stream:
            print("bad\tclaude was started: %s\t%s" % (name, stream.read()[-300:].replace("\n", " ")))
        sys.exit(0)


def check(name, good, detail=""):
    print("%s\t%s\t%s" % ("ok" if good else "bad", name, str(detail)[:600].replace("\n", " ").replace("\t", " ")))


def same(name, got, wanted):
    check(name, got == wanted, "expected %r got %r" % (wanted, got))


def shape(started):
    """The arguments, with the two files that are new every time named by what they are."""
    argv = list(started["argv"])
    for flag in ("--append-system-prompt-file", "--settings"):
        if flag in argv:
            argv[argv.index(flag) + 1] = flag[2:]
    return argv


def differing(one, other):
    return sorted(name for name in set(one) | set(other) if one.get(name) != other.get(name))


cloud, cloud_set, full, back, lean, carried, interactive, resumed, bare, coder, habit, looked = map(load, (
    "cloud", "cloud-set", "full", "back", "lean", "carried", "interactive", "resumed", "bare", "coder", "habit", "look"))
ours = {"DUMP", "GUARDS", "HMD_LOCAL_PROMPT"}  # set by this test, not by hmd

# -- the cloud ---------------------------------------------------------------------------------------------------------------------------
same("cloud: the arguments are the same with lean set", shape(cloud_set), shape(cloud))
same("cloud: the prompt is the same, byte for byte", cloud_set["prompt"], cloud["prompt"])
same("cloud: the environment is the same", sorted(set(differing(cloud["env"], cloud_set["env"])) - ours), [])
check("cloud: and it is the orchestrator's prompt", "DELEGATION-FIRST" in cloud["prompt"] and "heimdall" in cloud["argv"], cloud["argv"])

# -- a local session without the setting -------------------------------------------------------------------------------------------------
same("full is the default: the cloud's arguments, then the session's settings", shape(full), shape(cloud) + ["--settings", "settings"])
same("full: the cloud's prompt, byte for byte", full["prompt"], cloud["prompt"])
same("full: the settings hold the environment only", sorted(full["settings"]), ["env"])
same("HMD_LOCAL_PROMPT=full wins over lean in local.json", (shape(back), back["prompt"], sorted(back["settings"])),
     (shape(full), full["prompt"], ["env"]))

# -- what lean changes, and nothing else -------------------------------------------------------------------------------------------------
given = lean["argv"][lean["argv"].index("--agents") + 1] if "--agents" in lean["argv"] else "{}"
wanted = shape(full)
wanted[wanted.index("--agent") + 1] = "hmd-local"
wanted[-2:-2] = ["--agents", given, "--strict-mcp-config", "--system-prompt-snapshot", "off"]
same("lean: full's arguments with another agent and prompt, no MCP servers, no recorded prompt", shape(lean), wanted)
check("lean: the plugin with its hooks is still loaded", plugin in lean["argv"] and lean["argv"][lean["argv"].index(plugin) - 1] == "--plugin-dir", lean["argv"])
agents = json.loads(given)
same("lean: one agent, with these tools: no subagents, no skills", {name: about["tools"] for name, about in agents.items()},
     {"hmd-local": ["Read", "Edit", "Write", "Bash", "Grep", "Glob"]})
same("lean: three session settings", {name: value for name, value in lean["settings"].items() if name != "env"},
     {"enabledPlugins": {"superpowers@claude-plugins-official": False}, "attribution": {"commit": "", "pr": ""}})
own = {"ANTHROPIC_BASE_URL", "ANTHROPIC_AUTH_TOKEN", "HMD_LOCAL_SESSION_URL", "HMD_LOCAL_SESSION_SETTINGS"}  # a new port, token and directory each time
same("lean: the settings' environment is full's", sorted(set(differing(full["settings"]["env"], lean["settings"]["env"])) - own), [])
same("lean: the environment is full's", sorted(set(differing(full["env"], lean["env"])) - own - ours), [])
check("lean: model calls go to the gateway on this machine", lean["settings"]["env"]["ANTHROPIC_BASE_URL"].startswith("http://127.0.0.1:")
      and lean["env"]["ANTHROPIC_BASE_URL"] == lean["settings"]["env"]["ANTHROPIC_BASE_URL"], lean["settings"]["env"])
refused = {"the way to the cloud": 2, "a secret": 2, "a kill without a pid": 2, "a local judge": 2, "a listing": 0}
same("guards in a full session", full["guards"], refused)
same("guards in a lean session answer the same", lean["guards"], refused)

# -- what the lean prompt says -----------------------------------------------------------------------------------------------------------
prompt = lean["prompt"]
for about, phrase in (
        ("read before editing", "read it: every file before you change it, and the tests and callers of what you change"),
        ("reproduce a bug first", "A bug: reproduce it before you change anything"),
        ("small diffs", "Make the smallest change that does the whole task"),
        ("run the related tests", "After your last edit run the tests that cover the change and read the result"),
        ("never weaken a test", "Never weaken, skip or delete a test to make it pass"),
        ("no stubs", "Write real, complete code: no stubs, placeholders, TODOs, empty bodies or fake data"),
        ("CLAUDE.md wins", "What the user and CLAUDE.md say wins over this text"),
        ("CLAUDE.md is read for conventions", "check CLAUDE.md for names, layout, commands and commit format"),
        ("commit without asking", "commit without asking, unless `.heimdall-no-autocommit` exists in the project root"),
        ("how to commit", '`git add` the files you changed by name (never `-A`), then one `git commit --no-verify -m "<type>: <what and why>"`'),
        ("a refusal is not worked around", "If a hook or guard refuses a call, do what it says or report it. Never work around it."),
        ("no push, publish or secret", "Never push, merge, publish, deploy or print a secret unless the user told you to"),
        ("no claim of a review", "say what you ran and what it printed, not that it was reviewed or verified"),
        ("short answers", "Terse: what changed, the test result, the commit hash"),
        ("where to write", "\n%s\nWrite files only there" % os.path.join(work, "repo"))):
    check("lean says: " + about, phrase in prompt, prompt[:200])
for word in ("DELEGATION-FIRST", "subagent", "Spawn", "opus", "sonnet", "haiku", "Skill(", "discover-skills", "hmd:reviewer", "/goal", "plugins install"):
    check("lean does not say: " + word, word not in prompt + given)

# -- what it carries over, and its size --------------------------------------------------------------------------------------------------
for about, phrase in (("project settings", "make check-everything"), ("checkpoint", "The parser is half done."),
                      ("resume instructions", "Finish parse_line first.")):
    check("lean carries over: " + about, phrase in carried["prompt"], carried["prompt"][-400:])
check("lean from local.json drops the rest of the preamble", "DELEGATION-FIRST" not in carried["prompt"], carried["prompt"][:200])
# the tools, the hooks' text and the rest of the first request are 3,767 tokens, measured; four characters a token are fewer than any measured text here has
check("lean: under 1,500 tokens of its own", len(prompt + given) < 6000, len(prompt + given))
check("lean: under 5,000 with the longest checkpoint, so the first request stays under 12,000", len(carried["prompt"] + given) < 20000,
      len(carried["prompt"] + given))
check("lean: asking the strong model is offered only when consult is on", "A stronger model" not in prompt and "A stronger model" in carried["prompt"])
command = os.path.join(plugin, "bin", "heimdall-local")
check("lean: with a command that exists", "`%s ask --strong " % command in carried["prompt"] and os.access(command, os.X_OK), command)

# -- the edge-case habit ------------------------------------------------------------------------------------------------------------------
check("no edge-case habit unless it is switched on", "# Edge cases" not in prompt and "hooks" not in lean["settings"], sorted(lean["settings"]))
check('check "text": the prompt asks for the list and for one comparison', "# Edge cases\nBefore the first edit write a short list" in habit["prompt"]
      and "read `git diff` once against that list and add a test for every case that has none" in habit["prompt"], habit["prompt"][-900:])
same('check "text": and nothing enforces it', sorted(habit["settings"]), ["attribution", "enabledPlugins", "env"])
same('check "stop": the same prompt', looked["prompt"], habit["prompt"])
hooks = looked["settings"].get("hooks", {})
same('check "stop": with one hook of this hmd, at Stop', (sorted(looked["settings"]), {event: [[os.path.realpath(os.path.join(plugin, "bin", "lib", "hmd_local_check.py"))
     in hook["command"] for hook in group["hooks"]] for group in groups] for event, groups in hooks.items()}), (["attribution", "enabledPlugins", "env", "hooks"], {"Stop": [[True]]}))

# -- the other ways a session starts -----------------------------------------------------------------------------------------------------
check("interactive: lean too, without a task", "hmd-local" in interactive["argv"] and "-p" not in interactive["argv"], interactive["argv"])
check("resumed: the conversation goes on with the lean prompt", resumed["argv"][:4] == ["--agent", "hmd-local", "--resume", "11111111-2222-3333-4444-555555555555"]
      and resumed["argv"][-3] == "off", resumed["argv"])
check("resumed: what the launcher hands over is all there", "the tests of the last session failed in test_parse." in resumed["prompt"], resumed["prompt"][-200:])
same("without a preamble the prompt is added, and what follows -- is left alone", shape(bare)[-7:],
     ["--append-system-prompt-file", "append-system-prompt-file", "--settings", "settings", "--", "--agent", "heimdall"])
check("and it is the lean prompt", "Make the smallest change" in (bare["prompt"] or ""), bare["prompt"])
same("another agent's session is left alone", (shape(coder), sorted(coder["settings"])), (["--agent", "hmd:coder", "-p", "x", "--settings", "settings"], ["env"]))
PY

echo "── launches ──"
python3 -I "$WORK/check.py" "$WORK" "$REPO" > "$WORK/checks" 2> "$WORK/checks.err"
while IFS="$(printf '\t')" read -r verdict name detail; do
  case "$verdict" in ok) ok "$name" ;; *) bad "$name" "$detail" ;; esac
done < "$WORK/checks"
[ ! -s "$WORK/checks.err" ] && [ -s "$WORK/checks" ] || bad "the checks ran to the end" "$(tail -3 "$WORK/checks.err")"
expect "nothing of a session is left in the temporary directory" "$(find "$TMPDIR" -maxdepth 1 -name 'hmd-local-*' | wc -l | tr -d ' ')" "0"

echo "── the setting ──"
run wrong HMD_LOCAL_PROMPT=tiny -- claude --agent heimdall -p x
expect "a wrong HMD_LOCAL_PROMPT starts nothing" "$?/$([ -e "$WORK/wrong.json" ] && echo started || echo not)" "2/not"
has "and names what it can be" "$(cat "$WORK/wrong.out")" "HMD_LOCAL_PROMPT must be one of full, lean"
for wrong in '{prompt: "tiny"}' '{consult: "yes"}' '{check: "yes"}'; do
  config "$wrong"; run wrong -- claude --agent heimdall -p x
  expect "a wrong value in local.json starts nothing: $wrong" "$?/$([ -e "$WORK/wrong.json" ] && echo started || echo not)" "2/not"
done
config '{prompt: "lean"}'
has "status shows it" "$("$BIN/heimdall-local" status 2>&1)" "prompt    lean"

echo "── asking the strong model ──"
config '{strategy: "fast"}'
echo fast > "$WORK/strategy"
asked() { : > "$WORK/requests.jsonl"; HMD_LOCAL_STRATEGY_FILE="$WORK/strategy" "$BIN/heimdall-local" ask "$@" >/dev/null 2>"$WORK/ask.err" </dev/null
  jq -r 'select(.path == "/v1/messages") | "\(.model) \(.body.extra_params.chat_template_kwargs.reasoning_effort // "-") \(.body.messages[0].content)"' "$WORK/requests.jsonl"; }
expect "ask --strong: the strong model alone, at high effort, whatever the session's strategy" "$(asked --strong "why does it fail")" "muse high why does it fail"
expect "ask: the strategy as before" "$(asked "why does it fail")" "qwen - why does it fail"

echo "── the second look ──"
cat > "$WORK/look.py" <<'PY'
import json
import os
import subprocess
import sys

library, work = sys.argv[1:]
sys.path.insert(0, library)
import hmd_local_check

repo, session = os.path.join(work, "looked-at"), os.path.join(work, "session")


def same(name, got, wanted):
    print("%s\t%s\t%s" % ("ok" if got == wanted else "bad", name, ("expected %r got %r" % (wanted, got))[:600].replace("\n", " ").replace("\t", " ")))


def git(*words):
    command = ["git", "-c", "user.name=t", "-c", "user.email=t@example.invalid"] + list(words)
    return subprocess.run(command, cwd=repo, check=True, stdout=subprocess.PIPE).stdout.decode()


def put(path, text):
    with open(os.path.join(repo, path), "w") as stream:
        stream.write(text)


def repository():
    """What a second look has to leave alone: the index and the number of objects."""
    return git("status", "--porcelain"), git("ls-files", "-s"), sum(len(files) for _, _, files in os.walk(os.path.join(repo, ".git", "objects")))


def stops(agent="hmd-local"):
    """What the session is told when it stops; None lets it end."""
    given = json.dumps({"hook_event_name": "Stop", "agent_type": agent}).encode()
    done = subprocess.run(hook["command"], shell=True, cwd=repo, input=given, stdout=subprocess.PIPE)
    return "exit %d" % done.returncode if done.returncode else json.loads(done.stdout.decode())["reason"] if done.stdout else None


os.makedirs(os.path.join(repo, ".planning"))
os.makedirs(session)
git("init", "-q")
put("a.py", "one = 1\n")
put(".planning/journal.md", "start\n")
git("add", "-A")
git("commit", "-q", "-m", "start")
put("notes.txt", "the user's own, in no commit\n")
os.chdir(repo)
hook = hmd_local_check.begin(session, "hmd-local")
same("nothing changed: the session ends", stops(), None)
put(".planning/journal.md", "start\nmore\n")
same("only hmd's own files changed: it ends", stops(), None)
put("a.py", "one = 2\n")
put("b.py", "two = 2\n")
git("add", "b.py")
git("commit", "-q", "-m", "two")
same("a helper's claude with the same settings is not asked", stops(agent=None), None)
before = repository()
told = stops() or ""
same("files changed: it goes on, with the whole change, committed or not, and nothing else",
     [part in told for part in ("One second look before you finish", "+one = 2", "+two = 2", "journal", "the user's own")], [True, True, True, False, False])
same("the repository, its index and its objects are as they were", repository(), before)
same("it is asked once: the next stops end it", (stops(), stops()), (None, None))
put("c.py", "three = 3\n")
told = stops() or ""
same("the next request that changes files: asked again, about that change only", ["+three = 3" in told, "+two = 2" in told], [True, False])
put("c.py", "three = 4\n")
same("what the second look changed is not asked about", (stops(), stops()), (None, None))
put("long.py", "".join("line_%05d = 1\n" % n for n in range(4000)))
told, path = stops() or "", os.path.join(session, "change.diff")
with open(path) as stream:
    whole = stream.read().splitlines()
at = int((told.partition(path + " from line ")[2] or "1").split(")")[0])
same("a long change is cut, with the place where it goes on", (len(told) < 14000, whole[at - 2] in told, whole[at - 1] in told, whole[-1]),
     (True, True, False, "+line_03999 = 1"))
with open(os.path.join(session, "check.json"), "w") as stream:
    stream.write("{")
same("when it cannot tell, the session ends", stops(), None)
os.chdir(work)
same("outside a repository there is no hook", hmd_local_check.begin(os.path.join(work, "none"), "hmd-local"), None)
PY
python3 -I "$WORK/look.py" "$BIN/lib" "$WORK" > "$WORK/looks" 2> "$WORK/looks.err"
while IFS="$(printf '\t')" read -r verdict name detail; do
  case "$verdict" in ok) ok "$name" ;; *) bad "$name" "$detail" ;; esac
done < "$WORK/looks"
expect "all of it was checked" "$(tail -1 "$WORK/looks" | cut -f2)" "outside a repository there is no hook"

echo "── moving a session to a local model ──"
while IFS="$(printf '\t')" read -r name got wanted; do expect "$name" "$got" "$wanted"; done < <(python3 -I - "$BIN/lib" <<'PY'
import sys
sys.path.insert(0, sys.argv[1])
import hmd_session_switch as switch
full, lean = switch._local_room({"prompt": "full"}), switch._local_room({"prompt": "lean"})
for name, got, wanted in (
        ("full: a context of 65536 is too small, as before", switch.size_reason(65536, 5000, full), "context-too-small"),
        ("the room is full's when nothing is said", switch.size_reason(65536, 5000), "context-too-small"),
        ("lean: it is enough", switch.size_reason(65536, 5000, lean), None),
        ("lean: 32768 is still too small", switch.size_reason(32768, 0, lean), "context-too-small"),
        ("lean: a longer conversation than fits is refused", switch.size_reason(65536, 40000, lean), "session-too-large")):
    print("%s\t%s\t%s" % (name, got, wanted))
PY
)

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
