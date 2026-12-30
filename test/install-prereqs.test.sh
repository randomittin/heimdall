#!/usr/bin/env bash
# test/install-prereqs.test.sh -- install.sh's preflight: the prerequisites table, the install command printed for THIS machine, and the optional AI-CLI
# installs (Claude Code, Antigravity, OpenAI Codex CLI) that are only ever offered to a person who can answer.
#
#   bash test/install-prereqs.test.sh
#
# THE CONTRACT UNDER TEST (install.sh: prereq_*, ai_cli_*, and the preflight of main)
#   A  the command for a missing tool is the platform's own (brew, apt, dnf, or a pointer), printed and never run
#   B  the table: a ✓/✗ row with the version for git, node, npm, python3, jq and gh; a missing recommended tool is a loud row plus its command and NEVER an
#      abort (install.sh completes without python3 and jq, as it always did); a missing optional one (gh) is a row only
#   C  the AI CLIs with nobody to ask (stdout is a file, as under CI or a log): a present one shows its version, a missing one shows the command and the
#      installer installs NOTHING; Antigravity has no known scriptable installer, so it gets the vendor URL and never a guessed command
#   D  the AI CLIs at a REAL terminal while stdin is NOT the terminal (a pty child with stdin on /dev/null, which is what `curl | bash` is): all present, no
#      question; a missing one asks "Install <name>? [y/N]" on /dev/tty, y or Y runs `npm install -g <pkg>`, n, Enter or any other word installs nothing,
#      one question per missing CLI, an npm failure (EACCES) prints the fix and the install goes on, a package that lands off PATH is said
#   E  a terminal that is asked not to ask installs nothing and asks nothing: HEIMDALL_NONINTERACTIVE=1, CI, --yes, TERM=dumb, and stdout piped while a terminal exists
#   F  the real main(): git missing is a hard stop that names the install command and writes nothing; Claude Code missing at a terminal: n keeps the old
#      hard stop (nothing installed), y installs it with npm and the run goes on past the version check
#
# HERMETIC. HOME is a throwaway; every tool is a fake on a private PATH made of fakes plus symlinks to coreutils (no git, jq, node, python3, npm, brew of the
# machine can leak in); `npm` is a fake that logs the call and, on install, creates the fake CLI on that PATH. Nothing reads or writes the operator's HOME,
# ~/.heimdall, ~/.claude, ~/.gemini, and no real npm, brew or package manager runs. The terminal cases run the child on a pty made by python's pty module.
#
# Mutants this must fail: the question is not asked (installs on any answer); a default of Yes; the stdout-is-a-terminal, CI, TERM or HEIMDALL_NONINTERACTIVE
# gate dropped; a guessed install command for agy; a missing recommended tool that aborts; the platform hint hard-coded to one package manager.
# Exit: 0 every check passed, 1 a check failed, 2 this machine cannot run the suite (no pty).
# budget: about 10 s solo: one bash start per case (sourcing install.sh, no clone, no network) and about twenty short pty sessions.
# shellcheck disable=SC2016  # the scripts handed to `bash -c` and the fake tools are written LITERALLY: their $VARs must reach the child unexpanded
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
INSTALL="$REPO/install.sh"
# shellcheck source=lib/private-tmp.sh disable=SC1091  # the default run never opens sourced files
. "$HERE/lib/private-tmp.sh" && hmd_private_tmp install-prereqs || exit 1
TMP="$HMD_PRIVATE_TMP"

PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  \033[32mPASS\033[0m %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  \033[31mFAIL\033[0m %s\n' "$1"; if [ -n "${2:-}" ]; then printf '       %s\n' "$2"; fi; }
chk() {  # NAME CMD [ARGS...] -- ok when CMD succeeds; on failure the last run's screen, stderr and call log are shown
  local name="$1"; shift
  if "$@"; then ok "$name"; else
    bad "$name" "rc=$RC out=[$(head -c 900 "$OUT" 2>/dev/null | tr '\n' '|')] err=[$(head -c 300 "$ERR" 2>/dev/null | tr '\n' '|')] calls=[$(tr '\n' '|' < "$LOG" 2>/dev/null | head -c 300)]"
  fi
}
rc_is()     { [ "$RC" -eq "$1" ]; }
out_has()   { grep -qF -- "$1" "$OUT"; }
out_lacks() { ! grep -qF -- "$1" "$OUT"; }
out_re()    { grep -qE -- "$1" "$OUT"; }
out_nre()   { ! grep -qE -- "$1" "$OUT"; }
log_has()   { grep -qF -- "$1" "$LOG"; }
log_lacks() { ! grep -qF -- "$1" "$LOG"; }
out_count() { [ "$(grep -cF -- "$1" "$OUT")" -eq "$2" ]; }

PY="$(command -v python3 || true)"
[ -n "$PY" ] || { echo "install-prereqs: python3 is needed to drive a pseudo-terminal"; exit 2; }
"$PY" -I -c 'import pty; pty.openpty()' >/dev/null 2>&1 || { echo "install-prereqs: no pseudo-terminal can be opened here: the terminal cases cannot run"; exit 2; }
BASH_BIN=/bin/bash
[ -x "$BASH_BIN" ] || BASH_BIN="$(command -v bash)"

echo "install-prereqs"

# ── the fake machine ──────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────
HOME_T="$TMP/home"; mkdir -p "$HOME_T"
OUT="$TMP/out"; ERR="$TMP/err"; LOG="$TMP/calls.log"; : > "$OUT"; : > "$ERR"; : > "$LOG"

# SYSBIN: coreutils only, as symlinks to the machine's own. No git, jq, node, npm, python3, gh, brew: a tool is on a test's PATH only when the test puts a fake there.
SYSBIN="$TMP/sysbin"; mkdir -p "$SYSBIN"
for u in bash sh env cat grep head tail sed sort tr cut uname date dirname basename rm mkdir ls awk wc mktemp readlink cp mv ln chmod touch sleep id tput; do
  real="$(command -v "$u" 2>/dev/null || true)"
  if [ -n "$real" ] && [ -x "$real" ]; then ln -sf "$real" "$SYSBIN/$u"; fi
done
ln -sf "$BASH_BIN" "$SYSBIN/bash"

ver_of() {  # TOOL -- what the real tool prints for --version (the shapes the real ones use)
  case "$1" in
    git)     echo 'git version 2.50.1 (Apple Git-155)' ;;
    node)    echo 'v22.3.0' ;;
    npm)     echo '10.8.1' ;;
    python3) echo 'Python 3.12.4' ;;
    jq)      echo 'jq-1.7.1' ;;
    gh)      printf 'gh version 2.60.1 (2024-09-01)\nhttps://github.com/cli/cli/releases/tag/v2.60.1\n' ;;
    claude)  echo '2.1.323 (Claude Code)' ;;
    agy)     echo 'agy 0.3.0' ;;
    codex)   echo 'codex-cli 0.46.0' ;;
    mute)    : ;;
  esac
}
# add_fake DIR TOOL [VERSION-KEY] -- a fake that logs its call and answers --version with VERSION-KEY's text (TOOL's own by default; "mute" prints nothing)
add_fake() {
  local dir="$1" tool="$2" key="${3:-$2}"
  mkdir -p "$dir"
  ver_of "$key" > "$dir/.ver-$tool"
  cat > "$dir/$tool" <<'EOF'
#!/bin/sh
here="$(dirname "$0")"; me="$(basename "$0")"
echo "$me $*" >> "${FAKE_LOG:-/dev/null}"
case "${1:-}" in --version) cat "$here/.ver-$me"; exit 0 ;; esac
exit 0
EOF
  chmod +x "$dir/$tool"
}
# add_npm DIR -- npm: --version, `prefix -g`, and `install -g PKG`, which creates the fake CLI in FAKE_NPM_BINDIR (a dir on the PATH) unless FAKE_NPM_NOBIN is set,
# or fails with FAKE_NPM_FAIL on stderr and exit 243
add_npm() {
  mkdir -p "$1"
  cat > "$1/npm" <<'EOF'
#!/bin/sh
echo "npm $*" >> "${FAKE_LOG:-/dev/null}"
case "${1:-}" in
  --version) echo 10.8.1; exit 0 ;;
  prefix)    echo "${FAKE_NPM_PREFIX:-/opt/fake-npm-prefix}"; exit 0 ;;
  install)
    if [ -n "${FAKE_NPM_FAIL:-}" ]; then printf '%s\n' "$FAKE_NPM_FAIL" >&2; exit 243; fi
    case "${3:-}" in
      @openai/codex)             bin=codex;  ver="codex-cli 0.46.0" ;;
      @anthropic-ai/claude-code) bin=claude; ver="2.1.323 (Claude Code)" ;;
      *) echo "unknown package ${3:-}" >&2; exit 1 ;;
    esac
    if [ -z "${FAKE_NPM_NOBIN:-}" ]; then
      printf '#!/bin/sh\ncase "${1:-}" in --version) echo "%s" ;; esac\nexit 0\n' "$ver" > "$FAKE_NPM_BINDIR/$bin"
      chmod +x "$FAKE_NPM_BINDIR/$bin"
    fi
    echo "added 1 package in 1s"; exit 0 ;;
esac
exit 0
EOF
  chmod +x "$1/npm"
}
# add_uname DIR -- uname that answers FAKE_UNAME (Darwin or Linux) to -s
add_uname() {
  mkdir -p "$1"
  printf '#!/bin/sh\necho "${FAKE_UNAME:-Linux}"\n' > "$1/uname"
  chmod +x "$1/uname"
}

# bin_dir NAME TOOL... -- a fresh fake dir with those tools; prints its path. `npm` is the logging fake with the install behaviour.
bin_dir() {
  local d="$TMP/bin-$1" t
  shift
  rm -rf "$d"; mkdir -p "$d"
  for t in "$@"; do
    case "$t" in npm) add_npm "$d" ;; *) add_fake "$d" "$t" ;; esac
  done
  printf '%s' "$d"
}

# ── runners: OUT is the screen with the terminal's carriage returns dropped, RC the child's status ───────────────────────────────────────────────────
# run_plain BIN SCRIPT [VAR=value ...] [-- ARG...]: SCRIPT runs in bash with install.sh sourced as $1 (HEIMDALL_INSTALL_SOURCE_ONLY, so only its functions load);
# stdout and stderr are files, stdin is /dev/null: nobody can be asked.
run_plain() {
  local bin="$1" script="$2" extra=()
  shift 2
  while [ "$#" -gt 0 ] && [ "$1" != "--" ]; do extra+=("$1"); shift; done
  [ "$#" -eq 0 ] || shift
  : > "$LOG"
  env -i HOME="$HOME_T" PATH="$bin:$SYSBIN" TERM=xterm FAKE_LOG="$LOG" FAKE_NPM_BINDIR="$bin" HEIMDALL_INSTALL_SOURCE_ONLY=1 HEIMDALL_NO_COLOR=1 \
    ${extra[@]+"${extra[@]}"} "$BASH_BIN" -c "$script" _ "$INSTALL" "$@" </dev/null >"$OUT" 2>"$ERR"
  RC=$?
}

DRIVER="$TMP/pty_drive.py"
cat > "$DRIVER" <<'PYEOF'
import os, pty, select, signal, sys, time

# pty_drive.py [--a ANSWER ...] -- command...
# The command runs with a pty for stdout, stderr and its controlling terminal (/dev/tty) and /dev/null for stdin: the way `curl | bash` runs, a script on a pipe
# and a person at a terminal. Each time "[y/N]" appears the driver types the next ANSWER and Enter (an empty ANSWER is just Enter); a question with no answer left
# stays unanswered. The screen goes to stdout; the status is the child's (124: no end within the limit).
argv = sys.argv[1:]
cut = argv.index("--")
opts, cmd = argv[:cut], argv[cut + 1:]
answers = [opts[i + 1] for i in range(0, len(opts), 2) if opts[i] == "--a"]
LIMIT = 25
PROMPT = b"[y/N]"
pid, fd = pty.fork()
if pid == 0:
    try:
        os.dup2(os.open(os.devnull, os.O_RDONLY), 0)
        os.execvp(cmd[0], cmd)
    finally:
        os._exit(127)
screen = bytearray()
seen = 0
status = None
deadline = time.time() + LIMIT
while True:
    if time.time() > deadline:
        os.kill(pid, signal.SIGKILL)
        os.waitpid(pid, 0)
        sys.stdout.write(screen.decode("utf-8", "replace") + "\n[pty driver: no end after %d s]\n" % LIMIT)
        sys.exit(124)
    if status is None:
        done, found = os.waitpid(pid, os.WNOHANG)
        if done:
            status = found
    ready, _, _ = select.select([fd], [], [], 0.05)
    if not ready:
        if status is not None:
            break
        continue
    try:
        data = os.read(fd, 4096)
    except OSError:
        break
    if not data:
        break
    screen += data
    asked = screen.count(PROMPT)
    while seen < asked:
        if seen < len(answers):
            os.write(fd, answers[seen].encode() + b"\n")
        seen += 1
if status is None:
    _, status = os.waitpid(pid, 0)
sys.stdout.write(screen.decode("utf-8", "replace"))
sys.exit(os.WEXITSTATUS(status) if os.WIFEXITED(status) else 128 + os.WTERMSIG(status))
PYEOF

ANS=()
# run_pty BIN SCRIPT [VAR=value ...] [-- ARG...]: as run_plain, at a terminal; the answers to the questions are ANS=(...), set before the call
run_pty() {
  local bin="$1" script="$2" extra=() drv=() a
  shift 2
  while [ "$#" -gt 0 ] && [ "$1" != "--" ]; do extra+=("$1"); shift; done
  [ "$#" -eq 0 ] || shift
  for a in ${ANS[@]+"${ANS[@]}"}; do drv+=(--a "$a"); done
  : > "$LOG"
  "$PY" -I "$DRIVER" ${drv[@]+"${drv[@]}"} -- \
    env -i HOME="$HOME_T" PATH="$bin:$SYSBIN" TERM=xterm FAKE_LOG="$LOG" FAKE_NPM_BINDIR="$bin" HEIMDALL_INSTALL_SOURCE_ONLY=1 HEIMDALL_NO_COLOR=1 \
    ${extra[@]+"${extra[@]}"} "$BASH_BIN" -c "$script" _ "$INSTALL" "$@" >"$OUT" 2>"$ERR"
  RC=$?
  LC_ALL=C tr -d '\r' < "$OUT" > "$OUT.lf" && mv "$OUT.lf" "$OUT"
}

# the scripts the runners hand to bash: install.sh is $1
S_PM='. "$1"; prereq_pm'
S_HINT='. "$1"; shift; prereq_hint "$@"'
S_ROW='. "$1"; shift; prereq_row "$@"'
S_REPORT='. "$1"; shift; prereq_report "$@"'
S_OFFERS='. "$1"; shift; ai_cli_offers "$@"'
S_OFFERS_PIPED='. "$1"; shift; ai_cli_offers "$@" | cat'

# ═════════════════════════════════════════════════════════════════════════════════════════════════════════════════════════════════════════════════
echo "A. the install command is the platform's own"
B_NONE="$(bin_dir none)"
B_BREW="$(bin_dir brew brew)"
for pm_case in "brew|git|brew install git" "brew|node|brew install node" "brew|python3|brew install python" "brew|jq|brew install jq" "brew|gh|brew install gh" \
               "apt|git|sudo apt-get install -y git" "apt|node|sudo apt-get install -y nodejs npm" "apt|jq|sudo apt-get install -y jq" \
               "dnf|node|sudo dnf install -y nodejs npm" "dnf|python3|sudo dnf install -y python3"; do
  pm="${pm_case%%|*}"; rest="${pm_case#*|}"; tool="${rest%%|*}"; want="${rest#*|}"
  run_plain "$B_BREW" "$S_HINT" -- "$tool" "$pm"
  chk "A: $tool on $pm is [$want]" out_has "$want"
done
run_plain "$B_NONE" "$S_HINT" -- jq brew
chk "A: macOS without Homebrew: install Homebrew first, then the same command" out_re 'https://brew\.sh.*brew install jq'
run_plain "$B_NONE" "$S_HINT" -- git brew
chk "A: macOS without Homebrew, git: the Xcode command line tools" out_has 'xcode-select --install'
run_plain "$B_NONE" "$S_HINT" -- gh apt
chk "A: gh off macOS is the GitHub CLI's own install page, not a guess" out_has 'https://github.com/cli/cli#installation'
run_plain "$B_NONE" "$S_HINT" -- jq other
chk "A: an unknown package manager: say so, never invent a command" out_has 'install jq with your package manager'
run_plain "$B_NONE" "$S_HINT" -- node apt
chk "A: node off macOS also names nodejs.org (distro packages lag)" out_has 'https://nodejs.org'
run_plain "$B_NONE" "$S_HINT" -- frobnicate apt
chk "A: a tool with no entry is never given a made-up package" out_has 'install frobnicate with your package manager'

B_DARWIN="$(bin_dir darwin)"; add_uname "$B_DARWIN"
run_plain "$B_DARWIN" "$S_PM" FAKE_UNAME=Darwin
chk "A: Darwin is brew" out_has 'brew'
B_APT="$(bin_dir apt apt-get)"; add_uname "$B_APT"
run_plain "$B_APT" "$S_PM" FAKE_UNAME=Linux
chk "A: Linux with apt-get is apt" out_has 'apt'
B_DNF="$(bin_dir dnf dnf)"; add_uname "$B_DNF"
run_plain "$B_DNF" "$S_PM" FAKE_UNAME=Linux
chk "A: Linux with only dnf is dnf" out_has 'dnf'
B_BARE="$(bin_dir bare)"; add_uname "$B_BARE"
run_plain "$B_BARE" "$S_PM" FAKE_UNAME=Linux
chk "A: Linux with neither is other" out_has 'other'
run_plain "$B_BARE" "$S_PM" FAKE_UNAME=FreeBSD
chk "A: an OS it does not know is other" out_has 'other'

# ═════════════════════════════════════════════════════════════════════════════════════════════════════════════════════════════════════════════════
echo "B. the prerequisites table"
B_ALL="$(bin_dir all git node npm python3 jq gh claude agy codex brew)"
run_plain "$B_ALL" "$S_REPORT" -- brew
chk "B: with everything present the table ends cleanly (exit 0)" rc_is 0
chk "B: it has its title" out_has 'Prerequisites'
chk "B: git shows its version, not the banner around it" out_re '^   \[ok\] git +2\.50\.1$'
chk "B: node shows its version without the v" out_re '^   \[ok\] node +22\.3\.0$'
chk "B: npm shows its version" out_re '^   \[ok\] npm +10\.8\.1$'
chk "B: python3 shows its version" out_re '^   \[ok\] python3 +3\.12\.4$'
chk "B: jq shows its version without the jq- prefix" out_re '^   \[ok\] jq +1\.7\.1$'
chk "B: gh shows its version, the first number of two lines" out_re '^   \[ok\] gh +2\.60\.1$'
chk "B: nothing is missing, so no warning and no install line" out_nre 'continuing without|install:'

B_MUTE="$(bin_dir mute git)"; add_fake "$B_MUTE" jq mute
run_plain "$B_MUTE" "$S_REPORT" -- brew
chk "B: a tool that prints no version is still found, said as found" out_re '^   \[ok\] jq +found$'

B_GITONLY="$(bin_dir gitonly git brew)"
run_plain "$B_GITONLY" "$S_REPORT" -- brew
chk "B: node, npm, python3 and jq missing is NEVER fatal: the table returns 0" rc_is 0
for t in node npm python3 jq; do
  chk "B: $t missing is a [no] row" out_re "^   \[no\] $t +not found"
done
chk "B: git, present, is still a [ok] row beside them" out_re '^   \[ok\] git +2\.50\.1$'
chk "B: node's row says what it is for" out_re 'not found: needed for npx runheimdall and the AI CLIs'
chk "B: node's command is printed for this machine" out_has '        install: brew install node'
chk "B: python3's command is printed" out_has '        install: brew install python'
chk "B: jq's command is printed" out_has '        install: brew install jq'
chk "B: the summary names what the install goes on without, not gh" out_has 'continuing without: node npm python3 jq.'
chk "B: gh, optional, is a row with its command and is not in the summary" out_re '^   \[no\] gh +not found: optional'
chk "B: ...and its command" out_has '        install: brew install gh'
chk "B: nothing was run to install anything" log_lacks 'install'

B_NOGIT="$(bin_dir nogit node npm brew)"
run_plain "$B_NOGIT" "$S_REPORT" -- brew
chk "B: git missing is a [no] row that says it is required" out_re '^   \[no\] git +not found: required'
chk "B: ...with the command to get it" out_has '        install: brew install git'
chk "B: the table itself still returns 0 (main decides, below)" rc_is 0

run_plain "$B_GITONLY" "$S_ROW" FANCY=1 C_GREEN='<G>' C_RED='<R>' C_GOLD='<Y>' C_RESET='<0>' -- ok git 2.50.1
chk "B: a colour terminal gets a green ✓" out_has '   <G>✓<0> git'
run_plain "$B_GITONLY" "$S_ROW" FANCY=1 C_GREEN='<G>' C_RED='<R>' C_GOLD='<Y>' C_RESET='<0>' -- need git "not found"
chk "B: a required miss is a red ✗" out_has '   <R>✗<0> git'
run_plain "$B_GITONLY" "$S_ROW" FANCY=1 C_GREEN='<G>' C_RED='<R>' C_GOLD='<Y>' C_RESET='<0>' -- warn jq "not found"
chk "B: a recommended or optional miss is a gold ✗" out_has '   <Y>✗<0> jq'

# ═════════════════════════════════════════════════════════════════════════════════════════════════════════════════════════════════════════════════
echo "C. the AI CLIs with nobody to ask"
run_plain "$B_ALL" "$S_OFFERS" -- brew
chk "C: all three present: exit 0" rc_is 0
chk "C: Claude Code shows its version" out_re '^   \[ok\] Claude Code +2\.1\.323$'
chk "C: Antigravity shows its version" out_re '^   \[ok\] Antigravity \(agy\) +0\.3\.0$'
chk "C: Codex shows its version" out_re '^   \[ok\] OpenAI Codex CLI +0\.46\.0$'
chk "C: present means no question and no install line" out_nre '\[y/N\]|install:|get it:'
chk "C: and npm was never touched" log_lacks 'npm'

B_NOCODEX="$(bin_dir nocodex git node npm claude agy brew)"
run_plain "$B_NOCODEX" "$S_OFFERS" -- brew
chk "C: codex missing with nobody to ask: exit 0, the install goes on" rc_is 0
chk "C: Codex is a [no] row, optional" out_re '^   \[no\] OpenAI Codex CLI +not installed \(optional\)$'
chk "C: the command to run later is printed" out_has '        install: npm install -g @openai/codex'
chk "C: no question is asked" out_lacks '[y/N]'
chk "C: and NOTHING is installed" log_lacks 'npm install'

B_NOAGY="$(bin_dir noagy git node npm claude codex brew)"
run_plain "$B_NOAGY" "$S_OFFERS" -- brew
chk "C: agy missing: the vendor download URL is printed" out_has '        get it: https://antigravity.google/download'
chk "C: ...with no guessed command for it" out_nre 'npm install -g [^ ]*(agy|antigravity)|brew install [^ ]*(agy|antigravity)'
chk "C: ...and no npm call at all" log_lacks 'npm install'

B_NOCLAUDE="$(bin_dir noclaude git node npm agy codex brew)"
run_plain "$B_NOCLAUDE" "$S_OFFERS" -- brew
chk "C: claude missing: marked as required by hmd" out_re '^   \[no\] Claude Code +not installed \(required by hmd\)$'
chk "C: ...with the npm command" out_has '        install: npm install -g @anthropic-ai/claude-code'
chk "C: ...installing nothing" log_lacks 'npm install'

B_NONPM="$(bin_dir nonpm git claude agy brew)"
run_plain "$B_NONPM" "$S_OFFERS" -- brew
chk "C: codex missing and no npm: say how to get npm first, then the command" out_has '        install: brew install node, then: npm install -g @openai/codex'
chk "C: ...exit 0" rc_is 0

# ═════════════════════════════════════════════════════════════════════════════════════════════════════════════════════════════════════════════════
echo "D. the AI CLIs at a terminal (stdin is /dev/null, the answer comes from /dev/tty)"
ANS=()
run_pty "$B_ALL" "$S_OFFERS" -- brew
chk "D: all present at a terminal: exit 0" rc_is 0
chk "D: ...no question" out_lacks '[y/N]'
chk "D: ...npm never called" log_lacks 'npm'

B_D="$(bin_dir d git node npm claude agy brew)"
ANS=(y)
run_pty "$B_D" "$S_OFFERS" -- brew
chk "D: codex missing, answer y: exit 0" rc_is 0
chk "D: the question names the CLI" out_has 'Install OpenAI Codex CLI? [y/N]'
chk "D: it asked once" out_count '[y/N]' 1
chk "D: y ran exactly npm install -g @openai/codex" log_has 'npm install -g @openai/codex'
chk "D: ...and only that" out_lacks 'claude-code'
chk "D: the new CLI is shown with its version" out_re '^   \[ok\] OpenAI Codex CLI +0\.46\.0 \(just installed\)$'
chk "D: the answer came from the terminal while stdin was /dev/null" out_has 'Installing OpenAI Codex CLI'
rm -f "$B_D/codex"

ANS=(Y)
run_pty "$B_D" "$S_OFFERS" -- brew
chk "D: a capital Y is a yes" log_has 'npm install -g @openai/codex'
rm -f "$B_D/codex"
ANS=(yes)
run_pty "$B_D" "$S_OFFERS" -- brew
chk "D: yes is a yes" log_has 'npm install -g @openai/codex'
rm -f "$B_D/codex"

ANS=(n)
run_pty "$B_D" "$S_OFFERS" -- brew
chk "D: answer n: exit 0, the install goes on" rc_is 0
chk "D: n installs nothing" log_lacks 'npm install'
chk "D: n still leaves the command to run later on the screen" out_has '        install: npm install -g @openai/codex'
ANS=("")
run_pty "$B_D" "$S_OFFERS" -- brew
chk "D: Enter alone is No: the default" log_lacks 'npm install'
chk "D: ...and the install goes on" rc_is 0
ANS=(maybe)
run_pty "$B_D" "$S_OFFERS" -- brew
chk "D: any other word is No" log_lacks 'npm install'

B_D2="$(bin_dir d2 git node npm agy brew)"
ANS=(y n)
run_pty "$B_D2" "$S_OFFERS" -- brew
chk "D: claude and codex both missing: one question each" out_count '[y/N]' 2
chk "D: the first is about Claude Code" out_has 'Install Claude Code? [y/N]'
chk "D: y then n installs Claude Code only" log_has 'npm install -g @anthropic-ai/claude-code'
chk "D: ...and not Codex" log_lacks '@openai/codex'
rm -f "$B_D2/claude"

B_D3="$(bin_dir d3 git node npm claude brew)"
ANS=(y)
run_pty "$B_D3" "$S_OFFERS" -- brew
chk "D: agy missing at a terminal: never a question about it (only codex asks)" out_count '[y/N]' 1
chk "D: ...the URL is still printed" out_has 'https://antigravity.google/download'
rm -f "$B_D3/codex"

ANS=(y)
run_pty "$B_D" "$S_OFFERS" FAKE_NPM_FAIL="npm error code EACCES
npm error syscall mkdir
npm error path /usr/local/lib/node_modules/@openai
npm error errno -13
npm error Error: EACCES: permission denied, mkdir '/usr/local/lib/node_modules/@openai'" -- brew
chk "D: an npm EACCES failure does not stop the install: exit 0" rc_is 0
chk "D: it says npm failed, with the exit status" out_has 'npm install -g @openai/codex failed (exit 243)'
chk "D: it shows what npm said" out_has "EACCES: permission denied"
chk "D: it prints the fix" out_has 'npm config set prefix ~/.npm-global'
chk "D: ...and the npm docs page" out_has 'https://docs.npmjs.com/resolving-eacces-permissions-errors-when-installing-packages-globally'
chk "D: ...and says it carries on without it" out_has 'continuing without OpenAI Codex CLI'
chk "D: the failed install did not leave a CLI behind" test ! -e "$B_D/codex"
ANS=(y)
run_pty "$B_D" "$S_OFFERS" FAKE_NPM_FAIL="npm error network request failed" -- brew
chk "D: another npm failure: reported, no EACCES advice it does not apply to" out_lacks 'npm config set prefix'
chk "D: ...and the install goes on" rc_is 0

ANS=(y)
run_pty "$B_D" "$S_OFFERS" FAKE_NPM_NOBIN=1 FAKE_NPM_PREFIX=/opt/fake-npm-prefix -- brew
chk "D: npm succeeds but the CLI is not on PATH: said, with npm's own bin dir" out_has 'installed, but codex is not on PATH yet: add /opt/fake-npm-prefix/bin to PATH'
chk "D: ...exit 0" rc_is 0

# ═════════════════════════════════════════════════════════════════════════════════════════════════════════════════════════════════════════════════
echo "E. a terminal that is asked not to ask"
ANS=()
run_pty "$B_D" "$S_OFFERS" HEIMDALL_NONINTERACTIVE=1 -- brew
chk "E: HEIMDALL_NONINTERACTIVE=1 at a terminal: no question" out_lacks '[y/N]'
chk "E: ...nothing installed" log_lacks 'npm install'
chk "E: ...the command is printed" out_has '        install: npm install -g @openai/codex'
chk "E: ...exit 0" rc_is 0
run_pty "$B_D" "$S_OFFERS" CI=true -- brew
chk "E: CI=true at a terminal: no question, nothing installed" out_nre '\[y/N\]'
chk "E: ...nothing installed (CI)" log_lacks 'npm install'
ANS=(n)
run_pty "$B_D" "$S_OFFERS" CI=0 -- brew
chk "E: CI=0 is not CI: the question is asked" out_has 'Install OpenAI Codex CLI? [y/N]'
chk "E: ...and n installs nothing" log_lacks 'npm install'
ANS=()
for flag in --yes -y --non-interactive; do
  run_pty "$B_D" "$S_OFFERS" -- brew "$flag"
  chk "E: $flag at a terminal: no question" out_lacks '[y/N]'
  chk "E: $flag installs nothing" log_lacks 'npm install'
done
run_pty "$B_D" "$S_OFFERS" TERM=dumb -- brew
chk "E: TERM=dumb at a terminal: no question" out_lacks '[y/N]'
chk "E: ...nothing installed (dumb)" log_lacks 'npm install'
run_pty "$B_D" "$S_OFFERS_PIPED" -- brew
chk "E: stdout piped while a terminal exists (the log of a script): no question" out_lacks '[y/N]'
chk "E: ...nothing installed (piped)" log_lacks 'npm install'
chk "E: ...the command is still printed" out_has '        install: npm install -g @openai/codex'

# ═════════════════════════════════════════════════════════════════════════════════════════════════════════════════════════════════════════════════
echo "F. the real installer: hard requirements"
# run_main BIN [VAR=value ...]  (plain: stdout is a file)         run_main_pty BIN [VAR=value ...]  (at a terminal; answers in ANS)
MAIN_ENV=(HEIMDALL_REPO="$TMP/no-such-repo" HEIMDALL_REF=v0.0.0 HEIMDALL_NO_DREAM_SCHEDULE=1)
run_main() {
  local bin="$1"; shift
  : > "$LOG"
  env -i HOME="$HOME_T" PATH="$bin:$SYSBIN" TERM=xterm FAKE_LOG="$LOG" FAKE_NPM_BINDIR="$bin" HEIMDALL_NO_COLOR=1 "${MAIN_ENV[@]}" \
    "$@" "$BASH_BIN" "$INSTALL" </dev/null >"$OUT" 2>"$ERR"
  RC=$?
}
run_main_pty() {
  local bin="$1" drv=() a
  shift
  for a in ${ANS[@]+"${ANS[@]}"}; do drv+=(--a "$a"); done
  : > "$LOG"
  "$PY" -I "$DRIVER" ${drv[@]+"${drv[@]}"} -- \
    env -i HOME="$HOME_T" PATH="$bin:$SYSBIN" TERM=xterm FAKE_LOG="$LOG" FAKE_NPM_BINDIR="$bin" HEIMDALL_NO_COLOR=1 "${MAIN_ENV[@]}" \
    "$@" "$BASH_BIN" "$INSTALL" >"$OUT" 2>"$ERR"
  RC=$?
  LC_ALL=C tr -d '\r' < "$OUT" > "$OUT.lf" && mv "$OUT.lf" "$OUT"
}
home_empty() { [ -z "$(ls -A "$HOME_T" 2>/dev/null)" ]; }

B_F1="$(bin_dir f1 node npm python3 jq claude brew)"
add_uname "$B_F1"
rm -rf "${HOME_T:?}"/* "$HOME_T"/.[!.]* 2>/dev/null
run_main "$B_F1" FAKE_UNAME=Darwin
chk "F: git missing: the installer stops (exit 1)" rc_is 1
chk "F: ...the table already named it" out_re '^   \[no\] git +not found: required'
chk "F: ...it says so as a failure" out_has 'git not found'
chk "F: ...and names the command for this machine (brew is on this PATH)" out_has 'install it: brew install git'
chk "F: ...before anything was fetched or written: HOME is still empty" home_empty
chk "F: ...and no AI CLI question or install came first" out_lacks 'AI coding CLIs'

B_F2="$(bin_dir f2 git node npm python3 jq agy codex)"
add_uname "$B_F2"
# a git that answers --version and fails every clone: past the preflight the run ends at the fetch, offline and instantly
cat > "$B_F2/git" <<'EOF'
#!/bin/sh
echo "git $*" >> "${FAKE_LOG:-/dev/null}"
case "${1:-}" in --version) echo "git version 2.50.1"; exit 0 ;; esac
echo "fatal: unable to access the remote (fake git)" >&2
exit 128
EOF
chmod +x "$B_F2/git"
ANS=(n)
run_main_pty "$B_F2" FAKE_UNAME=Linux
chk "F: claude missing at a terminal, answer n: the old hard stop (exit 1)" rc_is 1
chk "F: ...it asked" out_has 'Install Claude Code? [y/N]'
chk "F: ...and the failure is the same one as ever" out_has 'Claude Code not found'
chk "F: ...with the npm command as the fix" out_has 'npm install -g @anthropic-ai/claude-code'
chk "F: ...nothing was installed" log_lacks 'npm install'

ANS=(y)
run_main_pty "$B_F2" FAKE_UNAME=Linux
chk "F: claude missing at a terminal, answer y: it is installed with npm" log_has 'npm install -g @anthropic-ai/claude-code'
chk "F: ...and the run goes on past the version check, to the fetch" out_has 'Fetching Heimdall (v0.0.0)'
chk "F: ...to the fetch, which the fake git fails offline (exit 1)" rc_is 1
rm -f "$B_F2/claude"
home_empty || rm -rf "${HOME_T:?}"/* "$HOME_T"/.[!.]* 2>/dev/null

# G: a version probe leaves nothing behind. codex (0.180) creates $CODEX_HOME, ~/.codex by default, even for `--version`.
G_DIR="$(mktemp -d "${TMPDIR:-/tmp}/prereq-codex.XXXXXX")"
mkdir -p "$G_DIR/bin" "$G_DIR/home" "$G_DIR/tmp"
printf '%s\n' '#!/bin/sh' 'd="${CODEX_HOME:-$HOME/.codex}"' 'mkdir -p "$d/tmp/arg0"' 'echo "codex-cli 0.180.0"' > "$G_DIR/bin/codex"
chmod +x "$G_DIR/bin/codex"
G_VER="$(env -u CODEX_HOME HOME="$G_DIR/home" TMPDIR="$G_DIR/tmp" PATH="$G_DIR/bin:$PATH" HEIMDALL_INSTALL_SOURCE_ONLY=1 bash -c '. "$1"; prereq_version codex' _ "$(cd "$(dirname "$0")/.." && pwd)/install.sh" 2>/dev/null)"
chk "G: the codex version is still read" test "$G_VER" = 0.180.0
chk "G: ...and asking for it creates no ~/.codex" test ! -e "$G_DIR/home/.codex"
chk "G: ...and leaves no temporary folder" test -z "$(ls -A "$G_DIR/tmp")"
rm -rf "${G_DIR:?}"

echo
echo "install-prereqs: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
