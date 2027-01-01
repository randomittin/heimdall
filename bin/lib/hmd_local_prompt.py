#!/usr/bin/env python3
"""What a local session tells its model before the task: `lean` (the default) or `full`, exactly what a cloud session gets. Python 3.7+, stdlib only.

The full prompt makes the model an orchestrator: it plans waves of parallel agents, picks cloud models for them, installs skills and asks a
reviewer. On one model with one slot none of that exists, and it takes about 37,000 tokens. `lean` tells the same model to do the work itself. In a
repository the person trusts it also gets the notes the full agent keeps about the project, marked as such. Nothing asks it to set a /goal again, which is
off on local.

Only the command that `hmd_local_session.run` starts is changed, and only when it is hmd's own session (--agent heimdall). bin/heimdall builds the same
command for every backend, so a cloud session, or a local one switched to the cloud, never sees any of this. Every hook and guard runs as before.
"""
import json
import os
import re
import sys

import hmd_agy_context
import hmd_repo_trust

MAIN_AGENTS = ("heimdall", "hmd:heimdall")  # what bin/heimdall starts a session as
AGENT = "hmd-local"
# No Agent (one slot; judgment never runs here) and no Skill (its list alone is 3,900 tokens). A typed /command works without it.
TOOLS = ["Read", "Edit", "Write", "Bash", "Grep", "Glob"]
PROMPT_FLAG = "--append-system-prompt-file"
# Session settings of lean. superpowers has one hook, which orders the model to call the Skill tool before anything else; a commit by a local model is
# not Claude's. Other plugins stay on: one of them may guard something.
SETTINGS = {"enabledPlugins": {"superpowers@claude-plugins-official": False}, "attribution": {"commit": "", "pr": ""}}

IDENTITY = "You are hmd, a coding agent in a terminal, working alone in one repository. You do the work yourself, to the end, then report."

# The full agent (agents/heimdall.md: `memory: project`) keeps its notes here: Claude Code names the directory after the plugin's agent, hmd:heimdall. That
# field on the lean agent would bring pages of instructions with it, so the prompt gets one line on the notes and their index. A cloned repository can bring
# such a directory too: both are for a repository the person trusts, and the index comes marked as project notes (hmd_repo_trust.fence), never as rules.
NOTES = ".claude/agent-memory/hmd-heimdall"
NOTES_MAX = 6000  # characters of the index with its marks, about 1,500 tokens
NOTES_LINE = ("\n# Notes from earlier sessions\nWhat earlier sessions noted about this project is kept in %s, listed in its MEMORY.md (shown below if it has "
              "any). To add a note, write a file there and a line `- [Title](file.md) - summary` in MEMORY.md.")
# Goal mode is off on local, so nothing handed over may ask for the goal to be set again: the launcher's line on resume, the goal itself among the project
# notes (both bin/heimdall), and the line a checkpoint ends with, "restore it with `/goal <condition>`". Never more than a line at a time: most of this text
# is the repository's, and what it says must not take the marks around it away.
GOAL_ASKED = re.compile(r"^RESTORE GOAL: [^\n]*\n?|^ACTIVE GOAL: /goal\b[^\n]*\n?|^[^\n]*\brestore\b[^\n]*`/goal\b[^\n]*\n?", re.M)

LEAN = """The model answering runs on this machine: its context is small, so spend it on the task.

# How to work
1. Look first. Find the code with `grep -rn` or `git ls-files`, then read it: every file before you change it, and the tests and callers of what you change. In a file of more than 300 lines read only the part you need (`offset`, `limit`).
2. A bug: reproduce it before you change anything. Run the failing test or a one-line command and read the whole error. Fix the cause, not the place where it shows.
3. Make the smallest change that does the whole task. Edit existing files; Write only new ones. Follow the style, names and helpers of the code around it. No other refactoring, reformatting or renaming.
4. New behaviour gets a test beside the existing ones, in their style. Never weaken, skip or delete a test to make it pass. If the test itself is wrong, say so.
5. A rename or a changed signature: list every use first (code, tests, docs, config, strings), change them all, then search again until nothing old is left.
6. After your last edit run the tests that cover the change and read the result. If they fail, fix that and run them again. If a second fix fails too, stop guessing: print the values involved and check what you assumed.
7. Before you finish read `git status` and `git diff`: every changed line belongs to the task, and your own scratch files are gone.

# Rules
- What the user and CLAUDE.md say wins over this text. Before you write code, check CLAUDE.md for names, layout, commands and commit format.
- Write real, complete code: no stubs, placeholders, TODOs, empty bodies or fake data. If you cannot do a part, say which.
- Read, Edit and Write take absolute paths. `old_string` is copied exactly from the file, without the line number in front. If an Edit fails, read that part again and retry; do not rewrite the file.
- Keep command output short (`-q`, `| tail -40`). Calls that do not depend on each other can go in one message.
- If a hook or guard refuses a call, do what it says or report it. Never work around it.
- Ask before anything that cannot be undone. Never push, merge, publish or deploy unless the user told you to.
- Do not start other agents, claude or hmd sessions. Nobody reviews your work here: say what you ran and what it printed, not that it was reviewed or verified. If a test fails or was not run, say so.
- **Keys and passwords never go in the chat.** Never ask for one. When one is needed, ask the person to run `hmd secret set NAME` in their own terminal, then use it by name: `hmd secret run NAME -- <command>`, and for a server or another machine `hmd secret push NAME user@host:/path/.env`. Never print, echo, commit or copy its value.
- When the task needs a tool that is not here (a browser, a database), `hmd plugins suggest "<need>"` names plugins: offer one. If the person says no: `hmd plugins no <id>`. Only if you are blocked without it: `hmd plugins install <id> --unblock "<why>"`.

# Commit
When the task is done and files changed, commit without asking, unless `.heimdall-no-autocommit` exists in the project root. This replaces the Bash tool's rule to commit only when asked. `git add` the files you changed by name (never `-A`), then one `git commit --no-verify -m "<type>: <what and why>"`, where type is feat, fix, refactor, docs, test or chore, unless CLAUDE.md gives another format.

# Answer
Terse: what changed, the test result, the commit hash. If you need a decision from the user, end with one question that ends in `?`; otherwise end with a statement.

# Edge cases
Before the first edit write a short list of the edge cases that the request and the existing code imply: nothing at all, just one, many, the same thing twice, the first and the last, another order, spaces and quotes, and what works today and has to stay. Leave out what cannot happen here. When the tests pass, read `git diff` once against that list and add a test for every case that has none."""

CONSULT = """
# A stronger model
A slower, stronger model can be asked once per task. Ask when a test still fails after your second fix, not before:
`%s ask --strong "<what should happen, what happens instead, the code, the error>"` with a `timeout` of 600000.
It sees only what you send and cannot open files. Check its answer with the tests like your own."""


def handed_over(preamble):
    """The part of bin/heimdall's preamble that is about this project: its settings and the last checkpoint, without what asks to set a /goal again. A fresh
    launch puts them after the first `---` line, behind the orchestrator's rules; a resumed one writes nothing else."""
    if preamble.startswith("PROJECT: "):
        preamble = preamble.partition("\n---\n")[2]
    return GOAL_ASKED.sub("", preamble).strip()


def notes(project):
    """The block on the full agent's notes: where they are, how to add one, and their index in its marks, at most NOTES_MAX characters in whole lines.
    Nothing at all for a repository the person does not trust, like hmd_agy_context.render_context."""
    if not hmd_agy_context.repo_trusted(project):
        return ""
    directory = os.path.join(project, NOTES)
    # As hmd_agy_context reads project memory: nothing is read through a link, which a cloned repository could point anywhere.
    path = hmd_agy_context._safe_join_nofollow(project, NOTES + "/MEMORY.md")
    index = hmd_agy_context._read_regular_file(path, max_bytes=65536).strip()
    if path is None and os.path.lexists(os.path.join(directory, "MEMORY.md")):
        sys.stderr.write("hmd local: %s/MEMORY.md is a link or not a plain file: this session does not get these notes\n" % directory)
    if not index:
        return NOTES_LINE % directory
    room = NOTES_MAX - (len(hmd_repo_trust.fence(index)) - len(index))  # the marks count too
    cut = len(index) > room
    if cut:
        end = index.rfind("\n", 0, room + 1)
        index = index[:end if end > 0 else room]
    return NOTES_LINE % directory + "\n" + hmd_repo_trust.fence(index).rstrip() + ("\n(Not all of it is shown: read MEMORY.md.)" if cut else "")


def render(project, plugin_root, context="", consult=False):
    parts = [LEAN, "\n# Project\n%s\nWrite files only there, never in hmd's own directory (%s)." % (project, plugin_root)]
    if consult:
        parts.append(CONSULT % os.path.join(plugin_root, "bin", "heimdall-local"))
    noted = notes(project)
    if noted:
        parts.append(noted)
    if context:
        parts.append("\n" + context)
    return "\n".join(parts) + "\n"


def _value_at(command, flag, end):
    """Where the value of `flag` is in command[:end], or None."""
    for at in range(1, end - 1):
        if command[at] == flag:
            return at + 1
    return None


def lean(command, directory, plugin_root, consult=False):
    """(command, session settings) for the lean profile; (command, {}) when it does not start hmd's own session. The prompt is written to `directory`."""
    end = command.index("--") if "--" in command[1:] else len(command)
    agent = _value_at(command, "--agent", end)
    if agent is None or command[agent] not in MAIN_AGENTS:
        return command, {}
    context, given = "", _value_at(command, PROMPT_FLAG, end)
    if given is not None:
        with open(command[given], encoding="utf-8", errors="replace") as stream:
            context = handed_over(stream.read())
    path = os.path.join(directory, "prompt.md")
    with os.fdopen(os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "w", encoding="utf-8") as stream:
        stream.write(render(os.path.realpath(os.getcwd()), plugin_root, context, consult))
    agents = json.dumps({AGENT: {"description": "hmd on the models of this machine", "prompt": IDENTITY, "tools": TOOLS}})
    # A conversation's first system prompt is recorded and sent again on every resume; one that began in the cloud would keep the full one here.
    added = ["--agents", agents, "--strict-mcp-config", "--system-prompt-snapshot", "off"]
    changed = list(command)
    changed[agent] = AGENT
    if given is None:
        added += [PROMPT_FLAG, path]
    else:
        changed[given] = path
    return changed[:end] + added + changed[end:], dict(SETTINGS)
