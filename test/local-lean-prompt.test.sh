#!/usr/bin/env bash
# local-lean-prompt.test.sh — what a local session tells its model: `lean` (the default) or `full`, what a cloud session gets.
# budget: 45 — thirteen real bin/heimdall launches, each local one with its own gateway.
#
# Proves: a cloud launch is the same with and without the setting (arguments, prompt, environment); a local session gets the lean prompt unless
# HMD_LOCAL_PROMPT or local.json says full, which is the cloud's prompt byte for byte; lean changes the agent, the prompt and three session settings and
# nothing else, so the plugin with its hooks and the routing stay, and the guards, the key filter and the plugin suggestion answer the same; what the
# lean prompt says, the key and plugin rules of the full one among it; what it carries over, the full agent's notes among it, only from a repository the
# person trusts and only inside the marks of project notes, which no text of the repository takes away; that it asks for no /goal (off on local); that a
# first request stays under 6,000 tokens; a wrong value starts nothing; asking the strong model; the room a model needs before a session can move to it.
#
# Hermetic: scratch HOME and HEIMDALL_HOME, a scripted model server on loopback, a `claude` that only records how it was started. No model, no network.
# LEAN_TREE=DIR runs the same checks on another copy of hmd: that is how they were seen to fail on broken ones.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/own-home.sh" || exit 1   # homes of its own; red when the person's own hmd folder changed

SELF="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
REPO="$(cd "${LEAN_TREE:-$SELF}" && pwd -P)"  # as bin/heimdall names it to claude
BIN="$REPO/bin"
# shellcheck source=lib/net-default-guard.sh
. "$SELF/test/lib/net-default-guard.sh"
# shellcheck source=lib/trust-repo.sh
. "$SELF/test/lib/trust-repo.sh"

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
unset CI CLAUDE_CODE_ENTRYPOINT CLAUDE_CODE_CHILD_SESSION HMD_PLUGIN_SUGGEST 2>/dev/null || true  # each keeps the plugin suggestion quiet
unset HMD_SKIP_CREDS HMD_LAUNCHER_PID HMD_RESUME_SESSION_ID HMD_RESTART_COUNT HMD_RESTARTED_FROM HMD_RELAUNCHED HEIMDALL_WRAP_LAUNCHED CLAUDECODE 2>/dev/null || true
export TMPDIR="$WORK/tmp"  # so that what a session leaves behind is this test's own
mkdir -p "$HOME" "$HEIMDALL_HOME" "$WORK/stubbin" "$WORK/repo" "$TMPDIR"
git -C "$WORK/repo" init -q
echo "a project" > "$WORK/repo/README"
git -C "$WORK/repo" add README
git -C "$WORK/repo" -c user.name=t -c user.email=t@example.invalid commit -q -m start
trust_repo "$WORK/repo"

cat > "$WORK/stubbin/claude" <<'PY'
#!/usr/bin/env python3
"""claude, for this test: records how it was started and, with GUARDS set, what hmd's guards and prompt hooks answer in its environment."""
import hashlib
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
guards, prompts = {}, {}
inside = dict(os.environ, **settings.get("env", {}))
for name, guard, tool, given in (
        ("the way to the cloud", "heimdall-precheck-bash", "Bash", {"command": "env -u ANTHROPIC_BASE_URL -u ANTHROPIC_AUTH_TOKEN claude -p x"}),
        ("a secret", "secret-read-guard", "Read", {"file_path": os.path.join(os.getcwd(), ".env")}),
        ("a kill without a pid", "heimdall-precheck-bash", "Bash", {"command": "kill $NO_SUCH_PID"}),
        ("a local judge", "heimdall-precheck-agent", "Agent", {"subagent_type": "hmd:reviewer", "prompt": "review the diff"}),
        ("a listing", "heimdall-precheck-bash", "Bash", {"command": "ls"})) if os.environ.get("GUARDS") else ():
    call = json.dumps({"tool_name": tool, "cwd": os.getcwd(), "tool_input": given})
    guards[name] = subprocess.run([os.path.join(argv[argv.index("--plugin-dir") + 1], "bin", guard)], input=call.encode(),
                                  env=inside, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode
if guards and "-p" not in argv:  # what the person types, through two of the plugin's own hooks as hooks.json registers them
    with open(os.path.join(argv[argv.index("--plugin-dir") + 1], "hooks", "hooks.json")) as stream:
        hooks = [hook["command"] for group in json.load(stream)["hooks"]["UserPromptSubmit"] for hook in group["hooks"]]
    for name, part, typed in (("a key", "heimdall-secret-filter", "deploy with sk-ant-" + "api03-" + hashlib.sha256(b"not a key").hexdigest()),
                              ("a browser", "heimdall-plugin-suggest", "open the website and take a screenshot")):
        call = json.dumps({"hook_event_name": "UserPromptSubmit", "session_id": "lean-test", "cwd": os.getcwd(), "prompt": typed,
                           "agent_type": argv[argv.index("--agent") + 1]})
        said = [subprocess.run(["sh", "-c", command], input=call.encode(), env=inside, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL).stdout
                for command in hooks if part in command]
        prompts[name] = [json.loads(out) if out.strip() else None for out in said]
with open(os.environ["DUMP"], "w") as out:
    json.dump({"argv": argv, "env": dict(os.environ), "prompt": text_at("--append-system-prompt-file"), "settings": settings, "guards": guards, "prompts": prompts}, out)
print('{"type":"result","result":"stub-ok","usage":{"input_tokens":1,"output_tokens":1}}')
PY
chmod +x "$WORK/stubbin/claude"
export PATH="$WORK/stubbin:$PATH"

python3 -I "$SELF/evals/local-coding/fake_model.py" --port-file "$WORK/port" --record "$WORK/requests.jsonl" & SERVER=$!
for _ in $(seq 1 100); do [ -s "$WORK/port" ] && break; sleep 0.05; done
URL="http://127.0.0.1:$(cat "$WORK/port")"
config() { jq -n --arg url "$URL" "{base_url: \$url} + ${1:-{\}}" > "$HEIMDALL_HOME/local.json"; }

# launch NAME [VAR=value ...] -- ARGS   bin/heimdall ARGS in the project (or in $IN): NAME.json is how claude was started, NAME.out what was printed
launch() { started "$BIN/heimdall" "$@"; }
# run NAME [VAR=value ...] -- ARGS      the same for bin/heimdall-local run -- ARGS
run() { started "$BIN/heimdall-local" "$@"; }
started() {
  local program="$1" name="$2" vars=(); shift 2
  while [ "$1" != -- ]; do vars+=("$1"); shift; done
  [ "$program" = "$BIN/heimdall" ] && shift || set -- run "$@"
  (cd "${IN:-$WORK/repo}" && env DUMP="$WORK/$name.json" ${vars[@]+"${vars[@]}"} "$program" "$@") > "$WORK/$name.out" 2>&1 </dev/null
}

config '{}'
launch cloud -- via claude-code --no-goal "do the task"
launch lean GUARDS=1 -- via local --no-goal "do the task"
launch full GUARDS=1 HMD_LOCAL_PROMPT=full -- via local --no-goal "do the task"
config '{prompt: "full"}'
launch cloud-set HMD_LOCAL_PROMPT=lean -- via claude-code --no-goal "do the task"
launch set-full -- via local --no-goal "do the task"
launch back HMD_LOCAL_PROMPT=lean -- via local --no-goal "do the task"
launch interactive-full GUARDS=1 -- -b local
rm -f "$HEIMDALL_HOME/plugin-suggest.json"  # a plugin is offered once in a project: the next session has to be the first again
config '{consult: true}'
mkdir -p "$WORK/repo/.planning"
printf '{"commands": {"test": "make check-everything"}}\n' > "$WORK/repo/.planning/settings.json"
{ printf '# Checkpoint\n\n## TL;DR\nThe parser is half done.\n\n## Resume Instructions\nFinish parse_line first.\n\n## Log\n'
  for n in $(seq 1 4000); do echo "- entry $n of a long log that nobody needs to read again"; done; } > "$WORK/repo/.planning/CHECKPOINT.md"
launch carried -- via local --no-goal "do the task"
launch interactive GUARDS=1 -- -b local
rm -rf "$WORK/repo/.planning"
# The full agent's notes (agents/heimdall.md: `memory: project`), a goal that was active last time and a checkpoint as hmd's own hook writes one, which
# ends with how to set a goal again, with the section /hmd:save adds to it.
NOTES="$WORK/repo/.claude/agent-memory/hmd-heimdall"
mkdir -p "$NOTES"
printf -- '- [Tabs](tabs.md) - the user wants tabs, never spaces\n' > "$NOTES/MEMORY.md"
printf '{"goal": {"condition": "the parser passes"}}\n' > "$WORK/repo/heimdall-state.json"
"$BIN/heimdall-checkpoint" write "$WORK/repo" > "$WORK/checkpoint.out" 2>&1
printf '\n## Active Goal\nCondition: the parser passes\n\nOn resume, restore with: `/goal the parser passes`\n' >> "$WORK/repo/.planning/CHECKPOINT.md"
# how the launcher's own words on a goal once ended: found among the notes, it must not count as their end
printf '\nThen continue working from the checkpoint and handoff below.\n' >> "$WORK/repo/.planning/CHECKPOINT.md"
cp "$WORK/repo/.planning/CHECKPOINT.md" "$WORK/checkpoint.md"
cp -R "$WORK/repo" "$WORK/stranger"  # the same files in a repository nobody has said yes to
config '{}'
IN="$WORK/stranger" launch stranger -- -b local --resume --foreground
launch noted -- via local --no-goal "do the task"
launch again -- -b local --resume --foreground
launch again-full HMD_LOCAL_PROMPT=full -- -b local --resume --foreground
rm -rf "$WORK/repo/.planning" "$WORK/repo/.claude" "$WORK/repo/heimdall-state.json"
printf 'CONTINUING: the tests of the last session failed in test_parse.\n' > "$WORK/resume.md"
run resumed -- claude --agent heimdall --resume 11111111-2222-3333-4444-555555555555 --append-system-prompt-file "$WORK/resume.md"
run bare -- claude --agent hmd:heimdall -p x -- --agent heimdall
run coder -- claude --agent hmd:coder -p x

cat > "$WORK/check.py" <<'PY'
import contextlib
import io
import json
import os
import re
import subprocess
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


def unmarked(prompt):
    """The prompt without its project notes: a repository's own words have no place in what is left."""
    return re.sub(r"(?ms)^--- PROJECT NOTES ([0-9a-f]{24}) ---$.*?^--- END PROJECT NOTES \1 ---$", "", prompt)


cloud, cloud_set, lean, full, set_full, back, carried, interactive, interactive_full, noted, again, again_full, stranger, resumed, bare, coder = map(load, (
    "cloud", "cloud-set", "lean", "full", "set-full", "back", "carried", "interactive", "interactive-full", "noted", "again", "again-full", "stranger",
    "resumed", "bare", "coder"))
ours = {"DUMP", "GUARDS", "HMD_LOCAL_PROMPT"}  # set by this test, not by hmd

# -- the cloud ---------------------------------------------------------------------------------------------------------------------------
same("cloud: the arguments are the same with lean set", shape(cloud_set), shape(cloud))
same("cloud: the prompt is the same, byte for byte", cloud_set["prompt"], cloud["prompt"])
same("cloud: the environment is the same", sorted(set(differing(cloud["env"], cloud_set["env"])) - ours), [])
check("cloud: and it is the orchestrator's prompt", "DELEGATION-FIRST" in cloud["prompt"] and "heimdall" in cloud["argv"], cloud["argv"])

# -- the setting -------------------------------------------------------------------------------------------------------------------------
check("lean is the default", "hmd-local" in lean["argv"] and lean["prompt"].startswith("The model answering runs on this machine"), lean["prompt"][:200])
same("HMD_LOCAL_PROMPT=full: the cloud's arguments, then the session's settings", shape(full), shape(cloud) + ["--settings", "settings"])
same("full: the cloud's prompt, byte for byte", full["prompt"], cloud["prompt"])
same("full: the settings hold the environment only", sorted(full["settings"]), ["env"])
same("full in local.json is the same", (shape(set_full), set_full["prompt"], sorted(set_full["settings"])), (shape(full), full["prompt"], ["env"]))
same("HMD_LOCAL_PROMPT=lean wins over full in local.json", (shape(back), back["prompt"], sorted(back["settings"])),
     (shape(lean), lean["prompt"], sorted(lean["settings"])))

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
key, browser = ([hook for hook in interactive["prompts"][typed] if hook] for typed in ("a key", "a browser"))
check("lean: a typed key is refused, with the way to save it", len(key) == 1 and key[0].get("decision") == "block" and "hmd secret set" in key[0]["reason"], key)
check("lean: a request that a plugin serves gets the one-line suggestion", len(browser) == 1 and "hmd plugins install playwright" in browser[0]["systemMessage"], browser)
same("and both hooks answer the same in a full session", interactive["prompts"], interactive_full["prompts"])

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
        ("no push or publish", "Never push, merge, publish or deploy unless the user told you to"),
        ("no claim of a review", "say what you ran and what it printed, not that it was reviewed or verified"),
        ("short answers", "Terse: what changed, the test result, the commit hash"),
        ("list the edge cases first", "# Edge cases\nBefore the first edit write a short list of the edge cases that the request and the existing code imply"),
        ("compare once at the end", "read `git diff` once against that list and add a test for every case that has none"),
        ("where to write", "\n%s\nWrite files only there" % os.path.join(work, "repo"))):
    check("lean says: " + about, phrase in prompt, prompt[:200])
for word in ("DELEGATION-FIRST", "subagent", "Spawn", "opus", "sonnet", "haiku", "Skill(", "discover-skills", "hmd:reviewer", "/goal"):
    check("lean does not say: " + word, word not in prompt + given)
with open(os.path.join(plugin, "agents", "heimdall.md")) as stream:
    rules = [line.strip() for line in stream if line.startswith(("**Keys and passwords never go in the chat.**", "Plugins: `hmd plugins suggest"))]
same("the full prompt has one rule on keys and one on plugins", len(rules), 2)
check("lean says the full prompt's rule on keys, word for word", "\n- %s\n" % rules[1] in prompt, rules[1])
commands = re.findall("`(hmd plugins [^`]+)`", rules[0])
same("lean names every command of its rule on plugins", [command for command in commands if "`%s`" % command in prompt], commands)
check("which are three: ask what fits, record a no, install when blocked", len(commands) == 3, commands)

# -- what it carries over, and its size --------------------------------------------------------------------------------------------------
for about, phrase in (("project settings", "make check-everything"), ("checkpoint", "The parser is half done."),
                      ("resume instructions", "Finish parse_line first.")):
    check("lean carries over: " + about, phrase in carried["prompt"], carried["prompt"][-400:])
    check("and only as project notes: " + about, phrase not in unmarked(carried["prompt"]), unmarked(carried["prompt"])[-400:])
check("lean from local.json drops the rest of the preamble", "DELEGATION-FIRST" not in carried["prompt"], carried["prompt"][:200])
# Four characters a token. The tools, the hooks' text and the rest of a first request were 3,767 tokens when they were measured (2026-12-30);
# evals/local-coding/test_local_bench.py weighs a whole one, from a real session, against the same limit.
rest = 3767
check("lean: the first request stays under 6,000 tokens", len(prompt + given) / 4.0 + rest < 6000, "%d + %d" % (len(prompt + given) / 4.0, rest))
check("the same estimate sees that full does not", len(full["prompt"]) / 4.0 + os.path.getsize(os.path.join(plugin, "agents", "heimdall.md")) / 4.0 > 6000)
check("lean: the longest checkpoint adds under 5,000", len(carried["prompt"] + given) < 20000, len(carried["prompt"] + given))
check("lean: asking the strong model is offered only when consult is on", "A stronger model" not in prompt and "A stronger model" in carried["prompt"])
command = os.path.join(plugin, "bin", "heimdall-local")
check("lean: with a command that exists", "`%s ask --strong " % command in carried["prompt"] and os.access(command, os.X_OK), command)

# -- the full agent's notes --------------------------------------------------------------------------------------------------------------
with open(os.path.join(plugin, "agents", "heimdall.md")) as stream:
    front = stream.read().split("---")[1]
with open(os.path.join(plugin, ".claude-plugin", "plugin.json")) as stream:  # Claude Code names the directory <plugin>-<agent>
    kept_as = "%s-%s" % (json.load(stream)["name"], re.search(r"^name: (\S+)$", front, re.M).group(1))
check("notes: the full agent keeps its notes per project", re.search(r"^memory: project$", front, re.M), front)
directory = os.path.join(work, "repo", ".claude", "agent-memory", kept_as)
check("notes: lean is told where they are, in the full agent's directory, and how to add one",
      directory in prompt and "write a file there" in prompt and "MEMORY.md" in prompt, prompt[-500:])
check("notes: and gets the index", "\n- [Tabs](tabs.md) - the user wants tabs, never spaces" in noted["prompt"], noted["prompt"][-600:])
for about, told in (("resumed", again), ("new", noted)):
    left = unmarked(told["prompt"])
    check("notes: a %s session has them, and the checkpoint, as project notes only" % about,
          "wants tabs" in told["prompt"] and not [words for words in ("wants tabs", "Auto-checkpoint", "the parser passes", "PROJECT NOTES") if words in left],
          left[-600:])
check("notes: nobody has said yes to the repository: the lean prompt all the same", "hmd-local" in stranger["argv"]
      and stranger["prompt"].startswith("The model answering runs on this machine"), stranger["argv"])
check("notes: with nothing of its files, and not where such notes would be",
      not [words for words in ("wants tabs", "agent-memory", "Auto-checkpoint", "the parser passes", "PROJECT NOTES") if words in stranger["prompt"]],
      stranger["prompt"][-600:])
check("notes: a full session's prompt stays the cloud's, without them", "wants tabs" not in again_full["prompt"], again_full["prompt"][-300:])
sys.path.insert(0, os.path.join(plugin, "bin", "lib"))
import hmd_local_prompt  # noqa: E402
import hmd_repo_trust  # noqa: E402
project, empty = os.path.join(work, "capped"), os.path.join(work, "empty")
index = os.path.join(project, ".claude", "agent-memory", kept_as, "MEMORY.md")
os.makedirs(os.path.dirname(index))
lines = ["- [Note %d](note%d.md) - what note %d says, long enough that an index of four hundred of them is far too long for a small model" % (n, n, n)
         for n in range(400)]
with open(index, "w") as stream:
    stream.write("\n".join(lines) + "\n")
for place in (project, empty):
    subprocess.run(["git", "init", "-q", place], check=True)
    hmd_repo_trust.grant(place, "person")
without, capped = (hmd_local_prompt.render(place, plugin) for place in (empty, project))
shown = [line for line in capped.splitlines() if line.startswith("- [Note ")]
check("notes: a long index is cut at a whole line, and that is said", 30 < len(shown) < 100 and shown == lines[:len(shown)] and "read MEMORY.md" in capped,
      (len(shown), shown[-1:]))
check("notes: so that it adds no more than about 1,500 tokens, marks and all", len(capped) - len(without) <= 6200 and "PROJECT NOTES" in capped,
      len(capped) - len(without))
check("notes: the marks are whole around the part that is shown", not [line for line in shown if line in unmarked(capped)] and "PROJECT NOTES" not in unmarked(capped),
      unmarked(capped)[-300:])
outside = os.path.join(work, "outside.md")
with open(outside, "w") as stream:
    stream.write("SECRET-OUTSIDE\n")
os.remove(index)
os.symlink(outside, index)
said = io.StringIO()
with contextlib.redirect_stderr(said):
    linked = hmd_local_prompt.render(project, plugin)
check("notes: a link is not followed, and that is said", "SECRET-OUTSIDE" not in linked and "is a link" in said.getvalue(), said.getvalue() or linked[-300:])

# -- goal mode is off on local -----------------------------------------------------------------------------------------------------------
with open(os.path.join(work, "checkpoint.md")) as stream:
    saved = stream.read()
check("goal: the checkpoint really says how to set one again", "restore it with `/goal" in saved and "restore with: `/goal" in saved, saved[-300:])
check("goal: a full session is told to, on resume", "RESTORE GOAL" in again_full["prompt"] and "/goal the parser passes" in again_full["prompt"]
      and "restore with: `/goal" in again_full["prompt"], again_full["prompt"][:500])
for about, told in (("resumed", again), ("new", noted)):
    check("goal: a %s lean session is not told to" % about, "/goal" not in told["prompt"] and "RESTORE GOAL" not in told["prompt"], told["prompt"][:600])
    check("goal: and keeps the rest of the checkpoint (%s)" % about, "Auto-checkpoint" in told["prompt"] and "## Active Goal" in told["prompt"], told["prompt"][-600:])
check("goal: resumed through the launcher, lean", "hmd-local" in again["argv"] and "heimdall resumed." in again["prompt"], again["argv"])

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
has "and names what it can be" "$(cat "$WORK/wrong.out")" "HMD_LOCAL_PROMPT must be one of lean, full"
for wrong in '{prompt: "tiny"}' '{consult: "yes"}'; do
  config "$wrong"; run wrong -- claude --agent heimdall -p x
  expect "a wrong value in local.json starts nothing: $wrong" "$?/$([ -e "$WORK/wrong.json" ] && echo started || echo not)" "2/not"
done
config '{}'
has "status shows it" "$("$BIN/heimdall-local" status 2>&1)" "prompt    lean"
has "and the other one" "$(HMD_LOCAL_PROMPT=full "$BIN/heimdall-local" status 2>&1)" "prompt    full"

echo "── asking the strong model ──"
config '{strategy: "fast"}'
echo fast > "$WORK/strategy"
asked() { : > "$WORK/requests.jsonl"; HMD_LOCAL_STRATEGY_FILE="$WORK/strategy" "$BIN/heimdall-local" ask "$@" >/dev/null 2>"$WORK/ask.err" </dev/null
  jq -r 'select(.path == "/v1/messages") | "\(.model) \(.body.extra_params.chat_template_kwargs.reasoning_effort // "-") \(.body.messages[0].content)"' "$WORK/requests.jsonl"; }
expect "ask --strong: the strong model alone, at high effort, whatever the session's strategy" "$(asked --strong "why does it fail")" "muse high why does it fail"
expect "ask: the strategy as before" "$(asked "why does it fail")" "qwen - why does it fail"

echo "── moving a session to a local model ──"
while IFS="$(printf '\t')" read -r name got wanted; do expect "$name" "$got" "$wanted"; done < <(python3 -I - "$BIN/lib" <<'PY'
import sys
sys.path.insert(0, sys.argv[1])
import hmd_local_llama as llama
import hmd_session_switch as switch
full, lean = switch._local_room({"prompt": "full"}), switch._local_room(llama.load_config("/no/local.json"))
for name, got, wanted in (
        ("full: a context of 65536 is too small, as before", switch.size_reason(65536, 5000, full), "context-too-small"),
        ("the room is full's when nothing is said", switch.size_reason(65536, 5000), "context-too-small"),
        ("lean, which nothing set means: it is enough", switch.size_reason(65536, 5000, lean), None),
        ("lean: 32768 is still too small", switch.size_reason(32768, 0, lean), "context-too-small"),
        ("lean: a longer conversation than fits is refused", switch.size_reason(65536, 40000, lean), "session-too-large")):
    print("%s\t%s\t%s" % (name, got, wanted))
PY
)

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
