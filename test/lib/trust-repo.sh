#!/usr/bin/env bash
# test/lib/trust-repo.sh: trust_repo DIR gives the scratch repository DIR the person's yes without a terminal: what `hmd trust` calls once it knows a person is there.
# The command line has no such door. The answer goes to the home the suite has set (HEIMDALL_HOME, else HOME/.heimdall); the account's real one is refused.
_TRUST_LIB="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../bin/lib" && pwd -P)"
trust_repo() {
  python3 -I -B -c 'import os, pwd, sys
sys.path.insert(0, sys.argv[1])
import hmd_repo_trust
home = os.environ.get("HEIMDALL_HOME") or os.path.join(os.path.expanduser("~"), ".heimdall")
if os.path.realpath(home) == os.path.realpath(os.path.join(pwd.getpwuid(os.getuid()).pw_dir, ".heimdall")):
    sys.exit("trust_repo: this suite has no home of its own")
sys.exit(0 if hmd_repo_trust.grant(sys.argv[2], "person") else 1)' "$_TRUST_LIB" "$1"
}
