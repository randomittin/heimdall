"""`hmd plugins install ID --unblock "why"` and its undo, `hmd plugins remove ID`.

A task that cannot go on without a plugin does not stop to ask: hmd installs it, after one line saying what it is, who makes it, why
and how to undo it. Only hmd's own plugins and curated entries pinned to a commit. It asks first when the person chose to be asked or
switched suggestions off; it installs no plugin that sends data to a cloud in a local session, and none that was refused or removed."""
import os
import re
import subprocess

import plugin_segment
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


def find(doc, ident):
    return next((entry for entry in doc["entries"] if entry["id"] == ident), None)


def sha_pinned(doc, entry):
    market = entry.get("marketplace")
    pin = (doc["marketplaces"].get(market) or {}).get("pin") or ""
    if not SHA_RE.fullmatch(pin):
        return False
    return install.run_bash(PINNED_SCRIPT, [install.RECEIPT_SH, market, pin], dict(os.environ), capture=True).returncode == 0


def reason_to_ask(ident):
    """Why this install still asks first, or ''."""
    if plugin_suggest.switched_off():
        return "plugin suggestions are off"
    mode = skills_config.resolve("consent")
    said = os.environ.get("HMD_SKILLS_CONSENT", "").strip().lower() == "ask"
    if said or (mode == "ask" and (plugin_suggest.load_state() or {}).get("consent_ask") is True):
        return "you chose to be asked (consent ask)"
    if mode == "allowlist" and ident not in skills_config.resolve("allowlist"):
        return "consent is allowlist and it is not on the list"
    return ""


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
    if os.environ.get("HMD_LOCAL_SESSION_URL") and hint.get("cloud", True):  # unknown counts as cloud
        install.warn("%s sends data to a cloud service and this is a local session: not installed" % ident)
        return install.EXIT["refused"]
    own = entry["tier"] == "own"
    if not own and not sha_pinned(doc, entry):
        install.warn("%s is not hmd's own and not pinned to a commit, so --unblock does not install it: ask the person, then run: "
                     "hmd plugins install %s --yes" % (ident, ident))
        return install.EXIT["deferred"]
    asking = reason_to_ask(ident)
    if asking:
        install.warn("asking before installing %s: %s" % (ident, asking))
        os.environ["HMD_SKILLS_CONSENT"] = "ask"
        outcome = install.install_one(doc, entry, False, present)
        if outcome == "deferred":
            install.warn("consent required to install %s: ask the person, then run: hmd plugins install %s --yes" % (ident, ident))
        return install.EXIT[outcome]
    who = plugin_suggest.maker_of(entry) if own else "%s; %s" % (plugin_suggest.maker_of(entry), plugin_suggest.origin_of(doc, entry))
    print("hmd: installing %s to unblock (%s): %s; by %s; it runs code on this machine. Undo: hmd plugins remove %s"
          % (ident, reason, plugin_suggest.does_of(entry), who, ident), flush=True)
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
