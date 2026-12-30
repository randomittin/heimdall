#!/usr/bin/env python3
"""paste_secret_filter — the verbs behind bin/heimdall-secret-filter, plus the local vault.

This is the classification half of `bin/heimdall-secret-filter`. The shell half runs a cheap pre-filter on every prompt and only invokes this
module when something in the prompt could be a secret. What counts as one is bin/lib/secret_shapes.py.

DESIGN CONSTRAINT (see docs/secret-paste-filter.md): a Claude Code `UserPromptSubmit` hook CANNOT rewrite prompt text — measured against
2.1.251, no such field exists. It can only block or append context. So the only way to keep a pasted credential off the wire is to refuse the
whole prompt. This module therefore mints a reference, stores the value locally, and reports what to say instead; it never pretends a
substitution happened.

NEVER prints a stored value except via the explicit `get` / `exec` verbs. The `scan` and `list` verbs emit references, shapes and
fingerprints only.
"""

import base64
import hashlib
import json
import os
import sys
from datetime import datetime, timezone

HERE = os.path.dirname(os.path.abspath(__file__))
if HERE not in sys.path:
    sys.path.append(HERE)          # loaded by path, or run with -I: the sibling module is not on sys.path by itself
from secret_shapes import detect, shannon_entropy  # noqa: E402,F401  (shannon_entropy: the suite's entropy mutant uses it)


# ── Local vault ──────────────────────────────────────────────────────────────
# NDJSON, one record per line, 0600, inside .heimdall/ (gitignored via the
# `.heimdall/*` rule — verified with `git check-ignore`, not assumed).
#
# Values are stored base64-encoded. That is ENCODING, not encryption: it exists
# so arbitrary bytes and embedded newlines (PEM keys) survive a line-oriented
# format, and so no raw secret ever needs JSON escaping. The real protection is
# the 0600 mode and nothing else — same threat model as ~/.aws/credentials.
#
# Nothing here ever passes a secret as a process ARGUMENT, which would expose it
# in `ps` output to every user on the machine. Values arrive on stdin and leave
# via the child process environment.


def fingerprint(value: str) -> str:
    """Stable, non-reversing id for a value, so `list` can show something useful."""
    return "sha256:" + hashlib.sha256(value.encode("utf-8")).hexdigest()[:12]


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
                # A corrupt line must not destroy access to the rest of the
                # vault, and must not crash the hook on a live prompt.
                continue
    return records


def store(shape: str, value: str) -> str:
    """Persist a value and return its reference. Idempotent per distinct value."""
    path = vault_path()
    os.makedirs(os.path.dirname(path), mode=0o700, exist_ok=True)

    records = read_vault()
    fp = fingerprint(value)
    for rec in records:
        if rec.get("fp") == fp:
            return rec["ref"]  # already vaulted — reuse the reference

    ref = "{{HMD_SECRET_%d}}" % (len(records) + 1)
    record = {
        "ref": ref,
        "shape": shape,
        "fp": fp,
        "created": datetime.now(timezone.utc).isoformat(),
        "value_b64": base64.b64encode(value.encode("utf-8")).decode("ascii"),
    }
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
    with os.fdopen(fd, "a", encoding="utf-8") as fh:
        fh.write(json.dumps(record) + "\n")
    os.chmod(path, 0o600)  # defensive: a pre-existing file may have looser mode
    return ref


def resolve(ref: str) -> str:
    for rec in read_vault():
        if rec.get("ref") == ref:
            return base64.b64decode(rec["value_b64"]).decode("utf-8")
    raise KeyError(ref)


# ── Verbs ────────────────────────────────────────────────────────────────────


def cmd_scan() -> int:
    """stdin -> findings on stdout as `shape<TAB>ref<TAB>fingerprint`.

    Emits references and fingerprints only. The value never reaches any stream.
    """
    findings = detect(sys.stdin.read())
    if not findings:
        return 0
    for shape, value in findings:
        sys.stdout.write("%s\t%s\t%s\n" % (shape, store(shape, value), fingerprint(value)))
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
        sys.stderr.write("usage: paste_secret_filter.py {scan|list|get|exec} ...\n")
        return 2
    verb, rest = argv[0], argv[1:]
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
