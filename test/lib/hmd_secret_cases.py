"""Cases for test/hmd-secret.test.sh: `hmd secret set|list|run|push` end to end. Run as `python3 hmd_secret_cases.py REPO TMP`; prints
"PASS <claim>" / "FAIL <claim>" lines and CASES-DONE at the end. Values are assembled at run time and are not credentials; `ssh` is a fake on
PATH (no server is touched); HOME and every repository live under TMP."""
import base64
import json
import os
import pty
import random
import select
import stat
import subprocess
import sys
import time
import urllib.parse

REPO, TMP = sys.argv[1], os.path.realpath(sys.argv[2])
CLI = os.path.join(REPO, "bin", "heimdall-secret")
RNG = random.Random(7)
ALPHA = "abcdefghjkmnpqrstuvwxyzABCDEFGHJKMNPQRSTUVWXYZ23456789"
PY = sys.executable
HOME = os.path.join(TMP, "home")
BIN = os.path.join(TMP, "fakebin")
REMOTE = os.path.join(TMP, "remote")
LOG = os.path.join(TMP, "ssh-argv")
EXPECTED = os.path.join(TMP, "expected")
SAME = "import os,sys; sys.exit(0 if os.environ[sys.argv[1]] == open(sys.argv[2], encoding='utf-8').read() else 5)"

for directory in (HOME, BIN, os.path.join(REMOTE, "app")):
    os.makedirs(directory, exist_ok=True)
with open(os.path.join(BIN, "ssh"), "w") as fh:
    fh.write('#!/bin/sh\nfor a in "$@"; do printf "%s\\n" "$a"; done >> "$FAKE_LOG"\n[ -z "$FAKE_SSH_FAIL" ] || exit 255\n'
             'for last in "$@"; do :; done\nHOME="$FAKE_REMOTE"; export HOME\ncd "$HOME" && exec sh -c "$last"\n')
os.chmod(os.path.join(BIN, "ssh"), 0o755)
ENV = dict(os.environ, HOME=HOME, PATH=BIN + os.pathsep + os.environ["PATH"], FAKE_LOG=LOG, FAKE_REMOTE=REMOTE, FAKE_SSH_FAIL="",
           GIT_CONFIG_GLOBAL="/dev/null", GIT_CONFIG_NOSYSTEM="1", HEIMDALL_HOME=os.path.join(HOME, ".heimdall"), HEIMDALL_NO_INTRO="1")


def token(n):
    return "".join(RNG.choice(ALPHA) for _ in range(n))


def check(ok, claim, detail=""):
    print("%s %s%s" % ("PASS" if ok else "FAIL", claim, "" if ok else "  [%s]" % detail.replace("\n", "\\n")[:400]), flush=True)


def read(path):
    try:
        with open(path, encoding="utf-8") as fh:
            return fh.read()
    except OSError:
        return ""


def write(path, text):
    with open(path, "w", encoding="utf-8") as fh:
        fh.write(text)


def mode(path):
    return stat.S_IMODE(os.stat(path).st_mode) if os.path.exists(path) else None


def git(repo, *args):
    return subprocess.run(["git", "-C", repo, *args], env=ENV, capture_output=True).returncode


def new_repo(name):
    path = os.path.join(TMP, name)
    os.makedirs(path)
    subprocess.run(["git", "init", "-q", path], env=ENV, check=True, capture_output=True)
    return path


def cli(cwd, *args, stdin=b"", env=None):
    p = subprocess.run([CLI, *args], cwd=cwd, env=env or ENV, input=stdin, capture_output=True, timeout=60)
    return p.returncode, (p.stdout + p.stderr).decode("utf-8", "replace")


def tty(cwd, args, keys):
    """Run the CLI on a real terminal and type `keys` once it asks (its prompt contains "hidden")."""
    pid, fd = pty.fork()
    if pid == 0:
        os.chdir(cwd)
        os.execve(CLI, [CLI, *args], ENV)
    out, sent, end = b"", False, time.time() + 30
    while time.time() < end:
        ready, _, _ = select.select([fd], [], [], 0.2)
        if ready:
            try:
                chunk = os.read(fd, 4096)
            except OSError:
                break
            if not chunk:
                break
            out += chunk
        if not sent and b"hidden" in out:
            left = keys
            while left:
                left = left[os.write(fd, left):]
            sent = True
    _, status = os.waitpid(pid, 0)
    os.close(fd)
    return os.waitstatus_to_exitcode(status), out.decode("utf-8", "replace")


def set_value(cwd, name, value):
    return tty(cwd, ["set", name], (value.replace("\n", "\r") + "\r").encode())


def comes_back(cwd, name, value):
    write(EXPECTED, value)
    return cli(cwd, "run", name, "--", PY, "-c", SAME, name, EXPECTED)[0] == 0


# ── set ──
repo = new_repo("app")
envf = os.path.join(repo, ".env")
val = "live" + token(40)
rc, out = cli(repo, "set", "API_KEY", stdin=(val + "\n").encode())
check(rc != 0 and not os.path.exists(envf) and "terminal" in out, "set does not read a value from a pipe: a person types it at a terminal", out)
rc, out = set_value(repo, "API_KEY", val)
check(rc == 0 and read(envf) == "API_KEY=%s\n" % val, "set writes NAME=value into the project's .env", out)
check(mode(envf) == 0o600, "the .env file is mode 0600", str(mode(envf)))
check(val not in out and val[:12] not in out, "the typed value is never echoed or printed", out)
check(git(repo, "check-ignore", "-q", ".env") == 0, "set made git ignore .env", read(os.path.join(repo, ".gitignore")))

write(envf, "# keep me\nexport API_KEY=old\nOTHER=1\nAPI_KEY=older\n")
val2 = token(32)
rc, out = set_value(repo, "API_KEY", val2)
check(rc == 0 and read(envf) == "# keep me\nexport API_KEY=%s\nOTHER=1\n" % val2, "set updates an existing NAME, drops duplicates, keeps the other lines", read(envf))

odd = "pa ss\"w'ord $HOME #x\\y" + token(8)
rc, out = set_value(repo, "ODD", odd)
check(rc == 0 and comes_back(repo, "ODD", odd), "a value with spaces, quotes, $, # and a backslash comes back exactly", out + read(envf))
long_value = token(3000)
rc, out = set_value(repo, "LONG", long_value)
check(rc == 0 and comes_back(repo, "LONG", long_value), "a 3000-character value is taken whole", out)
pem = "\n".join(["-----BEGIN %s-----" % ("PRIVATE " + "KEY"), token(64), token(64), "-----END %s-----" % ("PRIVATE " + "KEY")])
rc, out = set_value(repo, "PEM", pem)
check(rc == 0 and comes_back(repo, "PEM", pem), "a pasted multi-line key block is taken whole", out)
rc, out = tty(repo, ["set", "BS"], b"abcX\x7fdef\r")
check(rc == 0 and comes_back(repo, "BS", "abcdef"), "backspace edits the hidden entry", out)
rc, out = tty(repo, ["set", "PASTED"], b"\x1b[200~" + val.encode() + b"\x1b[201~\r")
check(rc == 0 and comes_back(repo, "PASTED", val), "bracketed-paste markers are not part of the value", out)

before = read(envf)
rc, out = tty(repo, ["set", "TWO"], ("first" + token(8) + "\rsecond" + token(8) + "\r").encode())
check(rc != 0 and read(envf) == before, "several pasted lines that are not a key block are refused, .env unchanged", out)
rc, out = tty(repo, ["set", "EMPTY"], b"\r")
check(rc != 0 and read(envf) == before, "an empty entry changes nothing", out)
rc, out = tty(repo, ["set", "CC"], b"abc\x03")
check(rc != 0 and read(envf) == before, "Ctrl-C leaves .env alone", out)

results = [cli(repo, "set", name)[0] for name in ("1A", "A-B", "A;B", "", "A B", "A=1", "$(id)")]
check(all(r != 0 for r in results) and read(envf) == before, "a NAME that is not a plain variable name is refused", str(results))
rc, out = cli(repo, "set", "API_KEY", val)
check(rc != 0 and val not in out and "argument" in out and read(envf) == before, "a value given as an argument is refused and not repeated", out)

tracked = new_repo("tracked")
write(os.path.join(tracked, ".env"), "A=1\n")
git(tracked, "add", "-f", ".env")
rc, out = set_value(tracked, "API_KEY", val)
check(rc != 0 and read(os.path.join(tracked, ".env")) == "A=1\n" and "tracked" in out, "set refuses when git already tracks .env", out)
noeol = new_repo("noeol")
write(os.path.join(noeol, ".gitignore"), "node_modules")
set_value(noeol, "API_KEY", val)
check(read(os.path.join(noeol, ".gitignore")) == "node_modules\n.env\n", ".env is appended to .gitignore on its own line", read(os.path.join(noeol, ".gitignore")))
linked = new_repo("linked")
target = os.path.join(TMP, "elsewhere")
write(target, "")
os.symlink(target, os.path.join(linked, ".env"))
rc, out = set_value(linked, "API_KEY", val)
check(rc != 0 and read(target) == "", "set refuses to write through a symlinked .env", out)
plain = os.path.join(TMP, "plain")
os.makedirs(plain)
rc, out = set_value(plain, "API_KEY", val)
check(rc == 0 and mode(os.path.join(plain, ".env")) == 0o600, "outside git, set writes .env (0600) in the current directory", out)

# ── list ──
sub = os.path.join(repo, "src")
os.makedirs(sub)
rc, out = cli(sub, "list")
names = out.split()
check(rc == 0 and {"API_KEY", "ODD", "LONG", "PEM", "OTHER"} <= set(names), "list, from a subdirectory, names what the project's .env holds", out)
check(val2 not in out and odd not in out and long_value not in out, "list prints no value", out)

# ── run ──
probe = "import os,sys; sys.exit(0 if 'OTHER' not in os.environ and 'ODD' not in os.environ and os.environ['API_KEY'] else 6)"
rc, out = cli(repo, "run", "API_KEY", "--", PY, "-c", probe)
check(rc == 0, "run puts only the asked names into the command's environment", out)
rc, out = cli(repo, "run", "API_KEY,ODD", "--", PY, "-c", "import os,sys; sys.exit(0 if os.environ['API_KEY'] and os.environ['ODD'] else 6)")
check(rc == 0, "run takes several names separated by commas", out)

masked = token(20) + "/+=\"" + token(12)
with open(envf, "a", encoding="utf-8") as fh:
    fh.write("MASK_KEY='%s'\n" % masked)
printer = "\n".join([
    "import os,sys,base64,json,time,urllib.parse",
    "v = os.environ['MASK_KEY']; b = v.encode()",
    "print(v); print(v, file=sys.stderr)",
    "for raw in (b, b + b'\\n', b'user:' + b, b'ab' + b): print(base64.b64encode(raw).decode())",
    "print(base64.urlsafe_b64encode(b).decode()); print(b.hex()); print(urllib.parse.quote(v, safe='')); print(json.dumps({'k': v}))",
    "sys.stdout.write(v[:10]); sys.stdout.flush(); time.sleep(0.3); sys.stdout.write(v[10:] + '\\n')",
])
rc, out = cli(repo, "run", "MASK_KEY", "--", PY, "-c", printer)
forms = [masked, masked[:24], masked[12:], base64.b64encode(masked.encode()).decode()[:32], base64.b64encode(b"user:" + masked.encode()).decode()[8:36],
         base64.b64encode(b"ab" + masked.encode()).decode()[4:36], masked.encode().hex()[:40], urllib.parse.quote(masked, safe="")[:30], json.dumps(masked)[1:-1][-20:]]
check(rc == 0 and not [f for f in forms if f in out], "a value the command prints is masked: raw, stderr, base64, hex, percent, JSON, split writes",
      "leaked forms: %s | %s" % ([i for i, f in enumerate(forms) if f in out], out))
check("[hmd secret: MASK_KEY]" in out, "the mask says which name was there", out)
rc, out = cli(repo, "run", "API_KEY", "--", PY, "-c", "print(open('.env', encoding='utf-8').read())")
leaked = [v[:16] for v in (val2, masked, odd[-12:], long_value, pem.split("\n")[1]) if v[:16] in out]
check(rc == 0 and not leaked, "a command that prints the whole .env shows no secret-looking value", str(leaked) + out[:200])
rc, out = cli(repo, "run", "API_KEY", "--", "sh", "-c", "exit 7")
check(rc == 7, "run returns the command's exit code", str(rc))
rc, out = cli(repo, "run", "NOPE_KEY", "--", "true")
check(rc != 0 and "hmd secret set NOPE_KEY" in out, "an unknown name says how to add it", out)
rc, out = cli(repo, "run", "API_KEY", "true")
check(rc == 2 and "--" in out, "run without -- is a usage error", out)
rc, out = cli(repo, "run", "API_KEY", "--", "no-such-command-hmd")
check(rc == 127 and val2 not in out, "a command that does not exist exits 127", "%s %s" % (rc, out))
ask = "import sys; sys.stdout.write('ready? '); sys.stdout.flush(); sys.stdout.write('got ' + sys.stdin.readline())"
p = subprocess.Popen([CLI, "run", "API_KEY", "--", PY, "-c", ask], cwd=repo, env=ENV, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
ready, _, _ = select.select([p.stdout], [], [], 10)
first = os.read(p.stdout.fileno(), 100) if ready else b""
p.stdin.write(b"yes\n")
p.stdin.close()
rest = p.stdout.read()
p.wait(timeout=20)
check(first.startswith(b"ready? ") and b"got yes" in rest, "a prompt without a newline shows at once and input reaches the command", repr(first + rest))

# ── push ──
remote_env = os.path.join(REMOTE, "app", ".env")
dest = "deploy@box.example:~/app/.env"
rc, out = cli(repo, "push", "API_KEY", dest)
check(rc == 0 and read(remote_env) == "API_KEY=%s\n" % val2, "push writes NAME=value into the remote .env over ssh", out)
check(read(LOG) and val2 not in read(LOG) and val2 not in out, "the value is in neither ssh's arguments nor the output", out)
check(mode(remote_env) == 0o600, "the remote file is mode 0600", str(mode(remote_env)))
write(remote_env, "PORT=3000\nAPI_KEY=stale\nexport API_KEY=staler\n")
os.chmod(remote_env, 0o644)
rc, out = cli(repo, "push", "API_KEY", dest)
check(rc == 0 and read(remote_env) == "PORT=3000\nAPI_KEY=%s\n" % val2 and mode(remote_env) == 0o600,
      "a second push updates the line in place (no duplicate), keeps the others and tightens the mode", out + read(remote_env))
absolute = os.path.join(REMOTE, "app", "abs.env")
rc, out = cli(repo, "push", "ODD", "box:" + absolute)
odd_line = [line for line in read(envf).split("\n") if line.startswith("ODD=")]
check(rc == 0 and odd_line and read(absolute) == odd_line[0] + "\n", "an absolute remote path works and quoting survives the trip", out + read(absolute))
rc, out = cli(repo, "push", "PEM", "box:app/pem.env")
pem_line = read(os.path.join(REMOTE, "app", "pem.env"))
check(rc == 0 and pem_line.count("\n") == 1 and pem_line.startswith("PEM=\""), "a multi-line value arrives as one escaped line", out + pem_line)
link_target = os.path.join(TMP, "remote-target")
write(link_target, "")
os.symlink(link_target, os.path.join(REMOTE, "app", "link.env"))
rc, out = cli(repo, "push", "API_KEY", "box:app/link.env")
check(rc != 0 and read(link_target) == "", "push refuses to write through a remote symlink", out)
rc, out = cli(repo, "push", "API_KEY", "box:/no/such/dir/.env")
check(rc != 0 and "no such directory" in out, "a missing remote directory is reported", out)
rc, out = cli(repo, "push", "API_KEY", "box:app/.env", env=dict(ENV, FAKE_SSH_FAIL="1"))
check(rc != 0 and "not" in out.lower() and val2 not in out, "a failed ssh is a failure that says so", out)
size = os.path.getsize(LOG)
bad_dests = ["-oProxyCommand=x:/tmp/.env", "box", "box:", "box:/tmp/", "box:../x/.env", "box:app/../../.env", "box:/a b/.env", "box:/tmp/x;id/.env",
             "us er@box:/x/.env", "-u@box:/x/.env", "u@-h:/x/.env", "box:-x", "box:$(id)", "box:/x/`id`", "box:/x/'y'", "box;id:/x/.env", "@box:/x"]
accepted = [d for d in bad_dests if cli(repo, "push", "API_KEY", d)[0] == 0]
check(not accepted and os.path.getsize(LOG) == size, "a doubtful host or path is refused before ssh is called", str(accepted))
rc, out = cli(repo, "push", "A;B", "box:app/.env")
check(rc != 0 and os.path.getsize(LOG) == size, "push refuses a doubtful NAME before ssh is called", out)

# ── dispatcher and help ──
p = subprocess.run([os.path.join(REPO, "bin", "heimdall"), "secret", "list"], cwd=repo, env=ENV, capture_output=True, stdin=subprocess.DEVNULL, timeout=60)
check(p.returncode == 0 and b"API_KEY" in p.stdout, "hmd secret reaches the CLI through the dispatcher", (p.stdout + p.stderr).decode("utf-8", "replace"))
rc, out = cli(repo, "--help")
check(rc == 0 and all(w in out for w in ("set NAME", "list", "run NAME", "push NAME", "gh secret set")), "--help shows the four verbs and the stdin patterns", out)
rc, out = cli(repo, "get", "API_KEY")
check(rc != 0 and val2 not in out, "there is no command that prints a value", out)

# ── the agents are told, and the doc says how ──
for prompt in ("heimdall.md", "heimdall-lean.md"):
    rule = read(os.path.join(REPO, "agents", prompt))
    check(all(w in rule for w in ("never go in the chat", "hmd secret set NAME", "hmd secret run NAME", "hmd secret push NAME")),
          "agents/%s tells the agent never to ask for a key, and how to use one by name" % prompt)
doc = read(os.path.join(REPO, "docs", "secret-paste-filter.md"))
check(all(w in doc for w in ("hmd secret set", "hmd secret list", "hmd secret run", "hmd secret push", "wrangler secret put")),
      "docs/secret-paste-filter.md documents the safe way")
print("CASES-DONE")
