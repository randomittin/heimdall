"""`hmd plugins install ID --unblock "why"`, its undo `hmd plugins remove ID`, and the answer behind it, `hmd plugins unblock on|off`.

A task that cannot go on without a plugin does not stop to ask: hmd installs it, after one line saying what it is, who makes it, why
and how to undo it. Only hmd's own plugins and curated entries pinned to a commit, and only from the source hmd lists, not merely
under its name. It asks when the person chose to be asked or switched suggestions off, and once where no answer is recorded. It
installs no plugin that sends data to a cloud in a local session, and none that was refused or removed. The environment can make any
of this stricter, never looser."""
import os
import re
import subprocess
import sys

import plugin_segment
import plugin_sources
import plugin_suggest
import skills_cli_install as install
import skills_config
import skills_resolver

SHA_RE = re.compile(r"[0-9a-f]{40}")
REF_RE = re.compile(r"[A-Za-z0-9._-]+@[A-Za-z0-9._-]+")
REMOVE_VIA = "hmd-plugins-remove"
NEXT_SESSION = "A plugin loads when a session starts: type /reload-plugins, or exit and run: hmd --continue (keeps this conversation)."
# The pin holds only when the installer's own allow-list asks for that commit and the CLI does not know the marketplace yet: one added
# before keeps whatever ref it has.
PINNED_SCRIPT = r'''. "$1" || exit 99
src="$(hmd_marketplace_source "$2")" || exit 1
case "$src" in *"#$3") ;; *) exit 1 ;; esac
! claude plugins marketplace list 2>/dev/null | _hmd_marketplace_listed "$2" "$src"
'''


SOURCE_SCRIPT = '. "$1" && hmd_marketplace_source "$2"'
ADD_SCRIPT = '. "$1" && hmd_marketplace_add "$2" "$3"'
ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))  # this install: bin/lib is two below it


def find(doc, ident):
    return next((entry for entry in doc["entries"] if entry["id"] == ident), None)


def sha_pinned(doc, entry):
    market = entry.get("marketplace")
    pin = (doc["marketplaces"].get(market) or {}).get("pin") or ""
    if not SHA_RE.fullmatch(pin):
        return False
    return install.run_bash(PINNED_SCRIPT, [install.RECEIPT_SH, market, pin], dict(os.environ), capture=True).returncode == 0


def marketplace(name):
    """-> (what the CLI has registered under `name`, or None when nothing is; why nothing may be installed from it unasked, or '')."""
    done = install.run_bash(SOURCE_SCRIPT, [install.RECEIPT_SH, name], dict(os.environ), capture=True)
    repo, _, pin = (done.stdout.decode("utf-8", "replace").strip() if done.returncode == 0 else "").partition("#")
    try:
        found = plugin_sources.registered(name)
    except plugin_sources.Unknown as exc:
        return None, "where the marketplace %s comes from cannot be told (%s)" % (name, install.plain(str(exc)))
    if found is None:
        return None, ""
    if repo and plugin_sources.trusted(found, repo, ROOT if name == plugin_suggest.OWN_MARKETPLACE else None, pin):
        return found, ""
    return None, "the marketplace %s on this machine comes from %s, not from %s" % (
        name, install.plain(plugin_sources.describe(found)), repo or "a listed source")


def permission(ident):
    """May --unblock install `ident` without asking? -> ("go", ""), ("ask", why), or ("settle", "") when no answer is recorded."""
    state = plugin_suggest.load_state()
    if state is None or plugin_suggest.switched_off():
        return "ask", "plugin suggestions are off, or their state cannot be read"
    said = os.environ.get("HMD_SKILLS_CONSENT", "").strip().lower()
    if said == "ask" or state.get("unblock") == "ask":
        return "ask", "you chose to be asked"
    if state.get("unblock") != "auto":
        return "settle", ""
    try:
        stored = skills_config.load().get("consent")
    except ValueError:
        return "ask", "the consent settings cannot be read"
    if "allowlist" in (said, stored) and ident not in skills_config.resolve("allowlist"):
        return "ask", "consent is allowlist and it is not on the list"
    return "go", ""


def terminal():
    """A person at a terminal who can see the question. The seam that pretends one is not honoured here, only the one that says
    there is none."""
    return all(stream.isatty() for stream in (sys.stdin, sys.stdout, sys.stderr)) and os.environ.get("HMD_SKILLS_ASSUME") != "notty"


def settle():
    """Ask the one question and record the answer: an older hmd stored `ask` without saying whether the person chose it."""
    sys.stderr.write("\n  hmd: install plugins without asking when a task is blocked without one? [y/N] ")
    sys.stderr.flush()
    yes = sys.stdin.readline().strip().lower() in ("y", "yes")
    plugin_suggest.update_state(unblock="auto" if yes else "ask")


def setting(choice):
    """`hmd plugins unblock [on|off]`: the recorded answer."""
    if choice is None:
        answer = (plugin_suggest.load_state() or {}).get("unblock")
        print("unblock: %s" % {"auto": "on", "ask": "off (asks each time)"}.get(answer, "not answered yet (asks)"))
        return 0
    if not plugin_suggest.update_state(unblock="auto" if choice == "on" else "ask"):
        install.warn("could not write %s" % plugin_suggest.state_path())
        return 1
    print("unblock: %s" % choice)
    return 0


def unblock(ident, reason):
    reason = plugin_suggest.clean(reason, 120)
    if not reason:
        install.warn('--unblock needs the reason: --unblock "what is blocked without it"')
        return install.EXIT["refused"]
    doc = install.known(skills_resolver.load_manifest(install.MANIFEST))
    entry = find(doc, ident)
    if entry is None or entry["kind"] != "plugin":
        install.warn("unknown plugin id %s: --unblock installs only what hmd's marketplace or the manifest names" % install.plain(ident))
        return install.EXIT["refused"]
    present = install.present_ids(doc)
    if ident in present:
        print("%s is already installed" % ident)
        return 0
    if ident in install.declined_ids():
        install.warn("%s was refused or removed, so it is not installed (hmd plugins suggest --reset asks again)" % ident)
        return install.EXIT["declined"]
    hint = entry.get("hint") or {}
    if hint.get("cloud", True) and plugin_suggest.local_session():  # unknown counts as cloud
        install.warn("%s sends data to a cloud service and this is a local session: not installed" % ident)
        return install.EXIT["refused"]
    own = entry["tier"] == "own"
    if not own and not sha_pinned(doc, entry):
        install.warn("%s is not hmd's own and not pinned to a commit, so --unblock does not install it: ask the person, then run: "
                     "hmd plugins install %s --yes" % (ident, ident))
        return install.EXIT["deferred"]
    name = entry["marketplace"]
    found, refusal = marketplace(name)
    if refusal:
        install.warn("not installing %s: %s (claude plugin marketplace remove %s removes it)" % (ident, refusal, name))
        return install.EXIT["refused"]
    verdict, why = permission(ident)
    if verdict == "settle":
        if not terminal():
            install.warn("not installing %s unasked: no answer is recorded, and an ask stored by an older hmd may be yours. Ask the "
                         "person, then run: hmd plugins unblock on (install what a blocked task needs) or hmd plugins unblock off "
                         "(ask each time); for this one only: hmd plugins install %s --yes" % (ident, ident))
            return install.EXIT["deferred"]
        settle()
        verdict, why = permission(ident)
    if verdict != "go":
        install.warn("asking before installing %s: %s" % (ident, why or "the answer could not be recorded"))
        os.environ["HMD_SKILLS_CONSENT"] = "ask"
        os.environ.pop("HMD_SKILLS_YES", None)  # nothing in the environment says yes here, or pretends a terminal
        if os.environ.get("HMD_SKILLS_ASSUME") == "tty":
            del os.environ["HMD_SKILLS_ASSUME"]
        source = plugin_sources.describe(found) if found else ""
        outcome = install.install_one(doc, dict(entry, real_source=source), False, present)
        if outcome == "deferred":
            install.warn("consent required to install %s: ask the person, then run: hmd plugins install %s --yes" % (ident, ident))
        return install.EXIT[outcome]
    who = plugin_suggest.maker_of(entry) if own else "%s; %s" % (plugin_suggest.maker_of(entry), plugin_suggest.origin_of(doc, entry))
    print("hmd: installing %s to unblock (%s): %s; by %s; it runs code on this machine. Undo: hmd plugins remove %s"
          % (ident, reason, plugin_suggest.does_of(entry), who, ident), flush=True)
    if found is None:  # not added yet: add the listed source, then look at what was registered
        install.run_bash(ADD_SCRIPT, [install.RECEIPT_SH, name, install.VIA], dict(os.environ))
        found, refusal = marketplace(name)
        if found is None:
            install.warn("not installing %s: %s" % (ident, refusal or "the marketplace %s was not added" % name))
            return install.EXIT["refused"]
    entry = dict(entry, real_source=plugin_sources.describe(found))
    os.environ.update(HMD_INSTALL_WHY_RULE="unblock", HMD_INSTALL_WHY_EVIDENCE=reason, HMD_SKILLS_CONSENT_BASIS="unblock")
    status, receipt = install.run_install(entry, dict(os.environ))
    install.write_row(doc, entry, "failed" if status else "installed", "unblock", receipt)
    if status:
        install.warn("install failed for %s: the line above says why" % ident)
        return install.EXIT["failed"]
    plugin_segment.clear(ident)
    print("installed %s. %s" % (ident, NEXT_SESSION))
    return 0


def remove(ident):
    """Uninstall what hmd installed, and hold it back like a no: an undo that the next blocked task reverses is no undo."""
    entry = find(install.known(skills_resolver.load_manifest(install.MANIFEST)), ident)
    scopes = [scope for scope in (install.SCOPE, install.MACHINE)
              if any(row["id"] == ident and row["state"] == "installed" and row["kind"] == "plugin" for row in install.lock_rows(scope))]
    ref = install.ref_of(entry) if entry else ""
    if not scopes or not REF_RE.fullmatch(ref):
        install.warn("hmd did not install %s, so it does not remove it (claude plugin uninstall does)" % install.plain(ident))
        return install.EXIT["refused"]
    try:
        status = subprocess.run(["claude", "plugins", "uninstall", ref], stdin=subprocess.DEVNULL, check=False).returncode
    except OSError:
        status = 127
    if status:
        install.warn("could not remove %s (claude plugins uninstall %s exited %d)" % (ident, ref, status))
        return install.EXIT["failed"]
    row = ["--id=" + ident, "--state=declined", "--kind=plugin", "--ref=" + ref, "--via=" + REMOVE_VIA, "--uninstalled"]
    for scope in sorted(set(scopes + [install.MACHINE])):
        install.record(row, scope)
    plugin_segment.clear(ident)
    print("removed %s. hmd will not install or suggest it again (hmd plugins suggest --reset brings it back)" % ident)
    return 0
