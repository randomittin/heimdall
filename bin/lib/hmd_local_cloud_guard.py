#!/usr/bin/env python3
r"""hmd_local_cloud_guard -- inside `hmd via local`, would this Bash command start claude somewhere other than the session's gateway?

A local session keeps every model call on this machine. A Bash command can undo that: remove or replace what the session routes with and
start claude, or start it through a gate helper that re-points it (the copy of an older installed hmd sends it to Anthropic). One did, after
an adjudication deny: paid Claude reviewed the project and the user was not told.

bin/heimdall-precheck-bash asks this file, in a local session only and only for a command that mentions claude. It reads the command the way
a shell does by reusing bin/lib/hmd_kill_guard.py's lexer (quotes, substitutions, pipelines, heredocs, wrapper commands).

  denied   a start of claude (claude, $(command -v claude), npx @anthropic-ai/claude-code) after the session's routing or credential
           variables were removed or replaced (unset, env -u / -i, export, a prefix or bare assignment, sudo, exec -c, another provider
           switched on, --settings that set them); claude or hmd-route-claude started by hmd_gate_exec or hmd_signed_exec; hmd-route-claude
           told to run a judgment; hmd or heimdall-route told to run claude with those variables gone
  allowed  everything else: claude as it is (the session's gateway answers it), a re-pin to that gateway, other variables, hmd as typed
           (bin/heimdall keeps a local session local itself), and text that only MENTIONS any of this
  unread   a command this cannot read (an unbalanced quote, $'...', shell strings nested too deep, an internal error, a timeout): exit 4,
           the hook warns and allows. Only a form it READ is refused.
  unseen   a script file that does it, python or node starting claude, tmux send-keys, at, launchctl, ssh, a variable that does not name
           claude, a settings file that re-points it, an older installed hmd run as usual. BEST EFFORT, NOT A SECURITY BOUNDARY.

Protocol: the command text on stdin; `ok` and exit 0 = nothing found; one reason line and exit 3 = deny; one reason line and exit 4 = could
not read. HMD_LOCAL_GUARD_TIMEOUT_S (default 5) bounds the run.
"""
import os
import re
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import hmd_kill_guard as kg  # noqa: E402  (the shell reader: lex, plain, skip_options, opaque, the run-time budget)

try:
    TIMEOUT_S = float(os.environ.get("HMD_LOCAL_GUARD_TIMEOUT_S", "5"))
except ValueError:
    TIMEOUT_S = 5.0

# What routes a local session's model calls (bin/lib/hmd_local_session.py sets it), and must stay as the session set it.
ROUTE_VARS = ("ANTHROPIC_BASE_URL", "ANTHROPIC_AUTH_TOKEN", "HMD_LOCAL_SESSION_URL", "HMD_LOCAL_SESSION_SETTINGS")
# Setting one of these to anything but off sends claude to another provider or endpoint.
OTHER_ROUTES = tuple("CLAUDE_CODE_USE_" + name for name in (
    "BEDROCK", "VERTEX", "FOUNDRY", "ANTHROPIC_AWS", "ANTHROPIC_GOOGLE_CLOUD", "MANTLE", "GATEWAY", "GATEWAY_AUTH")
) + ("CLAUDE_CODE_API_BASE_URL", "ANTHROPIC_UNIX_SOCKET")
OFF = ("", "0", "false")
GATE_HELPERS = frozenset(("hmd_gate_exec", "hmd_signed_exec"))
DECLARING = frozenset(("export", "declare", "typeset", "readonly"))
CLAUDE_PACKAGE = "@anthropic-ai/claude-code"

# Reasons are one-liners: the hook puts them into a JSON deny.
R_LOST = ("claude would start after this command removed or replaced what routes this local session (%s), so the models on this machine "
          "would not be the ones answering")
R_GATE = "%s would give claude another endpoint than this local session's (a copy of hmd from before local sessions points it at Anthropic)"
R_SETTINGS = "claude would be given --settings that replace what routes this local session"
R_JUDGE = "hmd-route-claude would run a judgment, which goes only to Anthropic"
U_DEEP = "shell strings nested more than %d deep, so the guard cannot read the command" % kg.MAX_DEPTH
U_TIMEOUT = "reading the command took longer than %gs (HMD_LOCAL_GUARD_TIMEOUT_S), so the guard gave up"
U_ERROR = "an internal error (%s), so the guard cannot read the command"


def is_judge(name):
    """The adjudication set of bin/lib/hmd-adjudication-set.sh; test/local-session-cloud-leak.test.sh holds the two together."""
    bare = name.rsplit(":", 1)[-1]
    return bare in ("reviewer", "verifier", "security-auditor", "incident-responder") or any(
        part in name for part in ("-review", "-audit", "-verif"))


class State(object):
    """What the command has done by the time something starts: the session's variables that no longer hold its value, the judgment
    marks set for hmd-route-claude, and the gate helper the command runs under."""

    def __init__(self, lost=(), judge=(), gate=None):
        self.lost, self.judge, self.gate = set(lost), set(judge), gate

    def copy(self):
        return State(self.lost, self.judge, self.gate)

    def lose_all(self):
        self.lost.update(ROUTE_VARS)

    def assign(self, name, value, dynamic=False):
        """`name` gets `value`, or is taken out of the environment (None)."""
        if name in ROUTE_VARS:
            if value in ("$" + name, "${" + name + "}"):
                return  # itself: whatever it already was
            if value is not None and self.is_session_value(name, value, dynamic):
                self.lost.discard(name)
            else:
                self.lost.add(name)
        elif name in OTHER_ROUTES:
            if value is not None and value.lower() not in OFF:
                self.lost.add(name)
            else:
                self.lost.discard(name)
        elif name in ("HMD_JUDGMENT", "HMD_AGENT_TYPE"):
            marks = value is not None and (value.lower() not in OFF if name == "HMD_JUDGMENT" else is_judge(value))
            if marks:
                self.judge.add(name)
            else:
                self.judge.discard(name)

    def is_session_value(self, name, value, dynamic):
        """Is this the session's own value: its gateway named by HMD_LOCAL_SESSION_URL, or written out as it is now?"""
        if name in ("ANTHROPIC_BASE_URL", "HMD_LOCAL_SESSION_URL") and value in ("$HMD_LOCAL_SESSION_URL", "${HMD_LOCAL_SESSION_URL}"):
            return "HMD_LOCAL_SESSION_URL" not in self.lost
        return not dynamic and bool(value) and value == os.environ.get(name)


class Context(object):
    def __init__(self, mentioned):
        self.mentioned, self.unread = mentioned, []  # mentioned: does the command text name one of the routing variables?


def run_env(state, args, ctx):
    """env's own words: applies -u, -i and assignments to `state` and returns the words of the command that env runs."""
    k = 0
    while k < len(args):
        word = args[k]
        text = word.text
        k += 1
        if text == "--":
            break
        if kg.ASSIGN.match(text):
            name, _, value = text.partition("=")
            state.assign(name.rstrip("+"), value, word.dynamic)
        elif text in ("-", "--ignore-environment"):
            state.lose_all()
        elif text.startswith("--"):
            name, attached, value = text.partition("=")
            if name in ("--unset", "--split-string", "--chdir"):
                if not attached and k < len(args):
                    value, k = args[k].text, k + 1
                if name == "--unset":
                    state.assign(value, None)
                elif name == "--split-string":
                    return [kg.Word(part) for part in value.split()] + args[k:]
        elif text.startswith("-"):
            for at, flag in enumerate(text[1:], 1):  # -i -0 -v are flags; -u -C -P -S take the rest of the cluster or the next word
                if flag == "i":
                    state.lose_all()
                elif flag in "uCPS":
                    value, unknown = text[at + 1:], word.dynamic
                    if not value and k < len(args):
                        value, unknown, k = args[k].text, args[k].dynamic, k + 1
                    if flag == "S":
                        return [kg.Word(part) for part in value.split()] + args[k:]
                    if flag == "u":
                        if not unknown:
                            state.assign(value, None)
                        elif ctx.mentioned:
                            state.lose_all()
                    break
        elif kg.opaque(word, command=True) and "claude" not in text.lower():
            if ctx.mentioned:  # "${unset_args[@]}": options that cannot be read, so the variables named elsewhere in the command count
                state.lose_all()
        else:
            return args[k - 1:]
    return args[k:]


def run_unset(state, args, ctx):
    functions = False
    for word in args:
        if word.text.startswith("-"):
            functions = functions or "f" in word.text
        elif functions:
            continue
        elif not word.dynamic:
            state.assign(word.text, None)
        elif ctx.mentioned:  # unset "$v" in a loop over the names
            state.lose_all()


def run_declare(state, builtin, args):
    """export / declare / typeset / readonly: NAME=value replaces; export -n and declare +x take a name out of the environment."""
    takes_out = False
    for word in args:
        text = word.text
        if text.startswith(("-", "+")):
            takes_out = takes_out or (builtin == "export" and "n" in text) or (text.startswith("+") and "x" in text)
        elif takes_out:
            state.assign(text.partition("=")[0], None)
        elif kg.ASSIGN.match(text):
            name, _, value = text.partition("=")
            state.assign(name.rstrip("+"), value, word.dynamic)


def shell_sources(cmd, rest):
    """The command texts a shell is given: its -c string, and a heredoc or here-string fed to it (as hmd_kill_guard.check_shell reads them)."""
    sources, k = list(cmd.bodies), 0
    while k < len(rest) and not rest[k].dynamic:
        text = rest[k].text
        if text == "--" or not text.startswith(("-", "+")) or text in ("-", "+"):
            break
        if text in ("-o", "+o", "-O", "+O"):
            k += 2
        elif text.startswith("-") and not text.startswith("--") and "c" in text[1:]:
            if k + 1 < len(rest) and not kg.opaque(rest[k + 1]):
                sources.append(rest[k + 1].text)
            break
        else:
            k += 1
    return sources


def keeps_environment(args):
    """Does this sudo / doas keep the caller's environment (-E, --preserve-env)? Without it the session's variables are gone."""
    for word in args:
        if not word.text.startswith("-"):
            return False
        if word.text.startswith("--preserve-env") or (not word.text.startswith("--") and "E" in word.text):
            return True
    return False


def is_claude(head, base, rest):
    """Does this command start claude? `head` is its first word, `base` that word's basename."""
    if base in ("claude", "claude.exe") or (kg.opaque(head, command=True) and "claude" in base):
        return True  # the second: "$CLAUDE_BIN", $(command -v claude); not "$HOME/.claude/hooks/x.sh", whose name is x.sh
    if base in ("npx", "bunx"):
        return any(CLAUDE_PACKAGE in word.text for word in rest)
    if base in ("npm", "pnpm", "yarn"):
        return bool(rest) and rest[0].text in ("exec", "x", "dlx") and any(CLAUDE_PACKAGE in word.text for word in rest)
    return base in ("node", "bun") and any(CLAUDE_PACKAGE + "/" in word.text for word in rest)


def sets_routes(rest):
    """--settings written inline that sets what routes the session (the contents of a settings FILE are not read)."""
    for at, word in enumerate(rest):
        value = ""
        if word.text == "--settings" and at + 1 < len(rest):
            value = rest[at + 1].text
        elif word.text.startswith("--settings="):
            value = word.text[len("--settings="):]
        if value.lstrip().startswith("{") and any(name in value for name in ROUTE_VARS + OTHER_ROUTES):
            return True
    return False


def left_the_session(state):
    """The reason a start in this state would leave the session, or None."""
    if state.gate:
        return R_GATE % state.gate
    return R_LOST % ", ".join(sorted(state.lost)) if state.lost else None


def launch_reason(head, base, rest, state):
    """The reason this command, run in `state`, must be refused, or None."""
    if is_claude(head, base, rest):
        return left_the_session(state) or (R_SETTINGS if sets_routes(rest) else None)
    if base == "hmd-route-claude" and not (rest and rest[0].text == "--print-endpoint"):
        return left_the_session(state) or (R_JUDGE if state.judge else None)
    if base in ("hmd", "heimdall", "heimdall-route") and any(
            word.text.endswith(("claude", "claude-code")) and "/" not in word.text for word in rest):
        return left_the_session(state)
    return None


def check(cmd, state, depth, ctx):
    """One simple command: what it changes in `state`, and the reason to refuse it or None."""
    args, assigned = kg.plain(cmd.words), []
    while args:
        if kg.ASSIGN.match(args[0].text):
            assigned.append(args[0])
        elif args[0].dynamic or args[0].text not in kg.RESERVED:
            break
        args = args[1:]
    here = state.copy() if args else state  # a bare assignment stays in the shell; one before a command is that command's alone
    for word in assigned:
        name, _, value = word.text.partition("=")
        here.assign(name.rstrip("+"), value, word.dynamic)
    while args:  # wrapper commands and the gate helpers run the words that follow their own
        base = os.path.basename(args[0].text).lower()
        if base in GATE_HELPERS:
            here.gate, args = base, args[1:]
        elif args[0].dynamic or not (base in kg.WRAPPERS or base == "gtimeout"):
            break
        elif base == "env":
            args = run_env(here, args[1:], ctx)
        elif base == "command" and len(args) > 1 and kg.LOOKUP.match(args[1].text):
            return None  # `command -v claude` only looks the name up
        else:
            if (base in ("sudo", "doas") and not keeps_environment(args[1:])) or (
                    base == "exec" and len(args) > 1 and args[1].text.startswith("-") and "c" in args[1].text):
                here.lose_all()
            args = kg.skip_options("timeout" if base == "gtimeout" else base, args[1:])
    if not args:
        return None
    head, rest = args[0], args[1:]
    base = os.path.basename(head.text).lower()
    if base == "unset":
        run_unset(state, rest, ctx)
    elif base in DECLARING:
        run_declare(state, base, rest)
    elif base == "eval":  # runs in this shell, so what it changes stays
        why = analyze(" ".join(word.text for word in rest), here, depth + 1, ctx)
        state.lost.update(here.lost)
        state.judge.update(here.judge)
        return why
    elif base in kg.SHELLS:
        for source in shell_sources(cmd, rest):
            why = analyze(source, here.copy(), depth + 1, ctx)
            if why:
                return why
    elif head.dynamic or base not in kg.SKIPPED:
        return launch_reason(head, base, rest, here)
    return None


def analyze(text, state, depth, ctx):
    """The reason this command text must be refused, or None. Whatever could not be read is noted in ctx.unread."""
    if depth > kg.MAX_DEPTH:
        ctx.unread.append(U_DEEP)
        return None
    cmds, unparsed = kg.lex(text)
    if unparsed:
        ctx.unread.append(unparsed)
    for cmd in cmds:
        why = check(cmd, state, depth, ctx)
        if why:
            return why
    return None


def verdict(text):
    """(the reason to deny or None, the reason it could not be read or None): something found wins over something not read."""
    bare = re.sub(r"[\\'\"]", "", text)
    ctx = Context(any(name in bare for name in ROUTE_VARS + OTHER_ROUTES))
    why = analyze(text, State(), 0, ctx)
    return why, (ctx.unread[0] if ctx.unread else None)


def main():
    why = unread = None
    try:
        kg.arm(TIMEOUT_S)
        why, unread = verdict(sys.stdin.buffer.read().decode("utf-8", "replace"))
    except kg.GuardTimeout:
        unread = U_TIMEOUT % TIMEOUT_S
    except Exception as exc:  # a command this could not read is one it cannot judge: say so (the hook warns and allows)
        unread = U_ERROR % type(exc).__name__
    kg.arm(0)
    if why:
        sys.stdout.write(why + "\n")
        return 3
    if unread:
        sys.stdout.write(unread + "\n")
        return 4
    sys.stdout.write("ok\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
