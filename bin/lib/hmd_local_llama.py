#!/usr/bin/env python3
"""Configuration and the loopback-only HTTP client of `hmd local` (llama.cpp llama-server, router mode). Python 3.7+, stdlib only.

local means local: base_url must be an http URL whose every address is loopback, the connection is made to that address (never through a
proxy, never following a redirect), and nothing here has a second destination to fall back to.
"""
import collections
import http.client
import ipaddress
import json
import os
import socket
from urllib.parse import urlsplit

# The default strategy when local.json names none. Change this one line to change it. waterfall since 2026-12-30: as accurate as
# ensemble on 42 questions and faster.
DEFAULT_STRATEGY = "waterfall"
STRATEGIES = ("ensemble", "route", "fast", "strong", "waterfall")
ROLE_NAMES = ("fast", "strong", "judge")
PROMPTS = ("full", "lean")
CHECKS = ("off", "text", "stop")
DEFAULT_BASE_URL = "http://127.0.0.1:8080"
DEFAULT_ROLES = {"fast": "qwen", "strong": "muse", "judge": "decide"}
DEFAULT_THRESHOLD = 0.5
DEFAULT_FIRST_TOKEN_SECONDS = 300  # a model with no first token by then has failed: the other one takes over
DEFAULT_JUDGE_SECONDS = 30  # a judge slower than this is carried on without

GENERATE_TIMEOUT = 1800
LIST_TIMEOUT = 10

Target = collections.namedtuple("Target", "addresses port netloc prefix")


class LocalError(Exception):
    """Something the caller is told about: an HTTP status and an Anthropic error type travel with the message."""

    def __init__(self, message, status=502, kind="api_error"):
        Exception.__init__(self, message)
        self.message = message
        self.status = status
        self.kind = kind


class ServerDown(LocalError):
    """Nothing could be connected to. `refused`: every address refused the connection, so nothing is listening there."""

    def __init__(self, message, refused):
        LocalError.__init__(self, message)
        self.refused = refused


class ContextOverflow(LocalError):
    """The request does not fit the model's context window."""

    def __init__(self, message, prompt_tokens, ctx):
        LocalError.__init__(self, message, 400, "invalid_request_error")
        self.prompt_tokens = prompt_tokens
        self.ctx = ctx


def config_path():
    home = os.environ.get("HEIMDALL_HOME") or os.path.join(os.path.expanduser("~"), ".heimdall")
    return os.path.join(home, "local.json")


def load_config(path=None):
    """local.json merged over the documented defaults. A file that cannot be understood is an error, never silently ignored."""
    path = path or config_path()
    config = {"base_url": DEFAULT_BASE_URL, "roles": dict(DEFAULT_ROLES), "threshold": DEFAULT_THRESHOLD, "strategy": DEFAULT_STRATEGY,
              "serve": None, "first_token_seconds": DEFAULT_FIRST_TOKEN_SECONDS, "judge_seconds": DEFAULT_JUDGE_SECONDS,
              "consult_on_repeat": False, "prompt": "full", "consult": False, "check": "off"}
    try:
        with open(path, "r", encoding="utf-8") as handle:
            data = json.load(handle)
    except FileNotFoundError:
        return config
    except (OSError, ValueError) as exc:
        raise LocalError("cannot read %s: %s" % (path, exc), 500)
    bad = _config_problem(data, config)
    if bad:
        raise LocalError("%s: %s" % (path, bad), 500)
    config.update({key: value for key, value in data.items() if key != "roles"})
    config["roles"].update(data.get("roles", {}))
    return config


def prompt_profile(config, env=None):
    """Which prompt a session gets: HMD_LOCAL_PROMPT, else "prompt" of local.json. Neither profile is an error, never silently the other one."""
    chosen = (os.environ if env is None else env).get("HMD_LOCAL_PROMPT") or config["prompt"]
    if chosen not in PROMPTS:
        raise LocalError("HMD_LOCAL_PROMPT must be one of %s, not %r" % (", ".join(PROMPTS), chosen), 500)
    return chosen


def _config_problem(data, config):
    if not isinstance(data, dict):
        return "the top level must be an object"
    unknown = sorted(set(data) - set(config))
    if unknown:
        return "unknown key(s) %s (known: %s)" % (", ".join(unknown), ", ".join(sorted(config)))
    if "base_url" in data and not (isinstance(data["base_url"], str) and data["base_url"]):
        return "base_url must be a non-empty string"
    roles = data.get("roles", {})
    if not isinstance(roles, dict) or set(roles) - set(ROLE_NAMES):
        return "roles must be an object with the keys %s" % ", ".join(ROLE_NAMES)
    if not all(isinstance(name, str) and name for name in roles.values()):
        return "every role must name a model"
    threshold = data.get("threshold", DEFAULT_THRESHOLD)
    if isinstance(threshold, bool) or not isinstance(threshold, (int, float)) or not 0 <= threshold <= 1:
        return "threshold must be a number from 0 to 1"
    if data.get("strategy", DEFAULT_STRATEGY) not in STRATEGIES:
        return "strategy must be one of %s" % ", ".join(STRATEGIES)
    for name in ("first_token_seconds", "judge_seconds"):
        seconds = data.get(name, 1)
        if isinstance(seconds, bool) or not isinstance(seconds, (int, float)) or not seconds > 0:
            return "%s must be a number of seconds above 0" % name
    if not isinstance(data.get("consult_on_repeat", False), bool):
        return "consult_on_repeat must be true or false"
    if data.get("prompt", "full") not in PROMPTS:
        return "prompt must be one of %s" % ", ".join(PROMPTS)
    if not isinstance(data.get("consult", False), bool):
        return "consult must be true or false"
    if data.get("check", "off") not in CHECKS:
        return "check must be one of %s" % ", ".join(CHECKS)
    serve = data.get("serve")
    if "serve" in data and not (isinstance(serve, list) and serve and all(isinstance(item, str) for item in serve) and serve[0]):
        return "serve must be a non-empty list of strings: a command and its arguments, run without a shell"
    return None


def _is_loopback(address):
    try:
        return ipaddress.ip_address(address).is_loopback
    except ValueError:
        return False


def loopback_target(base_url):
    """Where to connect for base_url, or LocalError when it is not an http URL of a server on this machine."""
    refused = "base_url %r refused: it must be an http:// URL of a server on this machine (loopback only); local requests never leave it" % base_url
    try:
        parts = urlsplit(base_url)
        port = parts.port or 80
    except ValueError:
        raise LocalError(refused, 500)
    if parts.scheme != "http" or not parts.hostname or parts.username is not None or parts.password is not None or parts.query or parts.fragment:
        raise LocalError(refused, 500)
    try:
        found = socket.getaddrinfo(parts.hostname, port, 0, socket.SOCK_STREAM)
    except (OSError, UnicodeError) as exc:
        raise LocalError("%s (cannot resolve %r: %s)" % (refused, parts.hostname, exc), 500)
    addresses = sorted({entry[4][0] for entry in found}, key=lambda address: (":" in address, address))
    if not addresses or not all(_is_loopback(address) for address in addresses):
        raise LocalError(refused, 500)
    return Target(addresses, port, parts.netloc, parts.path.rstrip("/"))


def _upstream_error(status, raw):
    message, kind, detail = "", "", {}
    try:
        detail = json.loads(raw.decode("utf-8", "replace"))["error"]
        message, kind = str(detail.get("message") or ""), str(detail.get("type") or "")
    except (ValueError, KeyError, TypeError, AttributeError):
        message = raw.decode("utf-8", "replace")[:300]
    message = message or "local server answered HTTP %d" % status
    if kind == "exceed_context_size_error":
        return ContextOverflow(message, detail.get("n_prompt_tokens") or 0, detail.get("n_ctx") or 0)
    if status == 400:
        return LocalError(message, 400, "invalid_request_error")
    if status == 503:
        return LocalError(message, 503, "overloaded_error")
    return LocalError(message, 502)


def _number(args, names):
    """The positive number given to one of the flags `names` in an argument list; None when there is none."""
    for index, item in enumerate(args):
        value = None
        if item in names and index + 1 < len(args):
            value = args[index + 1]
        elif isinstance(item, str) and "=" in item and item.split("=", 1)[0] in names:
            value = item.split("=", 1)[1]
        if value is not None and str(value).isdigit() and int(value) > 0:
            return int(value)
    return None


def _context_size(args):
    """The tokens one request can hold, from the router's rendered argument list: --ctx-size, split between the --parallel slots unless
    the KV buffer is unified. None when the list does not say."""
    args = args or []
    total = _number(args, ("--ctx-size", "-c"))
    unified = [item for item in args if item in ("--kv-unified", "-kvu", "--no-kv-unified", "-no-kvu")]
    if total is None or (unified and unified[-1] in ("--kv-unified", "-kvu")):
        return total
    return total // (_number(args, ("--parallel", "-np")) or 1)


class Llama(object):
    """One llama-server. Every method raises LocalError with a message a person can act on."""

    def __init__(self, base_url):
        self.base_url = base_url
        self.target = loopback_target(base_url)
        self.broken = set()  # models that failed to load: models() leaves them out
        self.judge_timeout = DEFAULT_JUDGE_SECONDS

    def _open(self, method, path, payload, timeout, stop=None):
        body = None if payload is None else json.dumps(payload).encode("utf-8")
        headers = {"Host": self.target.netloc, "Content-Type": "application/json"}
        failure, refused = None, True
        for address in self.target.addresses:
            connection = http.client.HTTPConnection(address, self.target.port, timeout=timeout)
            try:
                connection.connect()
                connection.hmd_sock = connection.sock  # http.client drops its own reference, the stream reader still needs the timeout
                if stop is not None:
                    stop.add(connection.hmd_sock)
            except OSError as exc:
                failure = exc
                refused = refused and isinstance(exc, ConnectionRefusedError)
                connection.close()
                continue
            try:
                connection.request(method, self.target.prefix + path, body=body, headers=headers)
                response = connection.getresponse()
                if response.status >= 300:
                    error = _upstream_error(response.status, response.read())
                    connection.close()
                    raise error
                return response, connection
            except socket.timeout:
                connection.close()
                raise LocalError("no answer from local server %s within %gs" % (self.base_url, timeout))
            except (OSError, http.client.HTTPException) as exc:
                connection.close()
                raise LocalError("local server %s stopped answering: %s" % (self.base_url, exc))
        raise ServerDown("local server %s is not answering (%s); start llama-server, or set base_url in %s. Nothing was sent anywhere else."
                         % (self.base_url, failure, config_path()), refused)

    def _json(self, method, path, payload, timeout):
        response, connection = self._open(method, path, payload, timeout)
        try:
            answer = json.loads(response.read().decode("utf-8"))
        except (OSError, ValueError, http.client.HTTPException) as exc:
            raise LocalError("unreadable answer from %s%s: %s" % (self.base_url, path, exc))
        finally:
            connection.close()
        if not isinstance(answer, dict):
            raise LocalError("unreadable answer from %s%s: not a JSON object" % (self.base_url, path))
        return answer

    def states(self):
        """{model id: its status object ({} when the server gives none)} for every model the server offers. Loads nothing."""
        listing = self._json("GET", "/v1/models", None, LIST_TIMEOUT)
        entries = listing.get("data")
        if not isinstance(entries, list):
            raise LocalError("%s/v1/models did not list models: is it llama-server in router mode?" % self.base_url)
        return {entry["id"]: entry["status"] if isinstance(entry.get("status"), dict) else {}
                for entry in entries if isinstance(entry, dict) and isinstance(entry.get("id"), str)}

    def models(self):
        """{model id: its context size or None} for every model the server offers, those that failed to load left out. Loads nothing."""
        return {model: _context_size(status.get("args")) for model, status in self.states().items() if model not in self.broken}

    def load(self, model):
        """Ask a router-mode server to load `model`. It answers at once and loads in the background: states() tells how it went."""
        self._json("POST", "/models/load", {"model": model}, LIST_TIMEOUT)

    def message(self, payload, path="/v1/messages"):
        return self._json("POST", path, payload, GENERATE_TIMEOUT)

    def stream(self, payload, timeout=GENERATE_TIMEOUT, stop=None):
        """(response, connection) of a server-sent-event answer; the caller reads it and closes both. `stop.add` gets its socket."""
        return self._open("POST", "/v1/messages", payload, timeout, stop)

    def noul(self, model, key, question, state):
        """The decision model's probability that the answer to `question` about `state` is yes."""
        payload = {"model": model, "state": state, "questions": {key: {"type": "noul", "instructions": question}}}
        answer = self._json("POST", "/v1/systemone", payload, self.judge_timeout)
        try:
            value = answer["answers"][key]["noul"]
        except (KeyError, TypeError):
            raise LocalError("the decision model %s returned no answer" % model)
        if isinstance(value, bool) or not isinstance(value, (int, float)):
            raise LocalError("the decision model %s returned a non-number" % model)
        return float(value)
