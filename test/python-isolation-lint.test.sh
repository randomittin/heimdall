#!/usr/bin/env bash
# test/python-isolation-lint.test.sh
#
# test/python_isolation_lint.py states the rule (the current directory, which is whatever repository is open, never reaches
# sys.path) and checks bin/, hooks/, sentinels/ and sidecars/ against it.
#
# PROOFS: the plugin has no finding.
# MUTANTS: every unisolated shape, written into a scratch tree, is reported; every allowed shape is not.

set -uo pipefail

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$SELF_DIR/.." && pwd)"
LINT="$SELF_DIR/python_isolation_lint.py"

PASS=0; FAIL=0
ok()  { printf '  \033[32mPASS\033[0m %s\n' "$1"; PASS=$((PASS + 1)); }
bad() { printf '  \033[31mFAIL\033[0m %s\n' "$1"; FAIL=$((FAIL + 1)); }

command -v python3 >/dev/null 2>&1 || { echo "FATAL: python3 required"; exit 1; }
T="$(mktemp -d "${TMPDIR:-/tmp}/hmd-py-lint.XXXXXX")" || exit 1
trap 'rm -rf "$T"' EXIT

if out="$(python3 -I "$LINT" "$REPO")"; then ok "the plugin starts no python with the current directory on sys.path"
else bad "unisolated python in the plugin:"; printf '%s\n' "$out"; fi

P='import sys; sys.path[:] = [p for p in sys.path if p]'
G='case ":${PYTHONPATH-}:" in *::*|*:[!/]*) unset PYTHONPATH ;; esac'

# one_file <name> <text>: a scratch plugin holding only that file, linted. Prints the findings.
one_file() {
  rm -rf "$T/tree"; mkdir -p "$T/tree/bin"; printf '%s\n' "$2" > "$T/tree/bin/$1"
  python3 -I "$LINT" "$T/tree"
}
reported() { if one_file "$2" "$3" >/dev/null; then bad "not reported: $1"; else ok "reported: $1"; fi; }
accepted() { if o="$(one_file "$2" "$3")"; then ok "accepted: $1"; else bad "refused: $1 -> $o"; fi; }

SH='#!/usr/bin/env bash'
reported "bare -c"                          a.sh "$SH"$'\n''python3 -c "import json"'
reported "variable interpreter, -c"         a.sh "$SH"$'\n''"$PY" -c '\''import json'\'''
reported "program on stdin"                 a.sh "$SH"$'\n''"$PY" - "$X" <<'\''PY'\'''$'\n''import json'$'\n''PY'
reported "heredoc without the dash"         a.sh "$SH"$'\n''python3 <<'\''PY'\'''$'\n''import json'$'\n''PY'
reported "program from a pipe"              a.sh "$SH"$'\n''printf x | "$PY"'
reported "-m"                               a.sh "$SH"$'\n''python3 -m json.tool'
reported "-E -m"                            a.sh "$SH"$'\n''python3 -E -m json.tool'
reported "-E -c without the prelude"        a.sh "$SH"$'\n''python3 -E -c "import json"'
reported "prelude without -E or the guard"  a.sh "$SH"$'\n'"python3 -c '$P; import json'"
reported "an interpreter under any name"    a.sh "$SH"$'\n''"$1" -c pass'
reported "a relative script path"           a.sh "$SH"$'\n''python3 bin/tool.py'
reported "a generated script in TMPDIR"     a.sh "$SH"$'\n''f="$(mktemp)"'$'\n''python3 "$f"'
reported "an empty PYTHONPATH entry"        a.sh "$SH"$'\n'"$G"$'\n''PYTHONPATH="$L:${PYTHONPATH:-}" "$PY" "$LIB"'
reported "a kept PYTHONPATH, no guard"      a.sh "$SH"$'\n''PYTHONPATH="$L${PYTHONPATH:+:$PYTHONPATH}" "$PY" "$LIB"'
reported "python starting python -c"        a.py $'import subprocess, sys\nsubprocess.run([sys.executable, "-c", "import json"])'
reported "python starting python -m"        a.py $'import subprocess, sys\nsubprocess.run([sys.executable, "-m", "pip"])'
reported "a shell string built in python"   a.py $'import os\nos.system("python3 -c \'import json\'")'
reported "argv list inside a heredoc"       a.sh "$SH"$'\n''"$PY" -I - <<'\''PY'\'''$'\n''import subprocess, sys'$'\n''subprocess.run([sys.executable, "-c", "x"])'$'\n''PY'
reported "a command in a JSON config"       a.json '{"command": "python3", "args": ["bin/tool"]}'

accepted "-I -c"                            a.sh "$SH"$'\n''python3 -I -c "import json"'
accepted "-I on stdin"                      a.sh "$SH"$'\n''"$PY" -I - <<'\''PY'\'''$'\n''import json'$'\n''PY'
accepted "-E with the prelude"              a.sh "$SH"$'\n'"python3 -E -c '$P; import json'"
accepted "guard, then the prelude"          a.sh "$SH"$'\n'"$G"$'\n''"$PY" - <<'\''PY'\'''$'\n'"$P"$'\n''PY'
accepted "a generated script with -I"       a.sh "$SH"$'\n''f="$(mktemp)"'$'\n''python3 -I ${PYTHONDONTWRITEBYTECODE:+-B} "$f"'
accepted "a plugin file"                    a.sh "$SH"$'\n''"$PY" "$LIB_DIR/tool.py" "$X_PY" "$@"'
accepted "guard and a safe PYTHONPATH"      a.sh "$SH"$'\n'"$G"$'\n''PYTHONPATH="$L${PYTHONPATH:+:$PYTHONPATH}" "$PY" "$LIB"'
accepted "mentions that start nothing"      a.sh "$SH"$'\n''command -v python3 >/dev/null 2>&1 || echo "python3 not found"'
accepted "python starting python -I"        a.py $'import subprocess, sys\nsubprocess.run([sys.executable, "-I", "-c", "import json"])'
accepted "a JSON command with -E"           a.json '{"command": "python3", "args": ["-E", "bin/tool"]}'

# -I and -E drop PYTHONDONTWRITEBYTECODE, so a start that loads hmd modules hands it on.
B='${PYTHONDONTWRITEBYTECODE:+-B}'
M='import sys; sys.path.insert(0, sys.argv[1]); import thing'
reported "-I loading a module, variable dropped"   a.sh "$SH"$'\n'"python3 -I -c '$M' d"
accepted "-I loading a module, variable handed on" a.sh "$SH"$'\n'"python3 -I $B -c '$M' d"
reported "-I on a file held in a variable"         a.sh "$SH"$'\n''python3 -I "$tool" init'
reported "handing it on does not isolate"          a.sh "$SH"$'\n'"python3 $B -c 'import json'"
reported "python starting an isolated file"        a.py $'import subprocess, sys\nsubprocess.run([sys.executable, "-I", TOOL])'
accepted "python handing the variable on"          a.py $'import os, subprocess, sys\nsubprocess.run([sys.executable, "-I", *(["-B"] if os.environ.get("PYTHONDONTWRITEBYTECODE") else []), TOOL])'

# A vendored copy: its listed line passes only while vendor.lock.json locks the file, and anything new in it is reported.
vendored() {
  rm -rf "$T/tree"; mkdir -p "$T/tree/bin" "$T/tree/vendor"; printf '%s\n' "$2" > "$T/tree/bin/heimdall-statusline"
  printf '{"repos": [{"paths": [%s]}]}\n' "$1" > "$T/tree/vendor/vendor.lock.json"; python3 -I "$LINT" "$T/tree"
}
LISTED="$SH"$'\n''printf '\''%s'\'' "$blob" | "$PY3" -c '\''import json'\'''
if o="$(vendored '"bin/heimdall-statusline"' "$LISTED")"; then ok "accepted: the listed line of a vendored copy"
else bad "refused: the listed line of a vendored copy -> $o"; fi
if vendored '"bin/heimdall-statusline"' "$LISTED"$'\n''python3 -c "import json"' >/dev/null; then bad "not reported: a new start in a vendored copy"
else ok "reported: a new start in a vendored copy"; fi
if vendored '"bin/other"' "$LISTED" >/dev/null; then bad "not reported: a listed line in a file that is not vendored"
else ok "reported: a listed line in a file that is not vendored"; fi

printf '\npython-isolation-lint: %d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
