#!/usr/bin/env python3
"""paste_secret_filter — the verbs behind bin/heimdall-secret-filter.

The shell half runs a cheap pre-filter on every prompt and only invokes this module when something in the prompt could be a secret. What
counts as one is bin/lib/secret_shapes.py.

DESIGN CONSTRAINT (see docs/secret-paste-filter.md): a Claude Code `UserPromptSubmit` hook CANNOT rewrite prompt text — measured against
2.1.251, no such field exists. It can only block or append context. So the only way to keep a pasted credential off the wire is to refuse the
whole prompt.

A pasted value is never stored and never printed. `list`, `get` and `exec` only serve a vault written by an earlier version, so the
references people already use keep working.
"""

import base64
import json
import os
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


def refusal(found) -> str:
    """What the person is told, from secret_shapes.findings. It holds no part of any value."""
    shapes = [shape for shape, _value, _name in found]
    kinds = ", ".join("%s x%d" % (s, shapes.count(s)) if shapes.count(s) > 1 else s for s in dict.fromkeys(shapes))
    return ("BIFROST — Heimdall blocked a credential paste. Nothing was sent, and nothing was stored.\n"
            "Found: %s.\n"
            "Save it in .env instead (hmd secret set NAME), then refer to it as $NAME.\n"
            "Bypass (SENDS the value): HMD_SECRET_FILTER=off\n" % kinds)


def cmd_check() -> int:
    """stdin -> nothing and 0, or the refusal on stderr and REFUSED."""
    found = findings(_stdin_text())
    if not found:
        return 0
    sys.stderr.buffer.write(refusal(found).encode("utf-8"))
    return REFUSED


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
        sys.stderr.write("usage: paste_secret_filter.py {check|scan|list|get|exec} ...\n")
        return 2
    verb, rest = argv[0], argv[1:]
    if verb == "check":
        return cmd_check()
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
