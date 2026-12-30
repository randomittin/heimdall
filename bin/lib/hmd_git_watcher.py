#!/usr/bin/env python3
r"""hmd_git_watcher -- is this command line claude's git file watcher?

Claude Code (measured on 2.1.358, macOS) keeps `git ... fsmonitor--daemon run` as a direct child for the whole session (seen alive 14 h, several per session),
inside a `sh -c` that ends it when claude's end of the pipe closes:

    /bin/sh -c <WRAPPER> sh /usr/bin/git -c ... fsmonitor--daemon run

It is not work a session is doing, so the restart/switch gate (bin/lib/hmd_restart_gate.py) must not wait for it. Only the whole line matches: the wrapper's
script verbatim, then git with global options alone before `fsmonitor--daemon run|start`; a bare `git ... fsmonitor--daemon run|start` too. Everything else
stays work: a Bash-tool job that mentions the words (its shell is `zsh -c source ...`), a command slipped into the script or appended after the line, another
git subcommand that only carries the words. It compares text, reads no process and acts on none.
"""
import re

# The script of claude's `sh -c`, verbatim (the word `kill` in it is claude's own; this module only compares it).
WRAPPER = 'exec 3<&0; "$@" & watcher=$!; (read -r _ <&3; kill 0) & stopper=$!; wait $watcher; kill $stopper'
# One of git's global options as `ps` prints it: `-c name=value` or `--name[=value]`. `ps` drops the quoting, so the one value with spaces claude passes,
# core.alternateRefsCommand's shell function, is told by its shape `f() { ... }; f`.
GIT_OPTION = r"(?:-c\s+[A-Za-z0-9._-]+=(?:f\(\)\s*\{[^{}]*\}\s*;\s*f(?=\s)|\S*)|--[A-Za-z][A-Za-z0-9-]*(?:=\S*)?)"
FSMONITOR_GIT = r"(?:\S*/)?git(?:\s+%s)*\s+fsmonitor--daemon\s+(?:run|start)" % GIT_OPTION
FILE_WATCHER = re.compile(r"(?:(?:\S*/)?sh\s+-c\s+%s\s+sh\s+)?%s" % (re.escape(WRAPPER), FSMONITOR_GIT))


def is_file_watcher(command):
    """True only when `command` (one `ps` command line) is claude's git file watcher or a bare `git ... fsmonitor--daemon run|start`."""
    return FILE_WATCHER.fullmatch(command) is not None
