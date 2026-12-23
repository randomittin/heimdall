# shellcheck shell=bash
# Sourced by the workflow-YAML suites. Defines a python3() function bound to
# the first interpreter that has PyYAML, so a PATH-first python3 without it
# (e.g. Homebrew's PEP 668 python) does not make the suites FAIL or abort.
# No PyYAML anywhere: python3 stays the PATH one and the suite's own check reports it.
_yaml_py=""
for _c in "$(command -v python3 2>/dev/null)" /usr/bin/python3 /opt/homebrew/bin/python3 /usr/local/bin/python3 "$(command -v pyenv >/dev/null 2>&1 && pyenv which python3 2>/dev/null)" "$HOME/.pyenv/shims/python3"; do
  [ -n "$_c" ] && [ -x "$_c" ] && "$_c" -c 'import yaml' >/dev/null 2>&1 && { _yaml_py="$_c"; break; }
done
if [ -n "$_yaml_py" ]; then
  python3() { "$_yaml_py" "$@"; }
fi
