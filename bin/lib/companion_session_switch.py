#!/usr/bin/env python3
"""companion_session_switch.py -- the phone side of switching the model or AI of a running hmd session
(docs/superpowers/specs/2026-12-29-phone-model-ai-switch.md, sections 4.3, 5 and 6). Python 3.9+, stdlib.

Registered into bin/lib/companion_ui_controls.py by its register_actions(kit) hook as `session-switch` (class risky-write):
    {"action": "session-switch", "params": {"choice": "<id>", "confirm"?: true, "rid"?: "..."}}
    ack ok  {"id": "w-<8 hex>", "result": {"choice": ..., "effective": "at-idle" | "next-request"}}; detail unchanged | cancelled

Every rule of a switch -- the choices, availability, consent, confirm, the request file, the signal -- is
bin/lib/hmd_session_switch.py's (check_request, submit, build_state). Here is only the dispatcher's side of it.

ORDER of refusals (section 5.2): controls-off and bad-params (the dispatcher), then what the request itself meets --
check_request, run as the dispatcher's `precheck`: unsupervised | multiple-sessions | backend-unsupported, unknown-id,
choice-unavailable, not-allowed, confirm-required, switch-in-progress -- then rate-limited (RATE, on top of the overall budget; a
command refused before it spends none of it), then unavailable, write-failed, timeout.

SIGNAL: submit() sends the launcher one SIGUSR1; while the request stays unacknowledged it is sent again every RESEND_S
(section 5.5), by a daemon thread that ends with the request or the launcher.

STATE: `ai_switch` (section 5.3) is state(); the capability `switch-v1` (CAP) is listed only by a frame whose block says
supported (switchable()), and `session-switch` is in controls.actions only then.
"""
import os
import sys
import threading
import time
from importlib.util import module_from_spec, spec_from_file_location

HERE = os.path.dirname(os.path.realpath(__file__))


def _load(name):
    spec = spec_from_file_location(name, os.path.join(HERE, name + ".py"))
    module = module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


SWITCH = _load("hmd_session_switch")  # one that cannot load leaves the action, the block and the capability out
CAP = SWITCH.CAP
RATE = ((3, 3 / 60.0), (10, 10 / 3600.0))  # (burst, per second): 3 a minute, 10 an hour
RESEND_S = 5.0

_STATES = {}  # root -> (switch.rev stamp, block)
_WARNED = set()


def _warn(what, exc):
    """One stderr line per kind of fault: the type only, a message could hold what was sent."""
    kind = (what, type(exc).__name__)
    if kind not in _WARNED:
        _WARNED.add(kind)
        sys.stderr.write("companion_session_switch: %s failed (%s)\n" % kind)


# -- the action ----------------------------------------------------------------------------------------------------------------
def parse_params(body):
    choice, confirm = body["choice"], body.get("confirm", False)
    if not (isinstance(choice, str) and isinstance(confirm, bool)):
        raise ValueError("choice is a string, confirm a boolean")
    return {"choice": choice, "confirm": confirm}


def audit_params(fields):
    """Only a choice of the closed table is ever written: a phone's other strings are not."""
    named = {"choice": fields["choice"]} if fields["choice"] in SWITCH.CHOICE_IDS else {}
    return dict(named, confirm=fields["confirm"])


def precheck(root, fields, ctx=None):
    """The refusal the request meets before anything is written or charged, else None."""
    try:
        return SWITCH.check_request(SWITCH.build_state(root), fields["choice"], fields["confirm"])
    except Exception as exc:
        _warn("the check", exc)
        return "unavailable"


def _resend(pid, request_id):
    until = time.monotonic() + SWITCH.REQUEST_TTL
    while time.monotonic() < until:
        time.sleep(RESEND_S)
        if SWITCH.process_start(pid) is None or SWITCH.acknowledged(pid, request_id):
            return
        record = SWITCH.read_record(pid)  # None while it re-execs: keep waiting
        if record:
            SWITCH.signal_supervisor(record)


def _follow(root, request_id):
    record, _reason = SWITCH.discover(root)
    if record:
        threading.Thread(target=_resend, args=(record["pid"], request_id), name="session-switch-resend", daemon=True).start()


def handle(root, fields, ctx=None):
    if ctx is not None and time.monotonic() >= ctx.deadline:
        return False, "timeout", {}
    try:
        answer = SWITCH.submit(root, fields["choice"], confirm=fields["confirm"])
    except SWITCH.Refused as exc:
        return False, exc.code, {}
    except Exception as exc:
        _warn("the request", exc)
        return False, "unavailable", {}
    if answer["detail"] != "unchanged":  # something was written for the launcher to take
        _follow(root, answer["id"])
    return True, answer["detail"], {"id": answer["id"], "result": {"choice": answer["choice"], "effective": answer["effective"]}}


def register_actions(kit):
    """Called by companion_ui_controls at import with its registration kit: puts `session-switch` on the allowlist."""
    def fields(body):
        try:
            return parse_params(body)
        except ValueError:
            raise kit.Refusal("bad-params")

    kit.register_action(SWITCH.ACTION, cls=kit.CLASS_RISKY_WRITE, handler=handle, required=("choice",), optional=("confirm",),
                        fields=fields, audit=audit_params, rate=RATE, usable=usable, policy={"precheck": precheck})


# -- the state slice -----------------------------------------------------------------------------------------------------------
def _stamp(root):
    try:
        info = os.stat(os.path.join(root, SWITCH.REV_REL))
    except OSError:
        return None
    return info.st_mtime_ns, info.st_size, info.st_ino


def state(root, cached=False):
    """The `ai_switch` block of `root`, or None when it cannot be told and never could (the key is then absent). `cached` -- a
    partial pass of the ui -- serves the last answer while switch.rev has not moved: build_state spawns ps and probes the
    local server, and the ui's warmer refreshes it every poll period."""
    stamp, held = _stamp(root), _STATES.get(root)
    if cached and held and held[0] == stamp:
        return held[1]
    try:
        block = SWITCH.build_state(root)
    except Exception as exc:
        _warn("the state", exc)
        block = held[1] if held else None  # the last good answer: an absent key reads as "this laptop is too old"
    _STATES[root] = (stamp, block)
    return block


def usable(root):
    block = state(root, cached=True)
    return bool(block) and block["supported"]


def switchable(frame_state):
    """True when this state frame says the session can be switched: what `switch-v1` is listed by (section 5.1)."""
    block = frame_state.get("ai_switch") if isinstance(frame_state, dict) else None
    return isinstance(block, dict) and block.get("supported") is True
