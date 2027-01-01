#!/usr/bin/env python3
"""tty_run.py [EXPECT=KEYS]... -- CMD ARG...: run CMD at a terminal of its own.

Each time EXPECT has shown up in the output, KEYS are typed (Python escapes: \\r, \\x1b[B), one pair after the other. The output goes to stdout, the exit status is
CMD's. The 60 seconds only end a command that waits for keys nobody types.
"""
import os
import pty
import select
import signal
import sys
import time

split = sys.argv.index("--")
steps = [arg.partition("=")[::2] for arg in sys.argv[1:split]]
pid, fd = pty.fork()
if pid == 0:
    signal.signal(signal.SIGPIPE, signal.SIG_DFL)      # python ignores it and CMD would inherit that: `tr ... </dev/urandom | head -c 40` then never ends
    os.execvp(sys.argv[split + 1], sys.argv[split + 1:])
seen, done = b"", 0
end = time.monotonic() + 60
while True:
    if time.monotonic() > end:
        os.kill(pid, 9)
        break
    if select.select([fd], [], [], 0.2)[0]:
        try:
            chunk = os.read(fd, 65536)
        except OSError:
            break
        if not chunk:
            break
        seen += chunk
    while steps and steps[0][0].encode() in seen[done:]:
        done = seen.index(steps[0][0].encode(), done) + len(steps[0][0].encode())
        os.write(fd, steps.pop(0)[1].encode().decode("unicode_escape").encode("latin-1"))
sys.stdout.buffer.write(seen.replace(b"\r\n", b"\n"))
sys.stdout.flush()
status = os.waitpid(pid, 0)[1]
sys.exit(os.WEXITSTATUS(status) if os.WIFEXITED(status) else 128 + os.WTERMSIG(status))
