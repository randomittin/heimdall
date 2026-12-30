"""Cases for test/secret-intake.test.sh: the ways into a model besides a typed prompt go through the prompt filter's detector. Run as
`python3 secret_intake_cases.py REPO TMP`; prints "PASS <claim>" / "FAIL <claim>" lines and CASES-DONE. Values are assembled at run time and
are not credentials; HOME is a scratch directory and no model, server or tmux session is started."""
import importlib.util
import os
import random
import subprocess
import sys
import types

REPO, TMP = sys.argv[1], os.path.realpath(sys.argv[2])
LIB = os.path.join(REPO, "bin", "lib")
RNG = random.Random(11)
HOME = os.path.join(TMP, "home")
BIN = os.path.join(TMP, "fakebin")
CALLS = os.path.join(TMP, "calls")


def mixed(n):
    return "".join(RNG.choice("abcdefghjkmnpqrstuvwxyz") + RNG.choice("ABCDEFGHJKMNPQRSTUVWXYZ") + RNG.choice("23456789") for _ in range(n))[:n]


KEYS = {
    "an Anthropic key in a sentence": "please use " + "sk" + "-ant-" + "api03-" + mixed(60) + " for the deploy",
    "a GitHub fine-grained token": "here: " + "github" + "_pat_" + mixed(22) + "_" + mixed(59),
    "a Google API key": "maps " + "AI" + "za" + mixed(35),
}
ORDINARY = "add a dark mode toggle to the settings page and run the tests"
for directory in (os.path.join(HOME, ".heimdall"), BIN):
    os.makedirs(directory, exist_ok=True)
# `hmd local` must never reach a model server that happens to run on this machine: point it at a dead port.
with open(os.path.join(HOME, ".heimdall", "local.json"), "w") as fh:
    fh.write('{"base_url": "http://127.0.0.1:9"}')
for name in ("claude", "codex", "agy", "cursor-agent", "grok", "tmux", "curl", "gh", "ssh"):
    path = os.path.join(BIN, name)
    with open(path, "w") as fh:
        fh.write('#!/bin/sh\necho "%s" >> "%s"\nexit 97\n' % (name, CALLS))
    os.chmod(path, 0o755)
ENV = {"HOME": HOME, "PATH": BIN + ":/usr/bin:/bin", "HEIMDALL_HOME": os.path.join(HOME, ".heimdall"), "HEIMDALL_NO_INTRO": "1",
       "TERM": "dumb", "TMPDIR": TMP, "GIT_CONFIG_GLOBAL": "/dev/null"}


def check(ok, claim, detail=""):
    print("%s %s%s" % ("PASS" if ok else "FAIL", claim, "" if ok else "  [%s]" % str(detail).replace("\n", "\\n")[:300]), flush=True)


def load(name):
    spec = importlib.util.spec_from_file_location(name, os.path.join(LIB, name + ".py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


# ── text from the phone ──
inbox = load("companion_ui_inbox")


def refused(root, text):
    try:
        inbox.append(root, text)
    except inbox.InboxError as exc:
        return exc.code
    return None


root = os.path.join(TMP, "project")
os.makedirs(root)
for label, text in KEYS.items():
    code = refused(root, text)
    check(code == "secret-shaped" and inbox.pending_count(root) == 0, "a phone message holding %s is refused and nothing is queued" % label,
          "code=%s queued=%d" % (code, inbox.pending_count(root)))
check(refused(root, ORDINARY) is None and inbox.pending_count(root) == 1, "an ordinary phone message is queued")


def explode(_text):
    raise RuntimeError("detector down")


saved = dict(getattr(inbox, "_MODULES", {}))
inbox._MODULES["paste_secret_filter"] = types.SimpleNamespace(detect=explode)
check(refused(root, ORDINARY) == "secret-shaped", "a detector that fails refuses the message (never queued unchecked)")
inbox._MODULES.clear()
inbox._MODULES.update(saved)

for name in ("companion_quick_ask", "companion_dashboards"):
    module = load(name)
    bad = [label for label, text in KEYS.items() if module._valid_text(text)]
    check(not bad and module._valid_text("how many signups did we get this week?"), "%s refuses a key in what the phone asks" % name, bad)

# ── the launcher: one detector, and every way of giving it a task ──
GUARD = '. "$1/bin/lib/hmd-harness-guards.sh"; hmd_guard_prompt_secrets "$2" "$3"'


def guard(plugin, text):
    p = subprocess.run(["bash", "-c", GUARD, "_", REPO, plugin, text], env=ENV, capture_output=True, text=True, timeout=60)
    return p.returncode, p.stderr


def stub_plugin(name, body):
    plugin = os.path.join(TMP, name)
    os.makedirs(os.path.join(plugin, "bin"))
    path = os.path.join(plugin, "bin", "heimdall-secret-filter")
    with open(path, "w") as fh:
        fh.write("#!/bin/sh\n" + body + "\n")
    os.chmod(path, 0o755)
    return plugin


rc, err = guard(stub_plugin("sees-all", "[ \"$1\" = check ] || exit 1; echo 'blocked a credential paste' >&2; exit 10"), "no anchor word here at all")
check(rc == 2 and "blocked a credential paste" in err, "the launcher guard asks the filter, with no pattern list of its own", "%s %s" % (rc, err))
rc, err = guard(stub_plugin("broken", "exit 3"), ORDINARY)
check(rc == 2 and "not sent" in err, "a filter that fails means the task is not sent", "%s %s" % (rc, err))
rc, err = guard(REPO, ORDINARY)
check(rc == 0, "an ordinary task passes the real filter", err)
rc, err = guard(REPO, KEYS["an Anthropic key in a sentence"])
check(rc == 2 and "hmd secret set" in err, "a refused task is told the safe way", "%s %s" % (rc, err))
value = KEYS["an Anthropic key in a sentence"].split()[2]
check(value[14:30] not in err, "the refusal prints no piece of the value", err)

key_task = KEYS["an Anthropic key in a sentence"]
for label, args in (("hmd local", ["local", key_task]), ("hmd --team", ["--team", "3", key_task])):
    if os.path.exists(CALLS):
        os.remove(CALLS)
    p = subprocess.run([os.path.join(REPO, "bin", "heimdall"), *args], cwd=root, env=ENV, capture_output=True, text=True,
                       stdin=subprocess.DEVNULL, timeout=90)
    out = p.stdout + p.stderr
    called = open(CALLS).read() if os.path.exists(CALLS) else ""
    check(p.returncode == 2 and "blocked a credential paste" in out and "claude" not in called and "tmux" not in called and value[14:30] not in out,
          "%s refuses a key in its task before any model or session starts" % label, "rc=%s called=%s %s" % (p.returncode, called.split(), out[-200:]))
print("CASES-DONE")
