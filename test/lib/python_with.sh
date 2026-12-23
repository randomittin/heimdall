# shellcheck shell=bash
# python_with.sh: bind python3 to an interpreter that can import the module a suite's fixtures need.
#
# WHY. The python3 first on a developer's PATH is often Homebrew's (PEP 668: it ships no pytest and no PyYAML) while another
# interpreter on the same box (pyenv's) has both. A suite that needs the module then failed its preflight, or SKIPped, although a
# capable interpreter was one directory away. It now runs for real, on that interpreter.
#
# HOW TO USE (in the suite's own shell, not inside $( ... ), or the definition dies with the subshell; bash 3.2 safe):
#
#   . "$HERE/lib/python_with.sh"
#   python_with pytest               # python3 is now the first interpreter that can import pytest
#   python_with_pin "$TMP/pybin"     # only when the suite starts programs that look python3 up on PATH themselves
#
# python_with <module> tries every python3 on PATH, then /usr/bin, Homebrew, /usr/local, `pyenv which python3` and the pyenv
# launcher, and stops at the first that imports <module>:
#   - it is the python3 PATH already gives: nothing is defined and the suite behaves exactly as before (CI, a box whose PATH is right);
#   - it is another one: python3() becomes a function bound to that interpreter's real path (so it keeps working once the suite
#     moves HOME, which a pyenv launcher does not);
#   - none can: python3 stays the PATH one, python_with returns 1, and the suite's own check says what is missing (SKIP or failure).
# A function is invisible to a program the suite starts (`exec python3` in a script skips functions, and so does any child
# process), so python_with_pin <dir> writes <dir>/python3, a launcher that execs the winner, and puts <dir> first on PATH.
# A launcher and not a symlink: the winner keeps its own path as sys.executable, which a venv winner needs to find its pyvenv.cfg.

python_with() { # <module>
  local mod="${1:?python_with: needs a module name}" first cand exe list
  first="$(type -P python3 2>/dev/null)"
  _PYTHON_WITH_EXE=""
  list="$(type -ap python3 2>/dev/null)
/usr/bin/python3
/opt/homebrew/bin/python3
/usr/local/bin/python3
$(command -v pyenv >/dev/null 2>&1 && pyenv which python3 2>/dev/null)
${HOME:-/nonexistent}/.pyenv/shims/python3"
  while IFS= read -r cand; do
    [ -n "$cand" ] && [ -x "$cand" ] || continue
    exe="$("$cand" -c 'import sys; __import__(sys.argv[1]); print(sys.executable)' "$mod" 2>/dev/null)" || continue
    [ -n "$exe" ] || continue
    if [ "$cand" != "$first" ]; then
      _PYTHON_WITH_EXE="$exe"
      # shellcheck disable=SC2329  # called by the suite that sources this file; ShellCheck cannot see that from here
      python3() { "$_PYTHON_WITH_EXE" "$@"; }
    fi
    return 0
  done <<EOF
$list
EOF
  return 1
}

python_with_pin() { # <dir>: nothing to do unless python_with bound python3 to another interpreter
  [ -n "${_PYTHON_WITH_EXE:-}" ] || return 0
  mkdir -p "$1" || return 1
  printf '#!/bin/sh\nexec %q "$@"\n' "$_PYTHON_WITH_EXE" >"$1/python3" || return 1
  chmod +x "$1/python3" || return 1
  PATH="$1:$PATH"
  export PATH
}
