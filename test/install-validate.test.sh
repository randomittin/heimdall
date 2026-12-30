#!/usr/bin/env bash
#
# install-validate.test.sh — acceptance harness for the POST-INSTALL VALIDATION GATE
# (bin/heimdall-doctor-install) and install.sh's ready-gate + headless first-run verify.
#
# WHAT IT PROVES (RJ's directive: a fresh install must never leave the dev in a
# silently-broken state, and CC must not run interactively before validation passes):
#
#   HARNESS (bin/heimdall-doctor-install) — RED without a fix, GREEN with one:
#     A. GREEN            — every part healthy → "all systems go", exit 0.
#     B. RED crypto       — Ed25519 backend missing → ✗ crypto + the pip fix, exit 1.
#     C. RED statusline   — HUD unregistered → ✗ statusline + the register fix, exit 1.
#
#   FIRST-RUN = HEADLESS, BACKGROUND, BOUNDED (--cc-verify):
#     E. BOUNDED          — a hung first-cc (sleeps forever) is KILLED at the deadline;
#                           the harness does NOT hang, and the run was HEADLESS (no TTY).
#     F. GATES-READY      — a first-cc that EXITS NONZERO → ✗ runtime → exit 1 (its
#                           result gates the ready message).
#
#   INSTALL.SH READY-GATE:
#     G. GREEN install    — validation passes → "all systems go" + the `demo` go-ahead.
#     H. RED install      — a broken part → the installer DOES NOT declare ready
#                           (no `Run: … demo` go-ahead), prints NOT READY, and the
#                           install is still NON-FATAL (the success card renders).
#
# HERMETIC: `claude` + `python3` are controlled PATH fakes; install.sh runs under a
# controlled PATH against a PRIVATE CLONE of the repo, and the clobber assertion is a
# sha256 content manifest of that clone's bin/ (mirrors install-crypto-backend.test.sh).
# Nothing in the developer's own tree is ever written to or reverted.
#
# Usage:  test/install-validate.test.sh
# Exit 0 = all guarantees hold. Non-zero = a guarantee regressed (prints which).
set -uo pipefail

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$SELF_DIR/.." && pwd)"
REF="$(git -C "$REPO" rev-parse HEAD)"
DOCTOR="$REPO/bin/heimdall-doctor-install"
INSTALLER="$REPO/install.sh"

need() { command -v "$1" >/dev/null 2>&1 || { echo "FATAL: $1 not found on host PATH"; exit 2; }; }
need git; need python3; need jq
REAL_PY="$(command -v python3)"

SYS="$(dirname "$(command -v git)"):/usr/bin:/bin"

PASS=0; FAIL=0
ok()  { printf '  \033[32mPASS\033[0m %s\n' "$1"; PASS=$((PASS+1)); }
bad() { printf '  \033[31mFAIL\033[0m %s\n' "$1"; FAIL=$((FAIL+1)); }

# ── Fakes ─────────────────────────────────────────────────────────────────────
FAKE_DIR="$(mktemp -d)"
TMP_ROOT="$(mktemp -d)"

# Fake `claude`: preflight + plugins no-op; `-p` honours FAKE_CC_MODE (ok|slow|fail)
# and records whether it was invoked HEADLESS (no controlling TTY on stdin).
cat > "$FAKE_DIR/claude" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
  --version) echo "1.5.0 (Claude Code)"; exit 0 ;;
  plugins)   exit 0 ;;
  auth)      if [ "${FAKE_CC_MODE:-}" = nologin ]; then echo "Not logged in" >&2; exit 1; fi; exit 0 ;;
  -p)
    # Record headless-ness for the test's assertion.
    if [ -n "${CC_MARK:-}" ]; then
      if [ -t 0 ]; then echo "TTY" >> "$CC_MARK"; else echo "NOTTY -p" >> "$CC_MARK"; fi
    fi
    case "${FAKE_CC_MODE:-ok}" in
      slow) sleep 120 ;;                 # hangs → the harness must kill it at the bound
      flaky) # fails once (counter file), then passes
        n=$(cat "$FLAKY_STATE" 2>/dev/null || echo 0); echo $((n+1)) > "$FLAKY_STATE"
        if [ "$n" -eq 0 ]; then echo "transient boom" >&2; exit 3; fi
        echo OK; exit 0 ;;
      authfail) printf '\033[31mError: Invalid API key\033[0m token sk-ant-abcdefghijklmnop12345 back\\slash "q"\n' >&2; exit 1 ;;
      nologin) echo "something unrelated happened" >&2; exit 1 ;;   # only `auth status` reveals it
      secrets) # 4 lines (probe_tail keeps 4), every pattern; the test asserts no raw value survives
        cat >&2 <<'SEC'
API_KEY="rawkeyvalue111" and Secret: rawsecret222 PASSWORD=rawpass333 x-auth-token=rawtok444
Authorization: Basic rawbasic555
authorization = Bearer rawbearer666
fetch https://user:rawurlpw777@host.example/x github_pat_rawpat888abc ghs_rawghs999abc ghu_rawghu000abc ghr_rawghr111abc AIzaSyRawGoogle222abc sk-ant-rawant333abc jwt eyJrawjwt444.eyJrawjwt555.rawsig666
SEC
        exit 1 ;;
      fail) exit 7 ;;                    # a real startup error → runtime ✗ (gates ready)
      *)    echo "OK"; exit 0 ;;
    esac
    ;;
  *) exit 0 ;;
esac
EOF
chmod +x "$FAKE_DIR/claude"

# Fake `python3`: emulates the Ed25519 import probe (importable iff FAKE_CRYPTO_OK=1
# or a prior pip install "succeeded"), records pip attempts, and delegates every
# other invocation to the real interpreter so the rest runs for real.
cat > "$FAKE_DIR/python3" <<EOF
#!/usr/bin/env bash
REAL="$REAL_PY"
MARK="\${HMD_CRYPTO_MARKER:-/dev/null}"
if [ "\${1:-}" = "-m" ] && [ "\${2:-}" = "pip" ]; then
  echo "pip \$*" >> "\$MARK"
  if [ "\${FAKE_PIP_OK:-0}" = "1" ]; then : > "\$MARK.installed"; exit 0; fi
  exit 1
fi
if [ "\${1:-}" = "-" ]; then
  src="\$(cat)"
  case "\$src" in
    *ed25519*|*nacl*)
      if [ "\${FAKE_CRYPTO_OK:-0}" = "1" ] || [ -f "\$MARK.installed" ]; then exit 0; fi
      exit 1 ;;
    *) printf '%s' "\$src" | "\$REAL" - ;;
  esac
  exit \$?
fi
exec "\$REAL" "\$@"
EOF
chmod +x "$FAKE_DIR/python3"
ln -s "$FAKE_DIR/python3" "$FAKE_DIR/python"
FAKE_PATH="$FAKE_DIR:$SYS"

# Cleanup touches ONLY this suite's own temp dirs. It deliberately does NOT revert
# anything in the developer's tree — see the $SRC note below for why that reverting
# tripwire was removed.
cleanup() {
  chmod -R u+w "$TMP_ROOT" 2>/dev/null || true
  rm -rf "$FAKE_DIR" "$TMP_ROOT" 2>/dev/null || true
}
trap cleanup EXIT

# ── THE CLOBBER TARGET: a PRIVATE source checkout ─────────────────────────────
# The guarantee under test is "install.sh, pointed at a LOCAL checkout, never writes
# into that checkout's bin/" (install.sh pins it via SOURCE_GUARD_ROOTS, keyed on
# HEIMDALL_REPO). This test used to point the installer at the DEVELOPER'S OWN worktree
# and diff `git status --porcelain -- bin/` before/after. That was unsound twice over:
#   - FALSE REDS: the snapshot spans the whole ~30s run, so ANY concurrent edit to bin/
#     by a teammate or a parallel agent was misattributed to install.sh (run-all.sh runs
#     suites in PARALLEL, so this was not hypothetical).
#   - DESTRUCTIVE: on mismatch the cleanup trap ran `git checkout -- bin/` against that
#     SHARED tree, discarding a teammate's uncommitted work to "restore" it. Measured:
#     a landed bin/heimdall-modules change was silently reverted mid-session.
# The installer now gets its own private clone, so the clobber target cannot be touched
# by anyone else. The guarantee is unchanged; the measurement is now deterministic and
# no shared tree is ever written to or reverted.
#
# The DOCTOR still runs against $REPO — that is a READ-ONLY view: heimdall-doctor-install
# validates and never writes into --plugin-dir, and it pins HEIMDALL_TEAM_DIR to $HOME
# so its synthetic beat cannot mint a team.json into the checkout
# (bin/heimdall-doctor-install:197-207). Only install.sh, which CAN write, is redirected.
SRC="$TMP_ROOT/src"
git clone --quiet "$REPO" "$SRC" 2>/dev/null \
  || { echo "FATAL: could not create the private source clone of $REPO"; exit 2; }

# Content manifest of bin/: sha256 of every file plus the set of executables. STRICTLY
# STRONGER than the old `git status --porcelain -- bin/`, which reports only files git
# tracks — a write to a gitignored or untracked path under bin/ was invisible to it and
# is caught here.
bin_manifest() {
  find "$1/bin" -type f -print0 2>/dev/null | LC_ALL=C sort -z \
    | xargs -0 shasum -a 256 2>/dev/null
  find "$1/bin" -type f -perm -u+x -print 2>/dev/null | LC_ALL=C sort
}
BIN_GUARD_BEFORE="$(bin_manifest "$SRC")"
# Anti-vacuous: an empty manifest would make the clobber assertion pass trivially.
[ -n "$BIN_GUARD_BEFORE" ] \
  || { echo "FATAL: private clone has no bin/ files — the clobber guard would be vacuous"; exit 2; }

# Seed a fresh HOME with a Claude settings.json. Flags: $2 statusline(y/n), $3
# claude-mem(enabled|misconfigured|absent). Presence is forced OFF (offline) so the
# beat/roster roundtrip is a fast, network-free WARN (non-gating), keeping the run
# hermetic + quick.
seed_home() { # $1=HOME  $2=sl(y|n)  $3=cm(enabled|misconfigured|absent)
  local home="$1" sl="$2" cm="$3"
  mkdir -p "$home/.claude" "$home/.heimdall"
  : > "$home/.heimdall/presence-off"   # global presence kill switch → offline beat
  local sljson="" cmjson=""
  if [ "$sl" = "y" ]; then
    sljson="\"statusLine\":{\"type\":\"command\",\"command\":\"bash -c '[ -x \\\"$REPO/hooks/statusline.sh\\\" ] && exec bash \\\"$REPO/hooks/statusline.sh\\\"; exit 0'\"},"
  fi
  case "$cm" in
    enabled)       cmjson="\"enabledPlugins\":{\"claude-mem@thedotmack\":true}" ;;
    misconfigured) cmjson="\"extraKnownMarketplaces\":{\"thedotmack\":{\"source\":{\"source\":\"github\",\"repo\":\"thedotmack/claude-mem\"}}},\"enabledPlugins\":{}" ;;
    absent)        cmjson="\"enabledPlugins\":{}" ;;
  esac
  printf '{%s%s}\n' "$sljson" "$cmjson" > "$home/.claude/settings.json"
}

# Run the doctor directly against the REPO tree in a controlled HOME/PATH.
run_doctor() { # $1=HOME  rest=extra env + doctor args after `--`
  local home="$1"; shift
  local envs=() args=()
  while [ $# -gt 0 ] && [ "$1" != "--" ]; do envs+=("$1"); shift; done
  [ "${1:-}" = "--" ] && shift
  args=("$@")
  # ${arr[@]+…} guards an EMPTY array under `set -u` on macOS bash 3.2.
  env -i HOME="$home" TERM="dumb" PATH="$FAKE_PATH" HEIMDALL_NO_COLOR=1 \
    CLAUDE_CONFIG_DIR="$home/.claude" HMD_DOCTOR_CLAUDE="$FAKE_DIR/claude" \
    ${envs[@]+"${envs[@]}"} \
    bash "$DOCTOR" --plugin-dir "$REPO" ${args[@]+"${args[@]}"} </dev/null 2>&1
}

echo "install-validate harness  repo=$REPO  ref=${REF:0:12}"
echo "  doctor=$DOCTOR"
echo "--------------------------------------------------------------------"

# ══ A. GREEN — everything healthy → all systems go, exit 0 ════════════════════
HA="$TMP_ROOT/A"; seed_home "$HA" y enabled
OUT="$(run_doctor "$HA" FAKE_CRYPTO_OK=1 --)"; RC=$?
if [ "$RC" -eq 0 ] && grep -qi 'all systems go' <<<"$OUT"; then
  ok "GREEN: healthy install validates clean (exit 0, 'all systems go')"
else
  bad "GREEN: healthy install did not validate (rc=$RC): $(grep -iE '✗|NOT READY' <<<"$OUT" | tr '\n' ' ' | cut -c1-160)"
fi

# ══ B. RED crypto — Ed25519 missing → ✗ crypto + pip fix, exit 1 ══════════════
HB="$TMP_ROOT/B"; seed_home "$HB" y enabled
OUT="$(run_doctor "$HB" FAKE_CRYPTO_OK=0 --)"; RC=$?
if [ "$RC" -ne 0 ] \
   && grep -qiE '✗ *crypto|crypto .*NOT importable' <<<"$OUT" \
   && grep -qi 'pip install .*cryptography' <<<"$OUT"; then
  ok "RED crypto: detected, exits nonzero, prints the actionable pip fix"
else
  bad "RED crypto: not detected/gated (rc=$RC): $(grep -iE 'crypto' <<<"$OUT" | tr '\n' ' ' | cut -c1-160)"
fi

# ══ C. RED statusline — HUD unregistered → ✗ statusline + register fix, exit 1 ═
HC="$TMP_ROOT/C"; seed_home "$HC" n enabled
OUT="$(run_doctor "$HC" FAKE_CRYPTO_OK=1 --)"; RC=$?
if [ "$RC" -ne 0 ] \
   && grep -qiE 'statusline' <<<"$OUT" \
   && grep -qi 'heimdall-statusline-register' <<<"$OUT"; then
  ok "RED statusline: detected, exits nonzero, prints the register fix"
else
  bad "RED statusline: not detected/gated (rc=$RC): $(grep -iE 'statusline' <<<"$OUT" | tr '\n' ' ' | cut -c1-160)"
fi

# ══ E. BOUNDED + HEADLESS — a hung first-cc is killed at the deadline ══════════
HE="$TMP_ROOT/E"; seed_home "$HE" y enabled
CC_MARK_E="$TMP_ROOT/cc-e.mark"
t0=$(date +%s)
OUT="$(run_doctor "$HE" FAKE_CRYPTO_OK=1 FAKE_CC_MODE=slow CC_MARK="$CC_MARK_E" \
        HMD_DOCTOR_CC_TIMEOUT=3 -- --cc-verify)"; RC=$?
t1=$(date +%s); ELAPSED=$(( t1 - t0 ))
# It must NOT hang (killed near the 3s bound — allow generous slack for the other
# bounded checks, but far below the fake's 120s sleep).
if [ "$ELAPSED" -lt 60 ]; then
  ok "BOUNDED: hung first-cc killed at the deadline — harness did not hang (${ELAPSED}s < 120s sleep)"
else
  bad "BOUNDED: harness hung ${ELAPSED}s (the bound did not fire)"
fi
# The kill is NON-fatal (runtime ⚠, not ✗) so a slow-but-healthy install still passes.
if grep -qiE 'first-run hit the .*bound|killed' <<<"$OUT"; then
  ok "BOUNDED: timeout is reported as a non-fatal ⚠ (bounded, not a hard fail)"
else
  bad "BOUNDED: no bounded-timeout report: $(grep -iE 'runtime' <<<"$OUT" | tr '\n' ' ' | cut -c1-160)"
fi
# The first run was HEADLESS: invoked with -p and NO controlling TTY on stdin.
if [ -f "$CC_MARK_E" ] && grep -q 'NOTTY -p' "$CC_MARK_E"; then
  ok "HEADLESS: the first cc run was invoked with -p and no TTY (never interactive)"
else
  bad "HEADLESS: could not confirm the first cc run was headless ($(cat "$CC_MARK_E" 2>/dev/null | tr '\n' ' '))"
fi

# ══ F. GATES-READY — a first-cc that exits nonzero → ✗ runtime → exit 1 ═══════
HF="$TMP_ROOT/F"; seed_home "$HF" y enabled
OUT="$(run_doctor "$HF" FAKE_CRYPTO_OK=1 FAKE_CC_MODE=fail HMD_DOCTOR_CC_TIMEOUT=10 -- --cc-verify)"; RC=$?
if [ "$RC" -ne 0 ] && grep -qiE 'runtime.*exited|could not start cleanly' <<<"$OUT"; then
  ok "GATES-READY: a failing headless first-cc → ✗ runtime → exit 1 (result gates ready)"
else
  bad "GATES-READY: a failing first-cc did not gate (rc=$RC): $(grep -iE 'runtime' <<<"$OUT" | tr '\n' ' ' | cut -c1-160)"
fi

# ══ F2. RETRY + EVIDENCE — a transient first failure warns; a hard one shows its tail ══
# Private plugin dir so cc-verify.json is written under TMP_ROOT, never the repo.
run_runtime() { # $1=HOME  $2=PLUGIN_DIR  rest=extra env
  local home="$1" pdir="$2"; shift 2
  env -i HOME="$home" TERM="dumb" PATH="$FAKE_PATH" HEIMDALL_NO_COLOR=1 \
    CLAUDE_CONFIG_DIR="$home/.claude" HMD_DOCTOR_CLAUDE="$FAKE_DIR/claude" \
    HMD_DOCTOR_CC_TIMEOUT=10 "$@" \
    bash "$DOCTOR" --plugin-dir "$pdir" --cc-verify </dev/null 2>&1
}
HR1="$TMP_ROOT/R1"; seed_home "$HR1" y enabled; mkdir -p "$TMP_ROOT/P1"
OUT="$(run_runtime "$HR1" "$TMP_ROOT/P1" FAKE_CRYPTO_OK=1 FAKE_CC_MODE=flaky FLAKY_STATE="$TMP_ROOT/flaky-state")"
if grep -qE '⚠ runtime.*exited 3, retry passed' <<<"$OUT" && ! grep -qE '✗ runtime' <<<"$OUT" \
   && [ "$(jq -r '.retried' "$TMP_ROOT/P1/.heimdall/cc-verify.json" 2>/dev/null)" = "true" ]; then
  ok "RETRY: fails-then-passes → ⚠ runtime (transient), not ✗; cc-verify.json records retried"
else
  bad "RETRY: transient failure not downgraded: $(grep -i runtime <<<"$OUT" | tr '\n' ' ' | cut -c1-200)"
fi
HR2="$TMP_ROOT/R2"; seed_home "$HR2" y enabled; mkdir -p "$TMP_ROOT/P2"
OUT="$(run_runtime "$HR2" "$TMP_ROOT/P2" FAKE_CRYPTO_OK=1 FAKE_CC_MODE=authfail)"
if grep -qE '✗ runtime.*Invalid API key' <<<"$OUT" && grep -q 'fix: run .claude. once and /login' <<<"$OUT"; then
  ok "EVIDENCE: hard failure shows the output tail + an auth-specific fix"
else
  bad "EVIDENCE: tail/auth hint missing: $(grep -iE 'runtime|fix:' <<<"$OUT" | tr '\n' ' ' | cut -c1-240)"
fi
if ! grep -q $'\033\[31m' <<<"$OUT" && ! grep -q 'abcdefghijklmnop' <<<"$OUT" && grep -q 'redacted' <<<"$OUT"; then
  ok "SANITIZED: ANSI stripped and the key-like token redacted in the printed tail"
else
  bad "SANITIZED: raw ANSI or token leaked: $(grep -i runtime <<<"$OUT" | cat -v | cut -c1-240)"
fi
CCJ="$TMP_ROOT/P2/.heimdall/cc-verify.json"
if jq -e '.rc==1 and .retried==true and (.output_tail|test("Invalid API key")) and (.output_tail|test("abcdefghijklmnop")|not)' "$CCJ" >/dev/null 2>&1; then
  ok "PERSIST: cc-verify.json is valid JSON carrying the sanitized output_tail"
else
  bad "PERSIST: cc-verify.json invalid or missing tail: $(cat "$CCJ" 2>&1 | cut -c1-200)"
fi
OUT="$(run_runtime "$HR2" "$TMP_ROOT/P2" FAKE_CRYPTO_OK=1 FAKE_CC_MODE=authfail --json 2>&1 | true)"
JOUT="$(env -i HOME="$HR2" TERM=dumb PATH="$FAKE_PATH" CLAUDE_CONFIG_DIR="$HR2/.claude" HMD_DOCTOR_CLAUDE="$FAKE_DIR/claude" \
  HMD_DOCTOR_CC_TIMEOUT=10 FAKE_CRYPTO_OK=1 FAKE_CC_MODE=authfail bash "$DOCTOR" --plugin-dir "$TMP_ROOT/P2" --cc-verify --json </dev/null 2>/dev/null)"
if printf '%s' "$JOUT" | jq -e '.checks[]|select(.check=="runtime" and .status=="fail")|.message|test("Invalid API key")' >/dev/null 2>&1; then
  ok "JSON: --json output stays valid and carries the runtime failure tail"
else
  bad "JSON: --json invalid or missing tail: $(printf '%s' "$JOUT" | cut -c1-200)"
fi

HR3="$TMP_ROOT/R3"; seed_home "$HR3" y enabled; mkdir -p "$TMP_ROOT/P3"
OUT="$(run_runtime "$HR3" "$TMP_ROOT/P3" FAKE_CRYPTO_OK=1 FAKE_CC_MODE=nologin)"
if grep -qE '✗ runtime.*Claude Code not logged in' <<<"$OUT" && grep -q 'fix: run .claude. once and /login, then re-verify' <<<"$OUT"; then
  ok "NOT-LOGGED-IN: auth pre-check (claude auth status) → clear login message + fix, not the generic one"
else
  bad "NOT-LOGGED-IN: login hint missing: $(grep -iE 'runtime|fix:' <<<"$OUT" | tr '\n' ' ' | cut -c1-240)"
fi

HR4="$TMP_ROOT/R4"; seed_home "$HR4" y enabled; mkdir -p "$TMP_ROOT/P4"
OUT="$(run_runtime "$HR4" "$TMP_ROOT/P4" FAKE_CRYPTO_OK=1 FAKE_CC_MODE=secrets)"
CCJ4="$TMP_ROOT/P4/.heimdall/cc-verify.json"
LEAK=""
for raw in rawkeyvalue111 rawsecret222 rawpass333 rawtok444 rawbasic555 rawbearer666 rawurlpw777 rawpat888 rawghs999 rawghu000 rawghr111 RawGoogle222 rawant333 rawjwt444 rawjwt555 rawsig666; do
  grep -q "$raw" <<<"$OUT" && LEAK="$LEAK out:$raw"
  grep -q "$raw" "$CCJ4" 2>/dev/null && LEAK="$LEAK json:$raw"
done
if [ -z "$LEAK" ] && grep -q 'redacted' <<<"$OUT"; then
  ok "REDACT: key/secret/password/auth/URL-userinfo/gh*/AIza/sk-ant/JWT values absent from output and json"
else
  bad "REDACT: raw values leaked:$LEAK"
fi
PERM="$(stat -f %Lp "$CCJ4" 2>/dev/null || stat -c %a "$CCJ4" 2>/dev/null)"
[ "$PERM" = "600" ] && ok "PERM: cc-verify.json is mode 600" || bad "PERM: cc-verify.json mode is $PERM (want 600)"

# ── install.sh ready-gate (runs the REAL installer against the PRIVATE clone) ───
run_install() { # $1=HOME  $2=MARKER  rest=extra env
  local home="$1" marker="$2"; shift 2
  env -i HOME="$home" TERM="dumb" PATH="$FAKE_PATH" \
    HEIMDALL_NO_COLOR=1 HEIMDALL_REPO="$SRC" HEIMDALL_REF="$REF" \
    CLAUDE_CONFIG_DIR="$home/.claude" HMD_DOCTOR_CLAUDE="$FAKE_DIR/claude" \
    HMD_CRYPTO_MARKER="$marker" HMD_DOCTOR_CC_TIMEOUT=10 "$@" \
    bash "$INSTALLER" </dev/null 2>&1
}

# ══ G. GREEN install — validation passes → ready go-ahead shown ═══════════════
HG="$TMP_ROOT/G"; mkdir -p "$HG/.heimdall"; : > "$HG/.heimdall/presence-off"
OUTG="$(run_install "$HG" "$TMP_ROOT/mark-g" FAKE_CRYPTO_OK=1)"
if grep -qiE 'Heimdall v[0-9].* installed' <<<"$OUTG"; then
  ok "GREEN install: the success card renders"
else
  bad "GREEN install: no success card"
fi
if grep -qi 'all systems go' <<<"$OUTG" \
   && grep -qiE 'Run:.*demo' <<<"$OUTG"; then
  ok "GREEN install: validation passed → the 'Run: … demo' go-ahead is shown"
else
  bad "GREEN install: ready go-ahead withheld on a healthy install: $(grep -iE 'systems go|NOT READY|Run:' <<<"$OUTG" | tr '\n' ' ' | cut -c1-160)"
fi

# ══ H. RED install — broken crypto → NOT READY, NO go-ahead, still non-fatal ═══
HH="$TMP_ROOT/H"; mkdir -p "$HH/.heimdall"; : > "$HH/.heimdall/presence-off"
OUTH="$(run_install "$HH" "$TMP_ROOT/mark-h" FAKE_CRYPTO_OK=0 FAKE_PIP_OK=0)"
# The install still COMPLETES (non-fatal) — the success card renders.
if grep -qiE 'Heimdall v[0-9].* installed' <<<"$OUTH"; then
  ok "RED install: a broken part is NON-FATAL — the success card still renders"
else
  bad "RED install: the broken part aborted the install (must be non-fatal)"
fi
# …but the installer does NOT declare ready: NO 'Run: … demo' go-ahead.
if grep -qiE 'NOT READY' <<<"$OUTH" \
   && ! grep -qiE 'Run:.*demo' <<<"$OUTH"; then
  ok "RED install: installer WITHHELD ready — 'NOT READY' shown, no 'Run: … demo' go-ahead"
else
  bad "RED install: still declared ready despite a broken part: $(grep -iE 'NOT READY|Run:.*demo' <<<"$OUTH" | tr '\n' ' ' | cut -c1-160)"
fi

# ══ SETTINGS SAFETY — a person's settings file that cannot be read, or may not be written, is left byte for byte ══
# Every writer of settings.json / cli-config.json in install.sh and bin/. A broken file (a stray comma) stays as it is and one line names it; a
# parsable one is rewritten atomically, through a symlink, keeping its mode.
S="$TMP_ROOT/settings"; CURSOR_BIN="$S/cursor-bin"; mkdir -p "$CURSOR_BIN"
printf '#!/bin/sh\nexit 0\n' > "$CURSOR_BIN/cursor-agent"; chmod +x "$CURSOR_BIN/cursor-agent"
BROKEN='{"model": "opus", "permissions": {"allow": ["Bash(ls)"]},}'
digest() { shasum -a 256 "$1" | cut -d' ' -f1; }
mode_of() { "$REAL_PY" -c 'import os,sys; print("%o" % (os.stat(sys.argv[1]).st_mode & 0o777))' "$1"; }
has() { "$REAL_PY" -c 'import json,sys; d=json.load(open(sys.argv[1], encoding="utf-8-sig")); sys.exit(0 if eval(sys.argv[2], {}, {"d": d}) else 1)' "$1" "$2" 2>/dev/null; }
named() { [ "$(grep -cF "$2" "$1")" -eq 1 ]; }                                                 # exactly one line of $1 names $2
put() { mkdir -p "$(dirname "$1")"; printf '%s' "$2" > "$1"; chmod "${3:-600}" "$1"; }         # FILE CONTENT [MODE]
linked() { put "$(dirname "$1")/dot/$(basename "$1")" "$2" 640; ln -s "dot/$(basename "$1")" "$1"; }
kept_link() { [ -L "$1" ] && [ "$(mode_of "$1")" = 640 ]; }
same() { [ "$(digest "$1")" = "$2" ]; }
t() { local label="$1"; shift; if "$@"; then ok "$label"; else bad "$label"; fi; }
all() { local c; for c in "$@"; do eval "$c" || return 1; done; }
inst() { local home="$1"; shift    # one function of install.sh, run against that HOME
  env -i HOME="$home" TERM=dumb PATH="$CURSOR_BIN:$FAKE_PATH" CLAUDE_CONFIG_DIR="$home/.claude" HEIMDALL_INSTALL_SOURCE_ONLY=1 \
    bash -c '. "$1"; shift; "$@"' _ "$INSTALLER" "$@"; }
# FILE FUNCTION SCRIPT: run SCRIPT with that one function of FILE. Through a file: bash 3.2 brace-expands the sed range inside "$(...)".
pick() { sed -n "/^$2() {/,/^}/p" "$1" > "$S/fn.sh"; bash -c '. "$1"; eval "$2"' _ "$S/fn.sh" "$3"; }

# install.sh: the statusline registration
H="$S/s1"; F="$H/.claude/settings.json"; put "$F" "$BROKEN"; B="$(digest "$F")"
W="$(inst "$H" ensure_statusline_registered "$REPO" 2>"$H/err")"
t "install statusline: an unparsable settings.json is left byte for byte, one line names it" all '[ "$W" = unchanged ]' 'same "$F" "$B"' 'named "$H/err" "$F"'
H="$S/s2"; F="$H/.claude/settings.json"; put "$F" '{"model":"opus"}' 444; B="$(digest "$F")"
W="$(inst "$H" ensure_statusline_registered "$REPO" 2>"$H/err")"
t "install statusline: a read-only settings.json is left as it is, one line names it" all '[ "$W" = unchanged ]' 'same "$F" "$B"' 'named "$H/err" "$F"'
H="$S/s3"; F="$H/.claude/settings.json"; mkdir -p "$H/.claude"; linked "$F" '{"model":"opus"}'
W="$(inst "$H" ensure_statusline_registered "$REPO" 2>"$H/err")"
t "install statusline: a symlinked settings.json stays a link with its mode, the target is edited" all '[ "$W" = registered ]' 'kept_link "$F"' 'has "$F" "d[\"model\"] == \"opus\" and \"statusLine\" in d"'
H="$S/s4"; F="$H/.claude/settings.json"; put "$F" "$(printf '\357\273\277{"model":"opus"}')"
W="$(inst "$H" ensure_statusline_registered "$REPO" 2>"$H/err")"
t "install statusline: a UTF-8 byte-order mark is read, no key is lost" all '[ "$W" = registered ]' 'has "$F" "d[\"model\"] == \"opus\""'
chmod 444 "$F"; W="$(inst "$H" ensure_statusline_registered "$REPO" 2>"$H/err")"
t "install statusline: read-only and already current is current, no complaint" all '[ "$W" = current ]' '[ ! -s "$H/err" ]'

# install.sh: the lean prompt selection (--reset)
LP="$S/leanplugin"; put "$LP/agents/heimdall-lean.md" lean
put "$LP/evals/lean/prompt-parity.receipt.json" "{\"verdict\":\"green\",\"lean_prompt_sha256\":\"$(digest "$LP/agents/heimdall-lean.md")\"}"
git -C "$LP" init -q && git -C "$LP" add -A && git -C "$LP" -c user.name=t -c user.email=t@example.com -c commit.gpgsign=false commit -qm p --no-verify
H="$S/l1"; F="$H/.claude/settings.json"; put "$F" '{"model":"opus"}' 444; B="$(digest "$F")"
W="$(inst "$H" lean_reset_prompt "$LP" 2>"$H/err")"
t "lean prompt: a read-only settings.json is left as it is" all '[ "$W" = skipped ]' 'same "$F" "$B"'

# install.sh -> the Cursor CLI registrar
H="$S/c1"; F="$H/.cursor/cli-config.json"; put "$F" '{"authInfo":{"email":"a@example.com"},}'; B="$(digest "$F")"
W="$(inst "$H" ensure_cursor_statusline_registered "$REPO" 2>"$H/err")"
t "cursor: an unparsable cli-config.json (holds the login) is left byte for byte, one line names it" all '[ "$W" = skipped ]' 'same "$F" "$B"' 'named "$H/err" "$F"'
H="$S/c2"; F="$H/.cursor/cli-config.json"; mkdir -p "$H/.cursor"; linked "$F" '{"authInfo":{"email":"a@example.com"}}'
W="$(inst "$H" ensure_cursor_statusline_registered "$REPO" 2>"$H/err")"
t "cursor: a symlinked cli-config.json stays a link with its mode, the login is kept" all '[ "$W" = registered ]' 'kept_link "$F"' 'has "$F" "d[\"authInfo\"][\"email\"] == \"a@example.com\" and \"statusLine\" in d"'

# the agy registrar
agy() { env -i HOME="$1" PATH="$SYS" HEIMDALL_AGY_CLI_CONFIG="$2" "$REPO/bin/heimdall-statusline-register-agy" "$3" 2>"$1/err"; }
H="$S/a1"; F="$H/agy.json"; put "$F" "$BROKEN"; B="$(digest "$F")"
W="$(agy "$H" "$F" register)"; RC=$?
t "agy: an unparsable settings.json is left byte for byte, exit 1, one line names it" all '[ "$W" = skipped ]' '[ "$RC" = 1 ]' 'same "$F" "$B"' 'named "$H/err" "$F"'
H="$S/a2"; F="$H/agy.json"; mkdir -p "$H"; linked "$F" '{"colorScheme":"dark"}'
W="$(agy "$H" "$F" register)"
t "agy: a symlinked settings.json stays a link with its mode" all '[ "$W" = registered ]' 'kept_link "$F"' 'has "$F" "d[\"colorScheme\"] == \"dark\""'

# hmd uninstall: the statusLine splice
OURS_SL='{"model":"opus","statusLine":{"type":"command","command":"x/hooks/statusline.sh"}}'
H="$S/u1"; F="$H/settings.json"; mkdir -p "$H"; linked "$F" "$OURS_SL"
pick "$REPO/bin/heimdall" _heimdall_statusline_splice "_heimdall_statusline_splice '$F'" >"$H/out"
t "uninstall: a symlinked settings.json stays a link with its mode" all 'kept_link "$F"' 'has "$F" "\"statusLine\" not in d"'
H="$S/u2"; F="$H/settings.json"; put "$F" "$OURS_SL" 444; B="$(digest "$F")"
pick "$REPO/bin/heimdall" _heimdall_statusline_splice "_heimdall_statusline_splice '$F'" >"$H/out"
t "uninstall: a read-only settings.json is left as it is and reported" all 'same "$F" "$B"' 'grep -q read-only "$H/out"'

# hmd settings-guard fix
GENV='{"env":{"ANTHROPIC_BASE_URL":"http://127.0.0.1:9"},"model":"opus"}'
guard() { env HOME="$1" "$REAL_PY" "$REPO/bin/heimdall-settings-guard" --repo "$1/repo" fix >"$1/out" 2>&1; }
H="$S/g1"; F="$H/.claude/settings.json"; mkdir -p "$H/.claude"; linked "$F" "$GENV"; guard "$H"
t "settings-guard: fix edits through a symlink, the link stays" all 'kept_link "$F"' 'has "$F" "\"env\" not in d"'
H="$S/g2"; F="$H/.claude/settings.json"; put "$F" "$GENV" 444; B="$(digest "$F")"; guard "$H"
t "settings-guard: fix leaves a read-only settings.json and names it" all 'same "$F" "$B"' 'grep -qF "$F is read-only" "$H/out"'
H="$S/g3"; F="$H/.claude/settings.json"; put "$F" "$BROKEN"; B="$(digest "$F")"; guard "$H"
t "settings-guard: fix leaves an unparsable settings.json and names it" all 'same "$F" "$B"' 'grep -qF "$F is not a JSON object" "$H/out"'

# skill-manager (every launch pauses skills in settings.json)
skills() { env HOME="$1" HEIMDALL_HOME="$1/.heimdall" "$REAL_PY" "$REPO/bin/lib/skill_restore.py" activate "$1/config.json" "$1/.claude/settings.json" "$1" "$1/state/1.json" "$1/state" >"$1/out" 2>&1; }
H="$S/k1"; F="$H/.claude/settings.json"; put "$H/config.json" '{"permanent":[]}'; put "$F" '{"enabledPlugins":{"a@b":true}}'; ln "$F" "$H/held"; skills "$H"
t "skill-manager: settings.json is replaced atomically (a reader's copy is not rewritten under it)" all 'has "$F" "d[\"enabledPlugins\"][\"a@b\"] is False"' 'has "$H/held" "d[\"enabledPlugins\"][\"a@b\"] is True"'
H="$S/k2"; F="$H/.claude/settings.json"; put "$H/config.json" '{"permanent":[]}'; put "$F" "$BROKEN"; B="$(digest "$F")"; skills "$H"
t "skill-manager: an unparsable settings.json is left byte for byte, one line names it" all 'same "$F" "$B"' 'named "$H/out" "$F"'
H="$S/k3"; F="$H/.claude/settings.json"; put "$H/config.json" '{"permanent":[]}'; put "$F" '{"enabledPlugins":{"a@b":true}}' 444; B="$(digest "$F")"; skills "$H"
t "skill-manager: a read-only settings.json is left as it is" all 'same "$F" "$B"' 'grep -qF "$F is read-only" "$H/out"'

# hmd compact-window
cw() { env HOME="$H" CLAUDE_CONFIG_DIR="$H/.claude" HEIMDALL_HOME="$H/.heimdall" "$REPO/bin/heimdall-compact-window" "$@"; }
H="$S/w1"; F="$H/.claude/settings.json"; put "$F" '{"model":"opus"}' 444; B="$(digest "$F")"; cw on --yes >"$H/out" 2>&1
t "compact-window: on leaves a read-only settings.json and names it" all 'same "$F" "$B"' 'grep -q "read-only" "$H/out"'
H="$S/w2"; F="$H/.claude/settings.json"; put "$F" "$BROKEN"; B="$(digest "$F")"
env HOME="$H" CLAUDE_CONFIG_DIR="$H/.claude" HEIMDALL_HOME="$H/.heimdall" "$REAL_PY" -c 'import os, pty, sys
pid, fd = pty.fork()
if pid == 0: os.execv(sys.argv[1], [sys.argv[1], "offer"])
out = b""
try:
    while True:
        chunk = os.read(fd, 1024)
        if not chunk: break
        out += chunk
except OSError: pass
os.waitpid(pid, 0); sys.stdout.write(out.decode("utf-8", "replace"))' "$REPO/bin/heimdall-compact-window" >"$H/out" 2>&1
t "compact-window: the one-time offer says in one line that it left an unparsable file" all 'same "$F" "$B"' 'grep -q "left alone" "$H/out"'

# hmd headroom: the proxy mount in the env block
mnt() { pick "$REPO/bin/heimdall-headroom" settings_mount "SETTINGS_PY='$REAL_PY'; OURS=http://127.0.0.1:9; settings_mount $1 '$2'"; }
H="$S/h1"; F="$H/settings.json"; put "$F" "$BROKEN"; B="$(digest "$F")"; mnt check "$F"; RC=$?
t "headroom: an unparsable settings.json is told apart (exit 12) and left as it is" all '[ "$RC" = 12 ]' 'same "$F" "$B"'
H="$S/h2"; F="$H/settings.json"; put "$F" "$GENV" 444; B="$(digest "$F")"; mnt strip "$F"; RC=$?
t "headroom: a read-only settings.json is not rewritten" all '[ "$RC" = 1 ]' 'same "$F" "$B"'

# the doctor must never advise the command that rewrites a file it cannot read
H="$S/d1"; F="$H/.claude/settings.json"; seed_home "$H" n enabled; put "$F" "$BROKEN"
OUT="$(run_doctor "$H" FAKE_CRYPTO_OK=1 --)"
t "doctor: an unparsable settings.json is named, and no register command is advised for it" all 'grep -qF "$F is not a JSON object" <<<"$OUT"' '! grep -q "heimdall-statusline-register register" <<<"$OUT"'

# the whole installer over a broken settings.json
HI="$S/install"; F="$HI/.claude/settings.json"; mkdir -p "$HI/.heimdall"; : > "$HI/.heimdall/presence-off"; put "$F" "$BROKEN"; B="$(digest "$F")"
OUTI="$(run_install "$HI" "$TMP_ROOT/mark-i" FAKE_CRYPTO_OK=1 CC_MARK="$HI/cc.mark")"
t "install: a broken settings.json survives the whole install byte for byte" same "$F" "$B"
t "install: exactly one line says the statusline was skipped, and names the file" all '[ "$(grep -cF "statusline not registered: $F" <<<"$OUTI")" = 1 ]'
t "install: the rest still installs (success card), with no headless claude run over the broken file" all 'grep -qiE "Heimdall v[0-9].* installed" <<<"$OUTI"' '[ ! -e "$HI/cc.mark" ]'

# ══ HERMETIC — the install runs left the source checkout's bin/ pristine ══════
# Byte-for-byte over EVERY file under bin/ (not just the git-tracked ones), against a
# private clone no other process can touch — so a mismatch here can only have been
# caused by install.sh itself.
BIN_GUARD_AFTER="$(bin_manifest "$SRC")"
if [ "$BIN_GUARD_AFTER" = "$BIN_GUARD_BEFORE" ]; then
  ok "hermetic: runs never mutated the source checkout's bin/ (no clobber)"
else
  bad "runs MUTATED the source checkout's bin/ (non-hermetic): $(
    diff <(printf '%s\n' "$BIN_GUARD_BEFORE") <(printf '%s\n' "$BIN_GUARD_AFTER") \
      | grep -E '^[<>]' | head -4 | tr '\n' ' ')"
fi

echo "--------------------------------------------------------------------"
echo "  $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
