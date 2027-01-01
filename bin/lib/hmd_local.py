#!/usr/bin/env python3
"""heimdall-local -- answer with models served on this machine (llama.cpp llama-server, router mode). Nothing goes anywhere else.

Usage:
  heimdall-local [ask] PROMPT...      print one answer (piped or redirected input is appended; with no PROMPT it is the prompt)
  heimdall-local ask --strong PROMPT  the same from the strong model alone, whatever the strategy is
  heimdall-local status               the server, its models, the strategy; starts nothing
  heimdall-local run -- CMD ARGS...   run CMD (claude) against a loopback gateway that lives as long as CMD does; refuses to
                                      start it when nothing could answer
  heimdall-local start                start the model server if it is down (config "serve") and load its models
  heimdall-local stop                 stop the server hmd started; refuses when the pid is no longer that process
  heimdall-local -h | --help

CONFIG  $HEIMDALL_HOME/local.json (default ~/.heimdall/local.json); every key is optional:
  {"base_url": "http://127.0.0.1:8080", "roles": {"fast": "qwen", "strong": "muse", "judge": "decide"},
   "threshold": 0.5, "strategy": "waterfall", "first_token_seconds": 300, "judge_seconds": 30, "consult_on_repeat": false,
   "prompt": "lean", "consult": false}
  base_url must be an http URL on this machine. strategy: waterfall (default: the fast model answers at low effort, and the answer
  stands unless it is empty, cut off (at 12288 tokens at the latest), looping, a refusal, wrong in its own arithmetic, or judged
  inconsistent; then the strong model answers at high effort) | ensemble (judge; hard requests to fast AND strong, the strong one
  settles a disagreement) | route (judge picks one) | fast | strong. Requests with tools always go to one model, the same one for a
  conversation (waterfall: the fast one). A request too long for the strong model goes to the fast one. A strategy named here is kept.
  Measured 2026-12-30: waterfall and ensemble were both right on 42 of 42 questions and waterfall was faster; 42 questions, one run
  each, no coding tasks, and 26 of them had been seen while its arithmetic check was written.
  prompt: what a session (hmd via local) tells the model. lean (default): a first request of about 5,000 tokens, written for one model that
  does the work itself and lists the edge cases before it edits; no subagents, no skills list (a /command you type works), no MCP servers,
  and the superpowers plugin is off. In a repository you trust (hmd trust) it gets the index of the notes cloud sessions keep
  (.claude/agent-memory/hmd-heimdall/MEMORY.md, up to about 1,500 tokens more), marked as project notes. It is not asked to set a /goal
  again. full: what a cloud session gets, about 37,000 tokens, written for an orchestrator with parallel agents.
  hmd's hooks and guards are the same in both. HMD_LOCAL_PROMPT=lean|full overrides it. Measured 2026-12-30 with the fast model on 8 coding
  tasks, twice each: lean passed 15 of 16, median 82 s; full 10 of 16, 365 s (one model, few tasks, a busy machine).
  consult (lean only, default false): tell the model it may ask the strong model once when a test still fails after its second fix.

FAILOVER  In every strategy, a model that errors, hangs, gives no first token within first_token_seconds, is unloaded or crashes,
  answers nothing, or sends a tool call that cannot run is replaced by the other one, once per request, when the request fits it;
  the takeover is noted on stderr (in a session: after claude exits). The model asked last is not timed: a server busy elsewhere
  makes a request slow, not failed. When the other one cannot take the request (a session with the full prompt does not fit a 32K
  model), the reply is passed on as it comes, untimed and unchecked; when it takes over and does no better, the first reply is
  passed on as it came. Time spent queued behind your own requests is not counted. A tool session's text and tool input are held
  until 240 characters have arrived, so that a bad call after a short preamble can still be replaced; thinking is shown at once,
  and once anything has been shown nothing is replaced (a stream that breaks then is reported as an error). A client that goes
  away stops the model at once. A pinned conversation returns to its model at the next request. A server that is down is not
  failed over: both models are on it, and nothing goes to the cloud. The judge being down or slower than judge_seconds is carried
  on without. consult_on_repeat (default false): when a tool result fails for the third time (same call or same error), the strong
  model is asked once, briefly, and its advice goes with the request.

STARTING  "serve" (optional, no default): a command that runs the server in the foreground, as a list of strings, run without a shell,
  e.g. {"serve": ["/path/to/bin/serve"]}. Used only when base_url refuses the connection: ask, run (hmd via local) and start then run it
  from $HEIMDALL_HOME, detached, so it outlives the session and Ctrl-C in it, without the cloud credentials of the environment, its
  output appended to $HEIMDALL_HOME/logs/local-server.log. Commands started together start one server. If it exits, or does not answer
  within 2 minutes, the command fails and shows the log. run and start then load the judge, fast and strong models (POST /models/load,
  router mode), also into a server that was already up; one that fails is named and the session goes on if fast or strong loaded. A
  one-off question only needs the server to answer. Progress goes to stderr.

SERVER  llama-server in router mode, serving the three models. Give the judge ubatch-size 8192 (and batch-size 8192): the default
  of 512 tokens rejects longer judge inputs, and then a prompt counts as hard and two drafts as disagreeing (waterfall: the answer
  stands). --models-max 3 keeps all three loaded; with fewer, models are reloaded between calls. For sessions give the fast model
  ctx-size 131072 or more: hmd's own full prompt takes about 37,000 tokens, and Claude Code does not compact below 100,000. With
  --parallel N each request gets ctx-size/N unless --kv-unified. Set cache-ram too: it defaults to 8192 MiB per model.

LOCAL SESSION (hmd via local, or local as the backend)
  claude talks to a gateway on 127.0.0.1 with a token made for that session. base_url must be loopback, nothing falls back to a cloud
  endpoint, no prompt is logged. This covers model calls only: tools that use the network, and other plugins that call a model on
  their own (claude-mem), are not covered.
  hmd subcommands that would start a model past the gateway, or send a credential, are refused on the local backend and inside a
  local session: queue drain, rr, connect, caveman-eval refresh, route (except claude inside a session), wrap (except claude),
  agy-sidecar daemon and app remote-login on. Run them with hmd via claude-code, outside the session.
  Inside a session every other hmd launch stays local, and hmd route claude passes the session's --settings file on.
  Phone pairing works (hmd app, ui, dash and the pairing window a session opens), and messages from the phone reach the session.
  Pairing does use the network. What passes between this laptop and the phone goes through the hmd relay end-to-end encrypted (or
  over Tailscale); the relay itself is given your GitHub token (gh auth token) to prove the account, when a pairing code is
  registered and on hmd app identity revoke. No model call goes there: a quick ask
  or a dashboard request from the phone is answered by the local models behind a gateway of its own, or fails and says so in the
  log -- while local is the backend or a local session runs in that repo. Pairing started inside a local session stays that way
  until hmd app connect is run again outside one. Remote launch from the phone is not built: it starts nothing.
  Judgment is never rerouted and never runs on local models, so in a local session: reviewer, verifier, security-auditor and
  incident-responder subagents are refused by hmd's spawn guard, headless judgment (hmd-route-claude) refuses, goal mode stays off and
  the issue-loop fix child is not started. Run reviews from a session that is not local. A model call made
  through hmd_gate_exec gets a dead loopback address and fails; gates that call no model run as usual.

EXIT  0 ok | 1 the server or its models cannot answer | 2 bad usage or config | 130 Ctrl-C | run: CMD's own status
"""
import os
import shlex
import stat
import sys

sys.path.insert(0, os.path.dirname(os.path.realpath(__file__)))

import hmd_local_server
import hmd_local_session
from hmd_local_llama import Llama, LocalError, config_path, load_config, prompt_profile
from hmd_local_strategy import Engine, answer_text

CLI_MAX_TOKENS = 16384  # right answers of 9677 tokens have been measured: 8192 cut them off


def _say(line):
    sys.stderr.write("hmd local: %s\n" % line)


def _build():
    config = load_config()
    return config, Engine(config, Llama(config["base_url"]))


def _stdin_extra(have_prompt):
    """Standard input when it is meant for us: all of a non-terminal when there is no prompt, else only a real pipe or file."""
    if sys.stdin is None or sys.stdin.isatty():
        return ""
    if have_prompt:
        mode = os.fstat(sys.stdin.fileno()).st_mode
        if not (stat.S_ISFIFO(mode) or stat.S_ISREG(mode)):
            return ""
    return sys.stdin.read()


def ask(words):
    strong = words[:1] == ["--strong"]
    prompt = " ".join(words[1:] if strong else words)
    extra = _stdin_extra(bool(prompt))
    if extra.strip():
        prompt = "%s\n\n%s" % (prompt, extra) if prompt else extra
    if not prompt.strip():
        _say("nothing to ask: give a prompt as an argument or on standard input")
        return 2
    config, engine = _build()
    hmd_local_server.ready(config, engine.client)  # starts the server when it is down
    notes = []
    body = {"max_tokens": CLI_MAX_TOKENS, "messages": [{"role": "user", "content": prompt}]}
    if strong:
        config["strategy"] = "strong"
        os.environ.pop("HMD_LOCAL_STRATEGY_FILE", None)  # asked inside a session: its own choice of model is not for this question
        body["extra_params"] = {"chat_template_kwargs": {"reasoning_effort": "high"}}
    try:
        _, message = engine.handle(body, False, notes)
    finally:
        for note in notes:
            _say(note)
    text = answer_text(message)
    if not text:
        _say("the model gave no answer text (stop reason %r)" % message.get("stop_reason"))
        return 1
    sys.stdout.write(text + "\n")
    return 0


def _role_problems(config, served):
    """(role, model, what follows from its absence) for every configured model the server does not serve."""
    effects = {"fast": "the strong model answers instead", "strong": "the fast model answers instead",
               "judge": "requests are not judged: the fast model answers"}
    return [(role, model, effects[role]) for role, model in sorted(config["roles"].items()) if model not in served]


def _usable(config, served):
    return any(config["roles"][role] in served for role in ("fast", "strong"))


def _name_problems(config, served, client):
    for role, model, effect in _role_problems(config, served):
        _say("the %s model %r %s: %s" % (role, model, "did not load" if model in client.broken else "is not served", effect))


def status(words):
    config = load_config()
    path = config_path()
    out = sys.stdout.write
    out("strategy  %s (threshold %s)\n" % (config["strategy"], config["threshold"]))
    out("prompt    %s\n" % prompt_profile(config))
    out("config    %s%s\n" % (path, "" if os.path.isfile(path) else " (not present: defaults)"))
    try:
        served = Llama(config["base_url"]).models()
    except LocalError as exc:
        out("server    %s  DOWN\n" % config["base_url"])
        command = " ".join(shlex.quote(word) for word in config["serve"] or [])
        out("serve     %s\n" % ("configured: %s (hmd local start runs it)" % command if command else "not configured"))
        _say(exc.message)
        return 1
    out("server    %s  up\n" % config["base_url"])
    for role in ("fast", "strong", "judge"):
        model = config["roles"][role]
        if model in served:
            out("%-9s %s  served%s\n" % (role, model, ", context %d" % served[model] if served[model] else ""))
        else:
            out("%-9s %s  MISSING\n" % (role, model))
    for role, model, effect in _role_problems(config, served):
        _say("the %s model %r is not served: %s" % (role, model, effect))
    return 0 if _usable(config, served) else 1


def start(words):
    if words:
        _say("start takes no arguments (a question that begins with the word goes after ask: hmd local ask start ...)")
        return 2
    config, engine = _build()
    progress = hmd_local_server.Progress()
    served = hmd_local_server.ready(config, engine.client, load=True, progress=progress)
    if not _usable(config, served):
        _say("%s cannot answer with %r or %r" % (config["base_url"], config["roles"]["fast"], config["roles"]["strong"]))
        return 1
    _name_problems(config, served, engine.client)
    if not progress.said:
        _say("the model server is up and nothing needed loading")
    return 0


def stop(words):
    if words:
        _say("stop takes no arguments (a question that begins with the word goes after ask: hmd local ask stop ...)")
        return 2
    return hmd_local_server.stop(_say)


def _preflight(config, client):
    """(1, None), said, when nothing could answer a session; else 0 and the context of the model long requests go to (None: unknown). The
    server is started if it is down and its models are loaded first. A missing or failed model, or a context too small for Claude Code
    to compact in time, is named."""
    served = hmd_local_server.ready(config, client, load=True)
    if not _usable(config, served):
        _say("%s cannot answer with %r or %r" % (config["base_url"], config["roles"]["fast"], config["roles"]["strong"]))
        return 1, None
    _name_problems(config, served, client)
    model = next(config["roles"][role] for role in ("fast", "strong") if config["roles"][role] in served)
    context = served[model]
    if not context:
        _say("the server does not say how much context %r holds, so compaction cannot be set and a long session can fill it "
             "(give it a ctx-size)" % model)
    elif not hmd_local_session.compact_window(context):
        _say("%r holds %d tokens; below %d a long session fills it before Claude Code compacts (raise its ctx-size)"
             % (model, context, hmd_local_session.MIN_COMPACT_WINDOW + hmd_local_session.ANSWER_RESERVE))
    return 0, context


def run(words):
    command = words[1:] if words[:1] == ["--"] else words
    if not command:
        _say("run: give the command after --")
        return 2
    config, engine = _build()
    lean = {"consult": config["consult"]} if prompt_profile(config) == "lean" else None
    failed, context = _preflight(config, engine.client)
    if failed:
        return failed
    try:
        return hmd_local_session.run(engine, command, context, lean)
    except FileNotFoundError as exc:
        _say("cannot start %s: %s" % (command[0], exc))
        return 127
    finally:
        for hint in engine.hints:  # said after claude has given the terminal back
            _say(hint)


def main(argv):
    verbs = {"ask": ask, "status": status, "run": run, "start": start, "stop": stop}
    if argv[:1] in (["-h"], ["--help"], ["help"]):
        sys.stdout.write(__doc__)
        return 0
    verb, rest = (argv[0], argv[1:]) if argv and argv[0] in verbs else ("ask", argv)
    try:
        return verbs[verb](rest)
    except LocalError as exc:
        _say(exc.message)
        return 2 if exc.status == 500 else 1
    except KeyboardInterrupt:
        return 130


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
