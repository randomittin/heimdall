# shellcheck shell=bash
# account_python.sh: a python3 whose account database names a stand-in home for this account. Sourced; bash 3.2 safe.
#
# hmd reads the account's own home (approvals, pairing, account sync) from the account database, which no variable moves, so a suite about
# those needs a stand-in entry or it would use the person's real ~/.heimdall. hmd starts python isolated (-I, since 5d6d28b): a sitecustomize
# on PYTHONPATH no longer reaches it. One in the site-packages of an environment of its own does, isolated or not (only -S leaves it out).
#
#   account_python DIR    makes DIR/bin/python3 from the python3 on PATH, with the packages that one has. Where UC_PWD_HOME is set, the home of
#                         every account is that directory. Put DIR/bin first on PATH and set HMD_PYTHON=DIR/bin/python3. A link to it is not
#                         enough: python finds its environment by the path it was started with.
# The suite still has to see the stand-in in effect before it runs anything.
account_python() {
  local site
  python3 -I -m venv --without-pip "$1" || return 1
  site="$("$1/bin/python3" -I -c 'import site; print(site.getsitepackages()[0])')" && [ -d "$site" ] || return 1
  python3 -I -c 'import site; print("\n".join(site.getsitepackages()))' > "$site/base.pth" || return 1
  cat > "$site/sitecustomize.py" <<'PY'
import os
import pwd

_home = os.environ.get("UC_PWD_HOME")
if _home:
    _lookup = pwd.getpwuid

    def getpwuid(uid):
        e = _lookup(uid)
        return pwd.struct_passwd((e.pw_name, e.pw_passwd, e.pw_uid, e.pw_gid, e.pw_gecos, _home, e.pw_shell))

    pwd.getpwuid = getpwuid
PY
}
