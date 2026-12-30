#!/usr/bin/env python3
"""paste_secret_filter — the verbs behind bin/heimdall-secret-filter.

The shell half runs a cheap pre-filter on every prompt and only invokes this module when something in the prompt could be a secret. What
counts as one is bin/lib/secret_shapes.py.

DESIGN CONSTRAINT (see docs/secret-paste-filter.md): a Claude Code `UserPromptSubmit` hook CANNOT rewrite prompt text — measured against
2.1.251, no such field exists. It can only block or append context. So the only way to keep a pasted credential off the wire is to refuse the
whole prompt.

Heimdall never stores or prints a pasted value. `list`, `get` and `exec` only serve a vault written by an earlier version, so the
references people already use keep working.
"""

import base64
import json
import os
import signal
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
if HERE not in sys.path:
    sys.path.append(HERE)          # loaded by path, or run with -I: the sibling module is not on sys.path by itself
from secret_shapes import detect, findings, shannon_entropy  # noqa: E402,F401  (shannon_entropy: the suite's entropy mutant uses it)

REFUSED = 10                       # `check` found something and said so; any other non-zero exit means the text was not checked


# ── A vault from before ──────────────────────────────────────────────────────
# NDJSON, one record per line, 0600, values base64-encoded (encoding, not encryption: the protection is the file mode). Nothing adds to it
# any more. Nothing here ever passes a secret as a process ARGUMENT, which would expose it in `ps` output; `exec` uses the child environment.


def vault_path() -> str:
    home = os.environ.get("HEIMDALL_HOME")
    if home:
        return os.path.join(home, "secret-vault.ndjson")
    root = os.environ.get("HEIMDALL_REPO_ROOT") or os.getcwd()
    return os.path.join(root, ".heimdall", "secret-vault.ndjson")


def read_vault():
    path = vault_path()
    if not os.path.exists(path):
        return []
    records = []
    with open(path, "r", encoding="utf-8") as fh:
        for line in fh:
            line = line.strip()
            if not line:
                continue
            try:
                records.append(json.loads(line))
            except json.JSONDecodeError:
                continue               # a corrupt line must not take away access to the rest
    return records


def resolve(ref: str) -> str:
    for rec in read_vault():
        if rec.get("ref") == ref:
            return base64.b64decode(rec["value_b64"]).decode("utf-8")
    raise KeyError(ref)


# ── Verbs ────────────────────────────────────────────────────────────────────


def _stdin_text() -> str:
    return sys.stdin.buffer.read().decode("utf-8", "replace")     # whatever the locale says: a decoding error must not decide anything


PLAIN = {"generic-assignment": "a value given to a key or password name",
         "value-after-cue": "a value after a password or key word",
         "random-value-near-cue": "a long random value next to a key word"}


def refusal(found) -> str:
    """What the person is told, from secret_shapes.findings: what happened, and the .env way to go on. It holds no part of any value."""
    shapes = [shape for shape, _value, _name in found]
    kinds = ", ".join(PLAIN.get(s, s) + (" x%d" % shapes.count(s) if shapes.count(s) > 1 else "") for s in dict.fromkeys(shapes))
    names = []
    for shape, _value, name in found:
        if shape != "private-key-pem":
            taken = sum(1 for n in names if n == name or n.startswith(name + "_"))
            names.append("%s_%d" % (name, taken + 1) if taken else name)
    shown = names[:6]
    lines = ["BIFROST — Heimdall blocked a credential paste. Nothing was sent, and heimdall saved nothing.", "Found: %s." % kinds, ""]
    if names:
        lines.append("1. Save it in .env first. In your own terminal, in this project folder:")
        lines += ["     hmd secret set %s" % n for n in shown]
        if len(names) > len(shown):
            lines.append("     ... and %d more, one name each" % (len(names) - len(shown)))
        lines += ["   It asks for the value without showing it, and writes a .env that only you can read and git ignores.",
                  "   Editing .env by hand works too: add the line %s=..." % names[0],
                  "2. Send your message again with %s where the value was." % " and ".join("$" + n for n in shown),
                  "   A command uses it without showing it:  hmd secret run %s -- <command>" % ",".join(shown),
                  "   For a server or another machine:       hmd secret push %s user@host:/path/to/.env" % names[0]]
    if "connection-url-password" in shapes:
        lines.append("For a connection URL, save the whole URL as the value.")
    if "private-key-pem" in shapes:
        lines.append("A private key belongs in its own file (chmod 600, outside git): send the file's path, not its content.")
    lines += ["If the value has already been sent anywhere, rotate it.", "Bypass (SENDS the value): HMD_SECRET_FILTER=off"]
    return "\n".join(lines) + "\n"


class _OutOfTime(Exception):
    pass


def scan_limit() -> float:
    """Seconds one scan may take. The scan is linear, so only an enormous paste comes near it."""
    try:
        return min(30.0, max(0.001, float(os.environ.get("HMD_SECRET_SCAN_LIMIT_S", "") or 5)))
    except ValueError:
        return 5.0


def _in_time(text):
    """findings(text), or _OutOfTime: a text that cannot be checked is never taken for a clean one."""
    def expire(*_):
        raise _OutOfTime()
    before = signal.signal(signal.SIGALRM, expire)
    signal.setitimer(signal.ITIMER_REAL, scan_limit())
    try:
        return findings(text)
    finally:
        signal.setitimer(signal.ITIMER_REAL, 0)
        signal.signal(signal.SIGALRM, before)


def _too_slow() -> int:
    sys.stderr.write("BIFROST — Heimdall could not check this prompt for keys within %g seconds, so it was not sent.\n"
                     "Send it in smaller parts. (HMD_SECRET_FILTER=off sends it unchecked.)\n" % scan_limit())
    return REFUSED


def cmd_check() -> int:
    """stdin -> nothing and 0, or the refusal on stderr and REFUSED."""
    try:
        found = _in_time(_stdin_text())
    except _OutOfTime:
        return _too_slow()
    if not found:
        return 0
    sys.stderr.buffer.write(refusal(found).encode("utf-8"))
    return REFUSED


def cmd_block() -> int:
    """stdin = the words of a refusal -> the UserPromptSubmit answer that blocks the prompt and keeps Claude Code from repeating it.
    Claude Code 2.1.358 honours `suppressOriginalPrompt` inside hookSpecificOutput; the top-level copy does no harm."""
    answer = {"decision": "block", "reason": _stdin_text(), "suppressOriginalPrompt": True,
              "hookSpecificOutput": {"hookEventName": "UserPromptSubmit", "suppressOriginalPrompt": True}}
    sys.stdout.write(json.dumps(answer) + "\n")
    return 0


def cmd_scan() -> int:
    """stdin -> one `shape<TAB>NAME` line per finding. Nothing is stored and no value is printed."""
    text = _stdin_text()
    found = detect(text)
    if not found:
        return 0
    names = {value: name for _shape, value, name in findings(text)}
    for shape, value in found:
        sys.stdout.write("%s\t%s\n" % (shape, names.get(value, "API_KEY")))
    return 1


def cmd_list() -> int:
    records = read_vault()
    if not records:
        sys.stdout.write("vault is empty (%s)\n" % vault_path())
        return 0
    sys.stdout.write("%-22s %-20s %-20s %s\n" % ("REFERENCE", "SHAPE", "FINGERPRINT", "CREATED"))
    for rec in records:
        sys.stdout.write(
            "%-22s %-20s %-20s %s\n"
            % (rec.get("ref", "?"), rec.get("shape", "?"), rec.get("fp", "?"), rec.get("created", "?"))
        )
    return 0


def cmd_get(argv) -> int:
    if len(argv) != 1:
        sys.stderr.write("usage: heimdall-secret-filter get '{{HMD_SECRET_N}}'\n")
        return 2
    try:
        sys.stdout.write(resolve(argv[0]))
    except KeyError:
        sys.stderr.write("no such reference: %s\n" % argv[0])
        return 1
    return 0


def cmd_exec(argv) -> int:
    """exec REF VARNAME -- cmd ... — inject the value as env, never print it."""
    if "--" not in argv:
        sys.stderr.write("usage: heimdall-secret-filter exec REF VARNAME -- command [args...]\n")
        return 2
    split = argv.index("--")
    head, command = argv[:split], argv[split + 1 :]
    if len(head) != 2 or not command:
        sys.stderr.write("usage: heimdall-secret-filter exec REF VARNAME -- command [args...]\n")
        return 2
    ref, varname = head
    try:
        value = resolve(ref)
    except KeyError:
        sys.stderr.write("no such reference: %s\n" % ref)
        return 1
    env = dict(os.environ)
    env[varname] = value
    try:
        os.execvpe(command[0], command, env)
    except OSError as exc:
        sys.stderr.write("cannot exec %s: %s\n" % (command[0], exc))
        return 127


def main(argv) -> int:
    if not argv:
        sys.stderr.write("usage: paste_secret_filter.py {check|block|scan|list|get|exec} ...\n")
        return 2
    verb, rest = argv[0], argv[1:]
    if verb == "check":
        return cmd_check()
    if verb == "block":
        return cmd_block()
    if verb == "scan":
        return cmd_scan()
    if verb == "list":
        return cmd_list()
    if verb == "get":
        return cmd_get(rest)
    if verb == "exec":
        return cmd_exec(rest)
    sys.stderr.write("unknown verb: %s\n" % verb)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
