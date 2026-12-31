#!/usr/bin/env bash
# test/secret-scan.test.sh: bin/secret-scan, the check of what is staged before a commit. A key is refused, a clean change passes, and a check that could not look
# at anything is not a pass. The same in an installed copy, which holds only the files release/runtime-files.txt names.
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/own-home.sh" || exit 1   # homes of its own; red when the person's own hmd folder changed
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
command -v gitleaks >/dev/null 2>&1 || { echo "gitleaks required (the check runs it)" >&2; exit 2; }
# shellcheck source=test/lib/repo-trust-fixture.sh
. "$ROOT/test/lib/repo-trust-fixture.sh"

KEY="sk_""live_$(head -c 4000 /dev/urandom | LC_ALL=C tr -dc 'A-Za-z0-9' | cut -c1-40)"    # made here, so that no key is in this file
staged() { # staged NAME LINE: a repository with LINE in a file that is about to be committed
  git init -q "$W/$1"; printf '%s\n' "$2" > "$W/$1/config.py"; git -C "$W/$1" add config.py
}
scan() { ( cd "$W/$2" && "$1/bin/secret-scan" ) > "$W/said" 2>&1; RC=$?; }      # scan COPY-OF-HMD REPO: the answer in RC, the words in $W/said
said() { grep -q "$1" "$W/said" || { cat "$W/said"; return 1; }; }
staged planted "STRIPE_KEY = \"$KEY\""
staged clean "DEBUG = True"
installed() { # installed NAME: the scripts of a default install
  mkdir -p "$W/$1"; grep '^bin/' "$ROOT/release/runtime-files.txt" > "$W/list"; tar -C "$ROOT" -cf - -T "$W/list" | tar -C "$W/$1" -xf -
}
installed copy

for hmd in "$ROOT" "$W/copy"; do
  echo "== $([ "$hmd" = "$ROOT" ] && echo "the checkout" || echo "an installed copy") =="
  scan "$hmd" planted
  want    "a staged key is refused" test "$RC" = 1
  want    "because it was found" said "gitleaks detected a secret"
  scan "$hmd" clean
  want    "a clean change passes" test "$RC" = 0
done

echo "== when git does not say what is staged =="
staged held "STRIPE_KEY = \"$KEY\""
marker "$W/programs/theirs" theirs; git -C "$W/held" config core.fsmonitor "$W/programs/theirs"
printf '[filter "a=b"]\n\tclean = %s\n' "$W/programs/theirs" >> "$W/held/.git/config"     # with this name it cannot be switched off, so git does not run (bin/lib/hmd_repo_git.py)
scan "$ROOT" held
want    "the commit is refused" test "$RC" = 2
want    "with the reason" said "nothing could be scanned"
wantnot "and no key is claimed to be found" grep -q "detected a secret" "$W/said"
want    "nothing the repository names has run" test ! -s "$RAN"
trust_repo "$W/held"; scan "$ROOT" held
want    "once the repository is trusted the key is found" test "$RC" = 1
staged warned "STRIPE_KEY = \"$KEY\""; printf '!a.txt text\n' > "$W/warned/.gitattributes"      # git warns about such a line in every command
want    "(git has a warning)" eval '[ -n "$(git -C "$W/warned" diff --staged 2>&1 >/dev/null)" ]'
scan "$ROOT" warned
want    "a warning does not hide the key" test "$RC" = 1
mkdir "$W/nowhere"; HUB="$W/hub"
[ -n "$HUB" ] || { echo "FATAL: HUB path empty" >&2; exit 1; }
git init -q --bare "$HUB"
for place in nowhere hub; do
  scan "$ROOT" "$place"
  want  "nothing is staged where there is no work tree, so nothing is refused ($place)" test "$RC" = 0
done

echo "== a clone without all the objects =="
git init -q "$W/up"; git -C "$W/up" config uploadpack.allowFilter true; git -C "$W/up" config uploadpack.allowAnySHA1InWant true
for n in one two; do
  printf '%s\n' "$n" > "$W/up/a.txt"; git -C "$W/up" add a.txt; git -C "$W/up" commit -q -m "$n"
  [ "$n" = two ] || git clone -q --filter=blob:none "file://$W/up" "$W/part"
done
git -C "$W/part" fetch -q; git -C "$W/part" reset -q --soft origin/main      # the diff needs the newer a.txt, which is not here
printf 'STRIPE_KEY = "%s"\n' "$KEY" > "$W/part/config.py"; git -C "$W/part" add config.py
want    "(one is missing)" eval 'git -C "$W/part" rev-list --objects --all --missing=print | grep -q "^?"'
scan "$ROOT" part
want    "it is fetched, and the staged key is found" test "$RC" = 1

echo "== the demo's staged failure is a real one =="
arc() { ( cd "$W/nowhere" && env -u HEIMDALL_NO_INTRO TERM=xterm python3 -I -B "$ROOT/test/lib/tty_run.py" -- "$W/$1/bin/heimdall-demo" "$W/demo" --intro --dry ) > "$W/said" 2>&1; }
arc copy
want    "it shows the catch" said "secret-scan barred it"
installed partial; rm "$W/partial/bin/lib/hmd_repo_git.py"      # git then does not run at all
arc partial
want    "when the check could not look, the demo says so" said "nothing could be scanned"
wantnot "and shows no catch" grep -qE "DENIAL|caught|barred" "$W/said"

echo
echo "secret-scan: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
