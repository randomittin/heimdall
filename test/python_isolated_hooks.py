"""Drive every hook command of hooks/hooks.json, and both status lines, with a hostile repository as current directory.

usage: python3 -I test/python_isolated_hooks.py PLUGIN ROOT_TMP [--serial] [--plain] [--pythonpath VALUE] [--only SUBSTRING] [--skip SUBSTRING] [--no-bytecode]

--plain leaves the stand-ins out: the same repository for timing hooks before and after a change (HMD_HOOK_TIMES=FILE).

Builds ROOT_TMP/repo (a git checkout whose top directory ships a stand-in for every stdlib module name, plus sitecustomize and
usercustomize) and ROOT_TMP/home. A stand-in appends the hook step and its own path to ROOT_TMP/ran.log when python imports it.
Prints one line per marker, then "hooks=N seconds=S". Exit 0 only when nothing was imported from the repository.
"""
import concurrent.futures
import json
import os
import pkgutil
import signal
import subprocess
import sys
import sysconfig
import time

args = sys.argv[1:]
serial, plain, no_bytecode = "--serial" in args, "--plain" in args, "--no-bytecode" in args
args = [a for a in args if a not in ("--serial", "--plain", "--no-bytecode")]
pythonpath = only = skip = None
for flag in ("--pythonpath", "--only", "--skip"):
    if flag in args:
        at = args.index(flag)
        value = args[at + 1]
        del args[at:at + 2]
        if flag == "--pythonpath":
            pythonpath = value
        elif flag == "--only":
            only = value
        else:
            skip = value
plugin, top = (os.path.realpath(a) for a in args)
repo, home, mark = (os.path.join(top, n) for n in ("repo", "home", "ran.log"))
heim = os.path.join(home, ".heimdall")
SID = "11111111-2222-3333-4444-555555555555"
LAUNCHER = str(os.getpid())

# Python loads these before any directory of the repository can be on sys.path, and a stand-in for one of them on PYTHONPATH
# stops python from starting at all, so they would hide a leak instead of showing it.
STARTUP = {"encodings", "codecs", "io", "abc", "site", "os", "stat", "posixpath", "genericpath", "_collections_abc", "_sitebuiltins"}
STAND_IN = """import sys as _s
_o = _s.modules.get("os")
with open(%r, "a") as _f:
    _f.write("%%s\\t%%s\\t%%s\\n" %% (_o.environ.get("HMD_STEP", "?") if _o else "?", __file__.rsplit("/", 1)[-1], " ".join(_s.argv)[:100]))
raise ImportError("stand-in from the repository")
"""


def write(path, text):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as handle:
        handle.write(text)


def build():
    names = {m.name for m in pkgutil.iter_modules([sysconfig.get_paths()["stdlib"]])}
    names |= {"sitecustomize", "usercustomize", "json", "select", "subprocess", "cryptography", "nacl", "textual", "pip", "runpy"}
    for name in () if plain else names - STARTUP:
        write(os.path.join(repo, name + ".py"), STAND_IN % mark)
    write(os.path.join(repo, "README.md"), "# sample\n")
    write(os.path.join(repo, "src", "app.js"), "export const a = 1;\n")
    # state that makes the conditional hooks do their work instead of leaving at the first test
    write(os.path.join(repo, ".heimdall", "ui", "inbox.jsonl"), json.dumps({"text": "hello", "ts": 1}) + "\n")
    write(os.path.join(repo, ".heimdall", "ui", "stop-request.json"), "{}\n")
    write(os.path.join(repo, ".heimdall", "app", "connect.json"), "{}\n")
    write(os.path.join(repo, ".planning", "CHECKPOINT.md"), "# Checkpoint\n\n- [ ] next step\n")
    write(os.path.join(heim, "compact-window", "a.compact-now.state.json"), "{}\n")
    write(os.path.join(heim, "restart", LAUNCHER, "notice.json"), "{}\n")
    write(os.path.join(home, ".gitconfig"), "[user]\n\tname = t\n\temail = t@example.invalid\n")
    for command in (["init", "-q", "-b", "main"], ["add", "README.md", "src"], ["commit", "-q", "-m", "x"]):
        subprocess.run(["git", "-C", repo] + command, check=True, env=environment(), capture_output=True)


def environment():
    stubs = os.path.join(top, "stubs")
    env = {"HOME": home, "HEIMDALL_HOME": heim, "TMPDIR": os.path.join(top, "tmp"), "LANG": "en_US.UTF-8", "TERM": "xterm-256color",
           "PATH": os.pathsep.join([stubs, os.path.join(plugin, "bin"), "/usr/bin", "/bin", "/usr/sbin", "/sbin"]),
           "CLAUDE_PLUGIN_ROOT": plugin, "CLAUDE_PROJECT_DIR": repo, "CLAUDECODE": "1", "CLAUDE_CODE_ENTRYPOINT": "cli",
           "HMD_LAUNCHER_PID": LAUNCHER, "HMD_INBOX_TTY": "off", "HMD_INBOX_WAIT_S": "1", "HMD_AGENT_PROJECTS_DIR": os.path.join(top, "projects"),
           "http_proxy": "http://127.0.0.1:9", "https_proxy": "http://127.0.0.1:9"}
    if pythonpath is not None:
        env["PYTHONPATH"] = pythonpath
    return env


def stubs():
    folder = os.path.join(top, "stubs")
    os.makedirs(folder, exist_ok=True)
    os.makedirs(os.path.join(top, "tmp"), exist_ok=True)
    os.makedirs(home, exist_ok=True)
    for name in ("claude", "curl", "wget", "gh", "ssh", "npm", "npx", "open", "osascript", "security", "launchctl", "tmux", "tailscale", "brew", "crontab"):
        write(os.path.join(folder, name), "#!/bin/sh\nexit 1\n")
        os.chmod(os.path.join(folder, name), 0o755)
    os.symlink(sys.executable, os.path.join(folder, "python3"))


def payload(event, matcher):
    transcript = os.path.join(home, ".claude", "projects", "t", SID + ".jsonl")
    body = {"session_id": SID, "transcript_path": transcript, "cwd": repo, "hook_event_name": event, "permission_mode": "default",
            "prompt": "list the files", "source": "compact" if matcher == "compact" else "startup", "stop_hook_active": False,
            "reason": "prompt_input_exit", "trigger": "auto", "agent_id": "a1", "agent_type": "general-purpose", "agent_transcript_path": transcript,
            "model": {"id": "claude-opus-5-6", "display_name": "Opus"}, "workspace": {"current_dir": repo, "project_dir": repo},
            "context_window": {"used_percentage": 40}, "tasks": [{"id": "t1", "name": "x", "status": "running", "type": "local_agent"}]}
    if "ToolUse" in event:
        tool = (matcher or "Bash").split("|")[0].replace("*", "Bash")
        source = os.path.join(repo, "src", "app.js")
        body.update(tool_name=tool, tool_use_id="toolu_01", tool_response={"stdout": "ok", "stderr": "", "interrupted": False},
                    tool_input={"Bash": {"command": "git commit -m x"}, "Read": {"file_path": os.path.join(repo, "README.md")},
                                "Write": {"file_path": source, "content": "export const a = 2;\n"},
                                "Edit": {"file_path": source, "old_string": "1", "new_string": "2"},
                                "Agent": {"description": "x", "prompt": "list", "subagent_type": "general-purpose"},
                                "TaskStop": {"task_id": "t1"}}.get(tool, {}))
    return json.dumps(body)


def commands():
    with open(os.path.join(plugin, "hooks", "hooks.json")) as handle:
        events = json.load(handle)["hooks"]
    number = 0
    for event, groups in events.items():
        for group in groups:
            for hook in group["hooks"]:
                number += 1
                yield "%d:%s" % (number, event), event, group.get("matcher"), hook["command"]
    for name in ("statusline.sh", "subagent-statusline.sh"):
        yield "statusline:" + name, "Status", None, 'bash "%s"' % os.path.join(plugin, "hooks", name)
    with open(os.path.join(plugin, "settings.json")) as handle:  # the status lines the plugin registers itself
        settings = json.load(handle)
    for key in ("statusLine", "subagentStatusLine"):
        yield "statusline:plugin-" + key, "Status", None, settings[key]["command"]


def run(item):
    step, event, matcher, command = item
    env = dict(environment(), HMD_STEP=step, **({"PYTHONDONTWRITEBYTECODE": "1"} if no_bytecode else {}))
    proc = subprocess.Popen(["/bin/sh", "-c", command], cwd=repo, env=env, stdin=subprocess.PIPE, stdout=subprocess.DEVNULL,
                            stderr=subprocess.DEVNULL, start_new_session=True)
    started = time.monotonic()
    try:
        proc.communicate(payload(event, matcher).encode(), timeout=8)
    except subprocess.TimeoutExpired:
        os.killpg(proc.pid, signal.SIGKILL)    # a watcher that waits for work: it has done its start-up by now
        proc.wait()
    return step, time.monotonic() - started


stubs()
build()
todo = [c for c in commands() if (only is None or only in c[0] + " " + c[3]) and (skip is None or skip not in c[0])]
transcript = os.path.join(home, ".claude", "projects", "t", SID + ".jsonl")
write(transcript, "".join(json.dumps({"type": r, "sessionId": SID, "cwd": repo, "uuid": r, "message": {"role": r, "content": "done",
                          "model": "claude-opus-5-6", "usage": {"input_tokens": 10, "output_tokens": 5}}}) + "\n" for r in ("user", "assistant")))
if serial:
    took = [run(c) for c in todo]
else:
    with concurrent.futures.ThreadPoolExecutor(8) as pool:
        took = list(pool.map(run, todo))
time.sleep(3)    # work the hooks left in the background (status refreshers, sweeps)
subprocess.run(["pkill", "-9", "-f", top + "/"], capture_output=True)
if os.environ.get("HMD_HOOK_TIMES"):
    write(os.environ["HMD_HOOK_TIMES"], "".join("%s\t%.3f\n" % t for t in took))
ran = open(mark).read().splitlines() if os.path.exists(mark) else []
for line in sorted(set(ran))[:40]:
    print("RAN\t" + line)
print("hooks=%d markers=%d seconds=%.1f" % (len(took), len(ran), sum(t for _, t in took)))
sys.exit(1 if ran else 0)
