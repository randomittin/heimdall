#!/usr/bin/env bash
# test/secret-scan.test.sh: bin/secret-scan, the check of what is staged before a commit. A key is refused, whatever folder the commit is made from and whatever the
# file's attributes say, a clean change passes, and a check that could not look at everything is not a pass. The same in an installed copy, which holds only the files
# release/runtime-files.txt names.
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

echo "== every staged file is looked at, from any folder and whatever its attributes say =="
mkdir "$W/planted/sub"; scan "$ROOT" planted/sub
want    "from a folder further down the key at the top is found" test "$RC" = 1
staged ruled "x = 1"; mkdir "$W/ruled/sub"; printf 'HOUSE-RULE\n' > "$W/ruled/sub/a.txt"
printf "[[rules]]\nid = 'house'\nregex = 'HOUSE-[A-Z]+'\n" > "$W/ruled/.gitleaks.toml"; git -C "$W/ruled" add .
scan "$ROOT" ruled/sub
want    "and the .gitleaks.toml at the top counts there too" test "$RC" = 1
marked() { # marked NAME ATTRIBUTES [FILE]: a repository with the key in a file that has these attributes
  staged "$1" "STRIPE_KEY = \"$KEY\""; printf '*.py %s\n' "$2" > "$W/$1/${3:-.gitattributes}"
}
marked nodiff -diff; marked binary binary; marked private -diff .git/info/attributes
marked driver diff=x; git -C "$W/driver" config diff.x.binary true
marked converted diff=x; git -C "$W/converted" config diff.x.textconv true; trust_repo "$W/converted"      # `true` prints nothing. Without the yes git would not run it.
staged rewritten x; printf 'a\0b\n' > "$W/rewritten/config.py"; git -C "$W/rewritten" add .; git -C "$W/rewritten" commit -q -m one
staged rewritten "STRIPE_KEY = \"$KEY\""      # git shows no lines of a file that was a binary before
staged coloured "STRIPE_KEY = \"$KEY\""; git -C "$W/coloured" config color.ui always
staged lowered "STRIPE_KEY = \"$KEY\""; git -C "$W/lowered" config core.bigFileThreshold 1      # every file is too large to compare
for way in nodiff binary private driver converted rewritten coloured lowered; do
  scan "$ROOT" "$way"
  want  "the key is found ($way)" test "$RC" = 1
done
marked moved -diff; git -C "$W/moved" commit -q -m one; git -C "$W/moved" mv config.py settings.py
scan "$ROOT" moved
want    "a file that was only moved has no new key" test "$RC" = 0

echo "== a real binary is left out, as before =="
staged program "x = 1"; printf '\0%s\n' "$KEY" > "$W/program/a.dat"; git -C "$W/program" add .      # not .png or .bin: gitleaks skips those by their name
scan "$ROOT" program
want    "without an attribute" test "$RC" = 0
printf '*.dat binary\n' > "$W/program/.gitattributes"; scan "$ROOT" program
want    "and with one" test "$RC" = 0
staged sealed "x = 1"; printf '\0GITCRYPT\0x\n' > "$W/sealed/prod.env"; printf '*.env diff=c\n' > "$W/sealed/.gitattributes"; git -C "$W/sealed" add .
printf '#!/bin/sh\necho "STRIPE_KEY = \\"%s\\""\n' "$KEY" > "$W/unseal"; chmod +x "$W/unseal"; git -C "$W/sealed" config diff.c.textconv "$W/unseal"; trust_repo "$W/sealed"
want    "(git diff shows an encrypted file in the clear)" eval 'git -C "$W/sealed" diff --staged | grep -q STRIPE_KEY'
scan "$ROOT" sealed
want    "what is encrypted in the commit is no key in the clear" test "$RC" = 0
mkdir "$W/giant"      # a git with a staged file of 600 MB: git takes that for a binary as well, and gitleaks would need minutes and gigabytes for it
printf '#!/bin/sh\n[ "$1 $2" != "cat-file --batch" ] || { read -r blob; echo "$blob blob 600000000"; head -c 8000 /dev/zero | tr "\\0" a; exec cat > /dev/null; }\nexec "%s" "$@"\n' \
  "$(command -v git)" > "$W/giant/git"; chmod +x "$W/giant/git"
PATH="$W/giant:$PATH" scan "$ROOT" nodiff
want    "a file of more than 512 MB is one too" test "$RC" = 0

echo "== a large commit takes no git command per file =="
git init -q "$W/large"; printf '*.py -diff\n*.bin binary\n' > "$W/large/.gitattributes"
for ((n = 0; n < 300; n++)); do printf 'x = %s\n' "$n" > "$W/large/$n.py"; printf '\0%s' "$n" > "$W/large/$n.bin"; done
{ printf '\0'; head -c 2000000 /dev/urandom; } > "$W/large/00.bin"; printf 'STRIPE_KEY = "%s"\n' "$KEY" > "$W/large/299.py"; git -C "$W/large" add .
mkdir "$W/counting"; printf '#!/bin/sh\necho "$*" >> "%s"\nexec "%s" "$@"\n' "$W/gits" "$(command -v git)" > "$W/counting/git"; chmod +x "$W/counting/git"
PATH="$W/counting:$PATH" scan "$ROOT" large
want    "the key in one of 600 files is found" test "$RC" = 1
want    "with fewer than 30 of them" test "$(wc -l < "$W/gits")" -lt 30

echo "== what gitleaks was not shown is not a pass =="
mkdir "$W/halfway" "$W/own"
printf '#!/bin/sh\ncase " $* " in *" --text "*) echo "it broke off" >&2; exit 128 ;; esac\nexec "%s" "$@"\n' "$(command -v git)" > "$W/halfway/git"
printf '#!/bin/sh\nexit 0\n' > "$W/own/gitleaks"; chmod +x "$W/halfway/git" "$W/own/gitleaks"
PATH="$W/halfway:$PATH" scan "$ROOT" nodiff
want    "git fails halfway: refused, with what git said" eval '[ "$RC" = 2 ] && said "it broke off"'
wantnot "and no key is claimed to be found" grep -q "detected a secret" "$W/said"
PATH="$W/own:$PATH" scan "$ROOT" nodiff
want    "a gitleaks with a git of its own: refused when there is a file which that git does not show" test "$RC" = 2
PATH="$W/own:$PATH" scan "$ROOT" clean
want    "and believed otherwise" test "$RC" = 0
TMPDIR="$W/none" scan "$ROOT" nodiff
want    "that TMPDIR names no folder does not keep it from looking" test "$RC" = 1
mkdir "$W/older"; printf '#!/bin/sh\n[ "$1" = stdin ] || exit 1\nexec "%s" "$@"\n' "$(command -v gitleaks)" > "$W/older/gitleaks"; chmod +x "$W/older/gitleaks"
PATH="$W/older:$PATH" scan "$ROOT" nodiff
want    "a gitleaks that only reads what it is handed gets the same: the key is found" test "$RC" = 1
PATH="$W/halfway:$W/older:$PATH" scan "$ROOT" nodiff
want    "and git failing halfway is refused there too" eval '[ "$RC" = 2 ] && said "it broke off"'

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
installed later; mv "$W/later/bin/secret-scan" "$W/later/bin/real-scan"      # the first scan finds the key, the second one cannot look
printf '#!/bin/sh\n"${0%%/*}/real-scan" "$@"; rc=$?; rm -f "${0%%/*}/lib/hmd_repo_git.py"; exit $rc\n' > "$W/later/bin/secret-scan"; chmod +x "$W/later/bin/secret-scan"
arc later
want    "when the fixed wave could not be checked, the demo says that, and why" eval 'said "could not check the fixed wave" && said "nothing could be scanned"'
wantnot "and neither that the key is still there nor that the gate passed" grep -qE "still flags|re-passed" "$W/said"

echo
echo "secret-scan: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
