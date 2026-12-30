#!/usr/bin/env python3
"""seal-line.py REPO -- test fixture: seal hand-written inbox lines as companion_ui_inbox.append() would, so that a
suite can queue a line without a phone. JSON lines on stdin come out on stdout with "seal" added. It also forgets what
was delivered before, so a suite may queue the same fixture line again. The key lives under $HEIMDALL_HOME, which must
be set: a fixture never touches the person's own."""
import contextlib
import json
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "bin", "lib"))
import companion_ui_inbox as inbox  # noqa: E402
import hmd_inbox_seal as seals  # noqa: E402


def main(root):
    if not os.environ.get("HEIMDALL_HOME"):
        sys.exit("seal-line: set HEIMDALL_HOME to a scratch directory first")
    key = inbox._seal_key()
    if key is None:
        sys.exit("seal-line: no key")
    for line in sys.stdin.read().split("\n"):
        if not line:
            continue
        with contextlib.suppress(ValueError):
            record = json.loads(line)
            if isinstance(record, dict):
                record["seal"] = seals.line_seal(key, root, record)
                line = json.dumps(record, ensure_ascii=False, separators=(",", ":"))
        sys.stdout.write(line + "\n")
    with contextlib.suppress(OSError):
        os.unlink(os.path.join(seals.state_home(), seals.KEY_DIR, seals.LEDGER_NAME))


if __name__ == "__main__":
    main(sys.argv[1])
