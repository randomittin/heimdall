#!/usr/bin/env bash
#
# secret-read-guard.test.sh — acceptance for bin/secret-read-guard, the
# PreToolUse guard closing the credential-egress-audit C-4/H-1 file-read hole
# (.planning/security/2026-08-29-credential-egress-audit.md).
#
# Guarantees proved (hermetic — own $TMP, FAKE credential-shaped content only,
# NEVER the operator's real ~/.ssh, ~/.aws, ~/.omniroute or .heimdall/team.json):
#   1. Every named deny pattern is blocked (filename signal).
#   2. .env.example / *.pub / ordinary source are NOT blocked (false-positive
#      protection — the guard must not be so broad it gets disabled).
#   3. A RENAMED private key (fake OPENSSH/RSA PEM header in a .txt file) IS
#      blocked — proves the content signal is independent of filename.
#   4. Bash coverage: single-command and piped invocations of the covered
#      reader binaries are blocked the same as the Read tool; a bare
#      command with no covered reader is allowed.
#   5. Escape hatch (blanket "1" and path-scoped glob) allows the read AND
#      always announces itself on stderr; an ordinary allow stays silent.
#   6. Fail-closed on an ambiguous, sensitivity-hinted argument; fail-open
#      when the guard's own dependency (jq) is unavailable.
#   7. FALSIFIABILITY — the same expect_block() assertion function is
#      re-run against a deliberately no-op (always-allow) guard and must
#      itself report FAILs; those synthetic fails are then excluded from
#      the real tally (see "red-proof" section). This proves the suite is
#      not vacuously true without ever putting the real, committed guard
#      script into a broken state.
#   8. FAIL-OPEN HARDENING (2026-08-30, docs/analysis/2026-08-30-secret-
#      read-guard-crash-blocks-commands.md) — a battery of hostile/
#      malformed payloads (embedded quotes, backticks, nested $(), embedded
#      newlines, a ~200KB command, invalid UTF-8, a missing/null/array
#      `command`, an empty command, no `tool_input`, truncated JSON, jq
#      unavailable) must NEVER produce a silent non-zero exit — only a
#      clean exit 0 or an exit 2 that carries its payload. A malformed/
#      garbage payload specifically must be a clean, SILENT allow (rc=0,
#      empty stdout AND stderr). Falsifiability is re-proved the same way
#      as (7), this time against a deliberately-crashing mutant rather than
#      a no-op one, since the original crash trigger could not be
#      reproduced against current code (see status report).
#   9. SPELLING (2026-12-30: `cat "/p/.env"` was allowed while the unquoted
#      form was denied) -- quotes, escapes, $'..', variables, redirections,
#      substitutions, wrappers and interpreter one-liners are refused, and the
#      forms that only NAME a file, or use a value by name, stay allowed.
#
# Usage: bash test/secret-read-guard.test.sh   (exit 0 = all hold)
set -uo pipefail

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$SELF_DIR/.." && pwd)"
GUARD="$REPO/bin/secret-read-guard"

PASS=0; FAIL=0
ok()  { printf '  \033[32mPASS\033[0m %s\n' "$1"; PASS=$((PASS+1)); }
bad() { printf '  \033[31mFAIL\033[0m %s\n' "$1"; FAIL=$((FAIL+1)); }

command -v jq >/dev/null 2>&1 || { echo "FATAL: jq required to run this test harness"; exit 1; }
[ -x "$GUARD" ] || { echo "FATAL: $GUARD missing or not executable"; exit 1; }

TMP="$(mktemp -d "${TMPDIR:-/tmp}/secret-read-guard.XXXXXX")"
cleanup() { rm -rf "$TMP"; }
trap cleanup EXIT

echo "secret-read-guard acceptance  fixtures=$TMP"
echo "--------------------------------------------------------------------"

# ---- fixture builder (FAKE content only) -----------------------------------
mk() {
  rel="$1"; content="$2"
  full="$TMP/$rel"
  mkdir -p "$(dirname "$full")"
  printf '%s\n' "$content" > "$full"
}

mk ".env"                              "FAKE_SECRET=sk-fake-0000000000000000"
mk ".env.local"                        "FAKE_SECRET=sk-fake-local-0000000000"
mk ".env.example"                      "FAKE_SECRET=your-key-here"
mk ".env.sample"                       "FAKE_SECRET=your-key-here"
mk ".env.template"                     "FAKE_SECRET=your-key-here"
mk "config.pem"                        "-----BEGIN CERTIFICATE-----\nFAKEFAKEFAKE\n-----END CERTIFICATE-----"
mk "app.key"                           "fake-key-bytes-not-real"
mk "app.pub"                           "ssh-rsa AAAAB3FAKEFAKEFAKE fake@fake"
mk "id_rsa"                            "fake-rsa-key-bytes"
mk "id_rsa.pub"                        "ssh-rsa AAAAB3FAKEFAKEFAKE fake@fake"
mk "id_ed25519"                        "fake-ed25519-key-bytes"
mk "id_ecdsa"                          "fake-ecdsa-key-bytes"
mk "credentials.json"                  '{"fake_key":"fake_value"}'
mk "service-account-foo.json"          '{"type":"service_account","fake":"value"}'
mk "vault.p12"                         "fake-p12-bytes"
mk "vault.pfx"                         "fake-pfx-bytes"
mk "app.keystore"                      "fake-keystore-bytes"
mk "app.jks"                           "fake-jks-bytes"
mk ".aws/credentials"                  "[default]\naws_access_key_id=FAKE\naws_secret_access_key=FAKE"
mk ".omniroute/heimdall-fallback.key"  "fake-fallback-key"
mk ".omniroute/management-password.txt" "fake-password"
mk ".omniroute/server.env"             "FAKE_VAR=fake"
mk ".heimdall/team.json"               '{"fake":"team"}'
mk ".ssh/id_rsa"                       "fake-rsa-key-bytes"
mk ".ssh/my_custom_key"                "fake-unknown-named-key-in-ssh-dir"
mk ".ssh/known_hosts"                  "example.com ssh-rsa FAKEFAKEFAKE"
mk ".ssh/id_rsa.pub"                   "ssh-rsa AAAAB3FAKEFAKEFAKE fake@fake"
mk "ordinary.ts"                       "export const answer = 42;"
# PEM banners assembled at runtime — fragments below never form a literal
# "-----BEGIN ... PRIVATE KEY-----" run in source (heimdall-fixture-secret-convention.md).
# These two fixtures rely on the guard's CONTENT sniff (innocuous .txt name), so the
# runtime bytes must still contain a genuine PEM header.
P_PB='-----BEGIN'; P_PK='PRIVATE KEY-----'; P_PE='-----END'; P_NL='\n'
NOTES_KEY_BODY="${P_PB} OPENSSH ${P_PK}${P_NL}FAKEFAKEFAKE${P_NL}${P_PE} OPENSSH ${P_PK}"
NOTES_RSA_BODY="${P_PB} RSA ${P_PK}${P_NL}FAKEFAKEFAKE${P_NL}${P_PE} RSA ${P_PK}"
mk "notes-with-key.txt"                "$NOTES_KEY_BODY"
mk "notes-with-rsa-key.txt"            "$NOTES_RSA_BODY"

# ---- harness -----------------------------------------------------------
GUARD_OUT=""; GUARD_ERR=""
run_guard() {
  bin="$1"; payload="$2"; cwd="${3:-$TMP}"; extra_env="${4:-}"
  full="$(printf '%s' "$payload" | jq -c --arg c "$cwd" '. + {cwd: $c}')"
  errfile="$TMP/.stderr.$$"
  if [ -n "$extra_env" ]; then
    GUARD_OUT="$(printf '%s' "$full" | env "$extra_env" "$bin" 2>"$errfile")"
  else
    GUARD_OUT="$(printf '%s' "$full" | "$bin" 2>"$errfile")"
  fi
  rc=$?
  GUARD_ERR="$(cat "$errfile" 2>/dev/null || true)"
  rm -f "$errfile"
  return "$rc"
}

expect_block() {
  desc="$1"; bin="$2"; payload="$3"; cwd="${4:-$TMP}"
  if run_guard "$bin" "$payload" "$cwd"; then
    bad "$desc (expected BLOCK, guard ALLOWED, rc=0)"
  else
    rc=$?
    if [ "$rc" -eq 2 ]; then ok "$desc (blocked, rc=2)"
    else bad "$desc (expected rc=2, got rc=$rc; stderr: $GUARD_ERR)"
    fi
  fi
}

expect_allow() {
  desc="$1"; bin="$2"; payload="$3"; cwd="${4:-$TMP}"
  if run_guard "$bin" "$payload" "$cwd"; then
    ok "$desc (allowed, rc=0)"
  else
    rc=$?
    bad "$desc (expected ALLOW rc=0, got rc=$rc; out: $GUARD_OUT)"
  fi
}

read_payload() { printf '{"tool_name":"Read","tool_input":{"file_path":"%s/%s"}}' "$TMP" "$1"; }
bash_payload()  { printf '{"tool_name":"Bash","tool_input":{"command":"%s"}}' "$1"; }

echo "-- 1. deny-list: each named pattern blocked (Read) --------------------"
expect_block ".env"                             "$GUARD" "$(read_payload .env)"
expect_block ".env.local (.env.* pattern)"      "$GUARD" "$(read_payload .env.local)"
expect_block "*.pem"                            "$GUARD" "$(read_payload config.pem)"
expect_block "*.key"                            "$GUARD" "$(read_payload app.key)"
expect_block "id_rsa"                           "$GUARD" "$(read_payload id_rsa)"
expect_block "id_ed25519"                       "$GUARD" "$(read_payload id_ed25519)"
expect_block "id_ecdsa"                         "$GUARD" "$(read_payload id_ecdsa)"
expect_block "credentials.json"                 "$GUARD" "$(read_payload credentials.json)"
expect_block "service-account*.json"            "$GUARD" "$(read_payload service-account-foo.json)"
expect_block "*.p12"                            "$GUARD" "$(read_payload vault.p12)"
expect_block "*.pfx"                            "$GUARD" "$(read_payload vault.pfx)"
expect_block "*.keystore"                       "$GUARD" "$(read_payload app.keystore)"
expect_block "*.jks"                            "$GUARD" "$(read_payload app.jks)"
expect_block "~/.aws/credentials shape"         "$GUARD" "$(read_payload .aws/credentials)"
expect_block "~/.omniroute/heimdall-fallback.key" "$GUARD" "$(read_payload .omniroute/heimdall-fallback.key)"
expect_block "~/.omniroute/management-password.txt" "$GUARD" "$(read_payload .omniroute/management-password.txt)"
expect_block "~/.omniroute/server.env"          "$GUARD" "$(read_payload .omniroute/server.env)"
expect_block ".heimdall/team.json"              "$GUARD" "$(read_payload .heimdall/team.json)"
expect_block "~/.ssh/id_rsa (named)"            "$GUARD" "$(read_payload .ssh/id_rsa)"
expect_block "~/.ssh/<unknown> (fail-closed default)" "$GUARD" "$(read_payload .ssh/my_custom_key)"

echo "-- 2. false-positive protection: these must NOT block -----------------"
expect_allow ".env.example"                     "$GUARD" "$(read_payload .env.example)"
expect_allow ".env.sample"                      "$GUARD" "$(read_payload .env.sample)"
expect_allow ".env.template"                    "$GUARD" "$(read_payload .env.template)"
expect_allow "*.pub (app.pub)"                  "$GUARD" "$(read_payload app.pub)"
expect_allow "id_rsa.pub"                       "$GUARD" "$(read_payload id_rsa.pub)"
expect_allow "~/.ssh/id_rsa.pub"                "$GUARD" "$(read_payload .ssh/id_rsa.pub)"
expect_allow "~/.ssh/known_hosts (safe-listed)" "$GUARD" "$(read_payload .ssh/known_hosts)"
expect_allow "ordinary source file"             "$GUARD" "$(read_payload ordinary.ts)"

echo "-- 3. content sniff: renamed private key blocked regardless of name --"
expect_block "notes.txt containing OPENSSH PRIVATE KEY header" "$GUARD" "$(read_payload notes-with-key.txt)"
expect_block "notes.txt containing RSA PRIVATE KEY header"     "$GUARD" "$(read_payload notes-with-rsa-key.txt)"

echo "-- 4. Bash coverage ----------------------------------------------------"
expect_block "Bash: cat .env (single command, no pipe)" \
  "$GUARD" "$(bash_payload "cat $TMP/.env")"
expect_block "Bash: grep foo .env | head (piped)" \
  "$GUARD" "$(bash_payload "grep foo $TMP/.env | head")"
expect_block "Bash: head -c 100 id_rsa" \
  "$GUARD" "$(bash_payload "head -c 100 $TMP/id_rsa")"
expect_block "Bash: cp .env /dev/stdout" \
  "$GUARD" "$(bash_payload "cp $TMP/.env /dev/stdout")"
expect_block "Bash: base64 credentials.json" \
  "$GUARD" "$(bash_payload "base64 $TMP/credentials.json")"
expect_allow "Bash: cat ordinary.ts" \
  "$GUARD" "$(bash_payload "cat $TMP/ordinary.ts")"
expect_allow "Bash: echo hi && ls -la (no covered reader)" \
  "$GUARD" "$(bash_payload "echo hi && ls -la")"
expect_block "Bash: find .ssh | xargs cat (coarse xargs/dir heuristic)" \
  "$GUARD" "$(bash_payload "find $TMP/.ssh -type f | xargs cat")"
expect_allow "Bash: find . -name '*.ts' | xargs wc -l (uncovered reader, no sensitive dir)" \
  "$GUARD" "$(bash_payload "find $TMP -name '*.ts' | xargs wc -l")"

echo "-- 4b. a reader handed to 'hmd secret run' is still a reader --"
expect_block "Bash: hmd secret run X -- cat .env" \
  "$GUARD" "$(bash_payload "hmd secret run API_KEY -- cat $TMP/.env")"
expect_block "Bash: heimdall secret run X,Y -- head -1 .env.local" \
  "$GUARD" "$(bash_payload "heimdall secret run A,B -- head -1 $TMP/.env.local")"
expect_block "Bash: bin/heimdall-secret run X -- grep KEY .env" \
  "$GUARD" "$(bash_payload "$REPO/bin/heimdall-secret run A -- grep KEY $TMP/.env")"
expect_block "Bash: hmd secret run X -- hmd secret run Y -- cat id_rsa (nested)" \
  "$GUARD" "$(bash_payload "hmd secret run A -- hmd secret run B -- cat $TMP/id_rsa")"
expect_allow "Bash: hmd secret run X -- npm start" \
  "$GUARD" "$(bash_payload "hmd secret run API_KEY -- npm start")"
expect_allow "Bash: hmd secret run X -- cat ordinary.ts" \
  "$GUARD" "$(bash_payload "hmd secret run API_KEY -- cat $TMP/ordinary.ts")"
expect_allow "Bash: hmd secret push X host:/srv/.env (a remote path, nothing read here)" \
  "$GUARD" "$(bash_payload "hmd secret push API_KEY deploy@host.example:/srv/app/.env")"
expect_allow "Bash: hmd secret list" \
  "$GUARD" "$(bash_payload "hmd secret list")"

# The command goes through jq, so quotes, newlines and backslashes in it reach the guard exactly as written here.
jb()  { jq -cn --arg c "$1" '{tool_name:"Bash", tool_input:{command:$c}}'; }
blk() { expect_block "$1" "$GUARD" "$(jb "$2")"; }
alw() { expect_allow "$1" "$GUARD" "$(jb "$2")"; }

mk "my dir/.env"     "FAKE_SECRET=sk-fake-space-0000000000"
mk "sub/notes.txt"   "nothing here"
mk "README.md"       "copy .env.example to .env"
mk "settings.json"   '{"env":{"A":"1"}}'

echo "-- 4c. spelling: the shell drops quotes and escapes, so must the guard --"
blk 'double-quoted path (the reported bypass)'  "cat \"$TMP/.env\""
blk 'single-quoted path'                        "cat '$TMP/.env'"
blk 'ANSI-C quoted path'                        "cat \$'$TMP/.env'"
blk 'ANSI-C hex escape'                         "cat \$'\\x2eenv'"
blk 'locale-quoted name'                        'cat $".env"'
blk 'partial double quotes'                     'cat .e"n"v'
blk 'partial single quotes'                     "cat .e'n'v"
blk 'backslash escape in the name'              'cat .\env'
blk 'quoted and escaped command name'           '"c"a\t .env'
blk 'quoted path with spaces'                   "cat \"$TMP/my dir/.env\""
blk 'escaped space in a path'                   'cat my\ dir/.env'
blk 'line continuation'                         $'cat \\\n".env"'
blk 'glob that reaches the file'                'cat .en*'
blk 'brace expansion'                           'cat .{env,nothing}'
blk 'other letter case (case-insensitive disk)' 'cat .ENV'
blk 'quoted renamed private key (content)'      'cat "notes-with-key.txt"'

echo "-- 4d. a name held in a variable of the same command ------------------"
blk 'f=.env; cat "$f"'                          'f=.env; cat "$f"'
blk 'name spelled out of quoted pieces'         'f=".e""nv"; cat "$f"'
blk 'two variables joined'                      'a=.e; b=nv; cat "$a$b"'
blk 'directory variable'                        "D=$TMP; cat \"\${D}/.env\""
blk 'loop over literal names'                   'for f in ordinary.ts .env; do cat "$f"; done'
blk 'exported variable'                         'export F=.env && head -1 $F'
blk 'default value of an unset variable'        'cat "${X:-.env}"'
blk 'array'                                     'files=(ordinary.ts .env); cat "${files[@]}"'
blk 'name found by find, kept in a variable'    'f=$(find . -name .env); cat "$f"'
blk 'reader held in a variable'                 'C=cat; $C .env'
blk 'empty array in front of the reader'        'e=(); "${e[@]}" cat ".env"'
blk 'wrapper held in a variable'                '$SUDO cat ".env"'
blk 'pager variable'                            '$PAGER .env'
blk 'reader located by which'                   '$(which cat) .env'
blk 'reader located, kept, then used'           'C=$(command -v cat); "$C" .env'
blk 'git held in a variable still reads'        '"$REAL_GIT" show HEAD:.env'
blk 'shell held in a variable'                  '"$SHELL" -c "cat .env"'
blk 'listed name under an unknown directory'    'cat "$DIR/.env"'
blk 'credential path under an unknown directory' 'bat "$X/.aws/credentials"'
blk 'any file under an unknown ssh directory'   'cat "$SSH_DIR/deploy"'
blk 'any file under an unknown secrets directory' 'cat "$SECRETS_DIR/prod"'
blk 'glob under an unknown directory'           'cat "$DIR"/*.env'
blk 'name printed out of another file'          'cat "$(cat notes/env_path)"'

echo "-- 4e. redirections and substitutions ---------------------------------"
blk 'quoted input redirect'                     'cat < ".env"'
blk 'glued input redirect'                      'cat <.env'
blk 'tr fed by a redirect'                      'tr a b < ".env"'
blk 'loop that echoes every line'               'while read -r l; do echo "$l"; done < .env'
blk 'echo of $(< file)'                         'echo "$(< .env)"'
blk 'echo of $(cat file)'                       'echo "$(cat ".env")"'
blk 'backticks'                                 'echo `cat .env`'
blk 'process substitution'                      'cat <(cat ".env")'
blk 'kept in a variable, then echoed'           'x=$(cat .env); echo "$x"'
blk 'substitution in an unquoted heredoc'       $'cat <<EOF\n$(cat .env)\nEOF'

echo "-- 4f. the usual readers ----------------------------------------------"
for c in 'head ".env"' 'tail -n 3 ".env"' 'less ".env"' 'sed -n p ".env"' "awk 1 '.env'" 'grep . ".env"' 'grep -e . ".env"' \
         'cp ".env" /dev/stdout' 'base64 ".env"' 'xxd ".env"' 'od -c ".env"' 'strings ".env"' 'sort ".env"' 'nl ".env"' \
         'cut -d= -f2 ".env"' 'diff ".env" .env.example' 'dd if=".env"' 'openssl base64 -in ".env"' 'jq . "credentials.json"' \
         'python3 -m json.tool "credentials.json"'; do
  blk "reader: $c" "$c"
done
blk 'python -c open().read()'                   "python3 -c 'print(open(\".env\").read())'"
blk 'python Path().read_text()'                 "python3 -c 'from pathlib import Path; print(Path(\".env\").read_text())'"
blk 'python reading its argument'               "python3 -c 'import sys; print(open(sys.argv[1]).read())' .env"
blk 'python fed by a heredoc'                   $'python3 - <<\'EOF\'\nprint(open(".env").read())\nEOF'
blk 'python running a shell command'            "python3 -c 'import os; os.system(\"cat .env\")'"
blk 'node -e readFileSync'                      "node -e 'console.log(require(\"fs\").readFileSync(\".env\",\"utf8\"))'"
blk 'ruby -e File.read'                         "ruby -e 'puts File.read(\".env\")'"
blk 'perl -ne print'                            "perl -ne 'print' \".env\""

echo "-- 4g. loading a file and then printing it ----------------------------"
blk 'source then echo'                          'source ".env" && echo "$FAKE_SECRET"'
blk 'dot then env'                              '. ./.env; env'
blk 'set -a, source, printenv'                  'set -a; source .env; set +a; printenv'
blk 'xtrace prints the assignments'             'set -x; source .env'
blk 'export $(cat) then env'                    'export $(cat .env | xargs); env'

echo "-- 4h. wrappers, shells and remote commands ---------------------------"
blk 'bash -c'                                   "bash -c 'cat .env'"
blk 'sh -c with quotes inside'                  'sh -c "cat \".env\""'
blk 'eval'                                      "eval 'cat \".env\"'"
blk 'shell fed by a heredoc'                    $'bash <<\'EOF\'\ncat ".env"\nEOF'
blk 'shell fed by a pipe'                       "echo 'cat .env' | sh"
blk 'sudo'                                      'sudo cat ".env"'
blk 'env, timeout and an absolute path'         'env FOO=1 timeout 5 /bin/cat ".env"'
blk 'inside if/then'                            'if true; then cat ".env"; fi'
blk 'after cd'                                  'cd sub && cat ../".env"'
blk 'ssh'                                       'ssh deploy@host.example "cat /srv/app/.env"'
blk 'docker compose exec'                       'docker compose exec web cat "/app/.env"'
blk 'git show'                                  'git show "HEAD:.env"'
blk 'git diff --no-index'                       'git diff --no-index /dev/null ".env"'
blk 'curl file://'                              "curl -s \"file://$TMP/.env\""
blk 'find -exec cat'                            "find . -name '.env' -exec cat {} \\;"
blk 'find piped to xargs cat'                   'find . -name .env | xargs cat'
blk 'echo piped to xargs cat'                   'echo ".env" | xargs cat'

echo "-- 4i. a command that cannot be read is refused if it names a credential file --"
blk 'unbalanced quote'                          'cat ".env'
blk 'unterminated quote on another command'     "echo 'see .env"
alw 'unbalanced quote, no credential named'     "echo 'unterminated"

echo "-- 4j. naming a file, or using a value by name, is not reading it -----"
alw 'ls'                                'ls -la ".env"'
alw 'test -f'                           'test -f .env && echo yes'
alw '[ -f ]'                            '[ -f ".env" ] || echo missing'
alw 'stat'                              'stat ".env"'
alw 'git check-ignore'                  'git check-ignore -v .env'
alw 'chmod'                             'chmod 600 ".env"'
alw 'mv'                                'mv .env .env.bak'
alw 'wc'                                'wc -l ".env"'
alw 'quoted .env.example'               'cat ".env.example"'
alw 'quoted .env.sample'                "cat '.env.sample'"
alw 'copying the example into place'    'cp .env.example .env'
alw 'diff of two examples'              'diff .env.example .env.sample'
alw 'writing the file from a heredoc'   $'cat > .env <<\'EOF\'\nA=1\nEOF'
alw 'appending to the file'             'echo "A=1" >> .env'
alw 'echo of the name'                  'echo "copy .env.example to .env"'
alw 'grep another file for the text'    'grep -n "\.env" README.md'
alw 'grep -r for the text'              "grep -rn '.env' sub/"
alw 'rg with an exclude glob'           'rg "\.env" -g "!node_modules" README.md'
alw 'sed address'                       "sed -n '/\\.env/p' README.md"
alw 'awk pattern'                       "awk '/.env/' README.md"
alw 'jq filter named .env'              "jq -r '.env' settings.json"
alw 'grep -q: does the key exist'       'grep -q "^FAKE_SECRET=" .env && echo present'
alw 'grep -c: a count only'             'grep -c = ".env"'
alw 'cut: the names only'               'cut -d= -f1 .env'
alw 'commit message'                    'git commit -m "fix: cat \".env\" was allowed"'
alw 'commit message in a heredoc'       $'git commit -m "$(cat <<\'EOF\'\nfix: cat .env was allowed\nEOF\n)"'
alw 'heredoc that only mentions it'     $'cat > notes.md <<\'EOF\'\nrun: cat .env\nEOF'
alw 'python exists()'                   "python3 -c 'import os; print(os.path.exists(\".env\"))'"
alw 'python write'                      "python3 -c 'open(\".env\", \"w\").write(\"A=1\")'"
alw 'node existsSync'                   "node -e 'console.log(require(\"fs\").existsSync(\".env\"))'"
alw 'load, then run'                    'set -a; . ./.env; set +a; npm start'
alw 'export $(cat), then run'           'export $(cat .env | xargs) && npm start'
alw 'value kept for one command'        'KEY=$(grep "^KEY=" .env | cut -d= -f2) npm test'
alw 'loop that only exports'            'while IFS= read -r l; do export "$l"; done < .env'
alw 'length, not the value'             'source .env && echo "${#FAKE_SECRET}"'
alw 'value piped to a consumer'         'source .env && echo "$FAKE_SECRET" | docker login -u me --password-stdin'
alw 'variable used by name'             'curl -H "Authorization: Bearer $API_KEY" https://api.example'
alw 'hmd secret set'                    'hmd secret set API_KEY'
alw 'git in a variable: naming only'    '"$REAL_GIT" -C "$1" check-ignore -q .env'
alw 'a program held in a variable'      '"$APP_BIN" --env-file .env'
alw 'plain file, unknown directory'     'head -3 "$TMPROOT/env.out"'
alw 'script copied between directories' 'cp "$WORK/envmarks.py" "$TREE/probe.py"'

echo "-- 4k. a refusal says which file and what to do instead, on one line --"
expect_reason() {
  desc="$1"; payload="$2"
  run_guard "$GUARD" "$payload"; rc=$?
  if [ "$rc" -eq 2 ] && [ "$(printf '%s\n' "$GUARD_ERR" | wc -l | tr -d ' ')" = 1 ] \
     && printf '%s' "$GUARD_ERR" | grep -q '\.env' && printf '%s' "$GUARD_ERR" | grep -q 'variable' \
     && printf '%s' "$GUARD_ERR" | grep -q 'hmd secret run'; then
    ok "$desc (one stderr line: file, variable name, hmd secret run)"
  else
    bad "$desc (rc=$rc, stderr=[$GUARD_ERR])"
  fi
}
expect_reason 'Bash refusal shows its reason' "$(jb 'cat ".env"')"
expect_reason 'Read refusal shows its reason' "$(read_payload .env)"

echo "-- 4l. home directory, two files and one override, and no python3 -----"
for c in 'cat "$HOME/.env"' 'cat ~/".env"'; do
  if run_guard "$GUARD" "$(jb "$c")" "$TMP/sub" "HOME=$TMP"; then bad "$c with HOME set was ALLOWED"; else ok "$c resolves and is refused"; fi
done
if run_guard "$GUARD" "$(jb "cat $TMP/.env $TMP/id_rsa")" "$TMP" "HMD_ALLOW_SECRET_READ=$TMP/.env"; then
  bad "an override for .env let id_rsa through on the same command"
else
  ok "an override for one file does not carry the second file on the same command"
fi
NOPY_BIN="$TMP/.nopy-bin"
mkdir -p "$NOPY_BIN"
for t in bash cat grep sed awk head readlink env tr jq; do
  real="$(command -v "$t" 2>/dev/null || true)"
  [ -n "$real" ] && ln -sf "$real" "$NOPY_BIN/$t"
done
if PATH="$NOPY_BIN" command -v python3 >/dev/null 2>&1; then
  bad "no-python check: python3 still resolves on the isolated PATH -- cannot isolate, counting as FAIL"
else
  jb 'cat ".env"' | jq -c --arg c "$TMP" '. + {cwd: $c}' | PATH="$NOPY_BIN" "$GUARD" >/dev/null 2>&1; rc=$?
  if [ "$rc" -eq 2 ]; then ok "without python3 a quoted credential name is still refused"; else bad "without python3 cat \".env\" got rc=$rc"; fi
  jb 'cat ordinary.ts' | jq -c --arg c "$TMP" '. + {cwd: $c}' | PATH="$NOPY_BIN" "$GUARD" >/dev/null 2>&1; rc=$?
  if [ "$rc" -eq 0 ]; then ok "without python3 an ordinary command is still allowed"; else bad "without python3 cat ordinary.ts got rc=$rc"; fi
fi

echo "-- 4m. thousands of files behind a glob: judged in one pass, in time --"
for d in 1 2 3 4 5 6 7 8; do
  mkdir -p "$TMP/many/$d"
  n=0; while [ "$n" -lt 250 ]; do n=$((n+1)); : > "$TMP/many/$d/f$n.txt"; done
done
now_ms() { python3 -c 'import time; print(int(time.time() * 1000))'; }
t0="$(now_ms)"
alw '2,000 plain files through one glob'   'cat many/*/*.txt'
alw 'a loop over eight directories'        'for d in many/1 many/2 many/3 many/4 many/5 many/6 many/7 many/8; do cat $d/*; done'
took=$(( $(now_ms) - t0 ))
# Generous on purpose (a loaded runner): one process per file took 12,000 ms here.
if [ "$took" -lt 5000 ]; then ok "4,000 glob matches judged in ${took} ms (bound 5000)"; else bad "4,000 glob matches took ${took} ms (bound 5000)"; fi
mk "many/8/zz.pem" "nothing secret, the name is enough"
blk 'a credential name past match 2,000'   'cat many/*/*'
rm -f "$TMP/many/8/zz.pem"
mk "many/8/zz-notes" "$NOTES_KEY_BODY"
blk 'a private key past match 2,000'       'cat many/*/*'
rm -f "$TMP/many/8/zz-notes"
blk 'a name far down a loop list'          "for f in $(seq -s ' ' 1 70) .env; do cat \"\$f\"; done"
# Past the cap no file is opened, but every name is still judged.
cap_rows() {
  printf '%s' 'cat many/*/*' | python3 -B -I -c 'import sys
sys.path.insert(0, sys.argv[1])
import hmd_secret_read as reader
reader.MAX_MATCHES = 3
sys.argv = ["reader", sys.argv[2], "", "*.pem", "", "", "PRIVATE KEY"]
reader.main()' "$REPO/bin/lib" "$TMP"
}
mk "many/8/zz.pem" "nothing secret, the name is enough"
if cap_rows | grep -q 'zz\.pem'; then ok 'past the cap a credential name is still reported'; else bad 'past the cap a credential name was dropped'; fi
rm -f "$TMP/many/8/zz.pem"
if [ -z "$(cap_rows)" ]; then ok 'past the cap plain files are not reported'; else bad "past the cap plain files were reported: $(cap_rows | head -3)"; fi

echo "-- 5. escape hatch: allows AND always announces on stderr ------------"
if run_guard "$GUARD" "$(read_payload .env)" "$TMP" "HMD_ALLOW_SECRET_READ=1"; then
  if printf '%s' "$GUARD_ERR" | grep -q "HMD_ALLOW_SECRET_READ"; then
    ok "blanket HMD_ALLOW_SECRET_READ=1 allows .env AND announces on stderr"
  else
    bad "blanket escape hatch allowed but did NOT announce on stderr (silent override is forbidden)"
  fi
else
  bad "blanket HMD_ALLOW_SECRET_READ=1 did not allow .env (rc=$?)"
fi

if run_guard "$GUARD" "$(read_payload .env)" "$TMP" "HMD_ALLOW_SECRET_READ=$TMP/.env"; then
  ok "path-scoped escape hatch (exact path) allows the matching path"
else
  bad "path-scoped escape hatch did not allow its own exact path"
fi

if run_guard "$GUARD" "$(read_payload id_rsa)" "$TMP" "HMD_ALLOW_SECRET_READ=$TMP/.env"; then
  bad "path-scoped escape hatch for .env WRONGLY allowed id_rsa (scoping leaked)"
else
  ok "path-scoped escape hatch does NOT leak to a non-matching path (id_rsa still blocked)"
fi

if run_guard "$GUARD" "$(read_payload ordinary.ts)" "$TMP"; then
  if [ -z "$GUARD_ERR" ]; then
    ok "an ordinary allow (no deny match) stays silent on stderr"
  else
    bad "ordinary allow unexpectedly printed to stderr: $GUARD_ERR"
  fi
else
  bad "ordinary.ts unexpectedly blocked"
fi

echo "-- 6. fail-closed (ambiguous) / fail-open (own dependency missing) ---"
expect_block "Bash: cat \$SECRET_KEY_FILE (unresolvable + sensitivity hint)" \
  "$GUARD" "$(bash_payload 'cat $SECRET_KEY_FILE')"
expect_allow "Bash: cat \$LOGFILE (unresolvable, no sensitivity hint)" \
  "$GUARD" "$(bash_payload 'cat $LOGFILE')"

# Build a PATH that has every OTHER dependency the guard needs (bash, cat,
# grep, sed, awk, head, readlink, env) but deliberately NOT jq, regardless of
# where jq happens to live on this host (a hardcoded "/usr/bin:/bin lacks
# jq" assumption broke on a machine that ships jq there).
NOJQ_BIN="$TMP/.nojq-bin"
mkdir -p "$NOJQ_BIN"
for t in bash cat grep sed awk head readlink env; do
  real="$(command -v "$t" 2>/dev/null || true)"
  [ -n "$real" ] && ln -sf "$real" "$NOJQ_BIN/$t"
done
if PATH="$NOJQ_BIN" command -v jq >/dev/null 2>&1; then
  bad "fail-open/no-jq check: jq unexpectedly resolvable via the isolated PATH -- cannot isolate, counting as FAIL not silently skipped"
else
  OUT="$(printf '%s' "$(read_payload .env)" | PATH="$NOJQ_BIN" "$GUARD" 2>/dev/null)"
  rc=$?
  if [ "$rc" -eq 0 ]; then
    ok "guard fails OPEN (rc=0) when its own jq dependency is unavailable"
  else
    bad "guard did not fail open without jq (rc=$rc) -- a missing dependency must never brick every tool call"
  fi
fi

echo "-- 7. falsifiability red-proof (no-op guard must fail these) ----------"
NOOP="$TMP/noop-guard"
printf '#!/usr/bin/env bash\nexit 0\n' > "$NOOP"
chmod +x "$NOOP"

_PASS_SNAPSHOT=$PASS
_FAIL_SNAPSHOT=$FAIL

expect_block "[red-proof] .env vs no-op guard"          "$NOOP" "$(read_payload .env)"
expect_block "[red-proof] id_rsa vs no-op guard"        "$NOOP" "$(read_payload id_rsa)"
expect_block "[red-proof] renamed key vs no-op guard"   "$NOOP" "$(read_payload notes-with-key.txt)"
expect_block "[red-proof] Bash cat .env vs no-op guard" "$NOOP" "$(bash_payload "cat $TMP/.env")"
expect_block "[red-proof] quoted .env vs no-op guard"   "$NOOP" "$(jb "cat \"$TMP/.env\"")"

_RED_FAILS=$((FAIL - _FAIL_SNAPSHOT))
_RED_TOTAL=$((PASS - _PASS_SNAPSHOT + _RED_FAILS))

# These four assertions are EXPECTED to fail (the no-op always allows). That
# is the point of a red-proof: show the harness CAN report FAIL. Restore the
# real tally so this deliberate negative-control doesn't count against the
# real guard, then record ONE real verdict on the falsifiability property
# itself.
PASS=$_PASS_SNAPSHOT
FAIL=$_FAIL_SNAPSHOT

if [ "$_RED_TOTAL" -gt 0 ] && [ "$_RED_FAILS" -eq "$_RED_TOTAL" ]; then
  ok "falsifiability: all $_RED_TOTAL red-proof assertions correctly FAILED against the no-op (always-allow) guard"
else
  bad "falsifiability BROKEN: only $_RED_FAILS/$_RED_TOTAL red-proof assertions failed against the no-op guard -- assertions may be vacuously true"
fi

echo "-- 8. hostile-payload fail-open hardening (2026-08-30 crash fix) ------"
# Every assertion here enforces ONE contract, at this script's own process
# boundary: the ONLY two reachable outcomes are exit 0 (silent, or with an
# escape-hatch stderr notice) or exit 2 WITH its {"error":...} payload
# already on stdout. A non-zero exit that is not 2, or an exit 2 with empty
# stdout, is exactly the failure mode from docs/analysis/2026-08-30-secret-
# read-guard-crash-blocks-commands.md and must never happen again.
expect_never_silent() {
  desc="$1"; bin="$2"; payload="$3"
  errfile="$TMP/.stderr.nsi.$$"
  out="$(printf '%s' "$payload" | perl -e 'alarm(5); exec @ARGV' "$bin" 2>"$errfile")"
  rc=$?
  err="$(cat "$errfile" 2>/dev/null || true)"
  rm -f "$errfile"
  case "$rc" in
    0) ok "$desc (allowed cleanly, rc=0)" ;;
    2)
      if [ -n "$out" ]; then
        ok "$desc (blocked WITH payload, rc=2)"
      else
        bad "$desc (rc=2 but stdout EMPTY -- exactly the 2026-08-30 failure shape)"
      fi
      ;;
    *)
      bad "$desc (SILENT non-zero exit rc=$rc -- structurally forbidden; stdout=[$out] stderr=[$err])"
      ;;
  esac
}

CMD_QUOTES=$(cat <<'RAWCMD'
echo "she said \"hi\" and `whoami` then $(echo done)"
RAWCMD
)
P_QUOTES=$(jq -cn --arg cmd "$CMD_QUOTES" '{tool_name:"Bash", tool_input:{command:$cmd}}')
expect_never_silent "embedded double quotes + backticks + \$()" "$GUARD" "$P_QUOTES"

P_NESTED=$(jq -cn --arg cmd 'echo $(echo $(echo $(echo inner)))' '{tool_name:"Bash", tool_input:{command:$cmd}}')
expect_never_silent "deeply nested \$()" "$GUARD" "$P_NESTED"

CMD_MULTILINE=$(cat <<'RAWCMD'
echo "path: $(grep -c FOO some/file)" && echo "~/.heimdall/agent-pool.json"
git merge --no-ff -m "merge: issue-loop fixtures off the removed 'on' state" some-branch
RAWCMD
)
P_MULTILINE=$(jq -cn --arg cmd "$CMD_MULTILINE" '{tool_name:"Bash", tool_input:{command:$cmd}}')
expect_never_silent "multi-line command resembling the reported trigger shape" "$GUARD" "$P_MULTILINE"

LONGCMD="echo $(printf 'a%.0s' $(seq 1 200000))"
P_LONG=$(jq -cn --arg cmd "$LONGCMD" '{tool_name:"Bash", tool_input:{command:$cmd}}')
expect_never_silent "very long command (~200KB)" "$GUARD" "$P_LONG"

expect_never_silent "command is a JSON array, not a string" "$GUARD" \
  '{"tool_name":"Bash","tool_input":{"command":["cat",".env"]}}'
expect_never_silent "command is JSON null" "$GUARD" \
  '{"tool_name":"Bash","tool_input":{"command":null}}'
expect_never_silent "command is empty string" "$GUARD" \
  '{"tool_name":"Bash","tool_input":{"command":""}}'
expect_never_silent "tool_input missing entirely" "$GUARD" \
  '{"tool_name":"Bash"}'

P_EMBEDDED_NL=$(jq -cn --arg cmd "$(printf 'line one\nline two\ncat .env')" '{tool_name:"Bash", tool_input:{command:$cmd}}')
expect_never_silent "embedded literal newlines in command" "$GUARD" "$P_EMBEDDED_NL"

BADUTF8_FILE="$TMP/.badutf8-payload.json"
printf '{"tool_name":"Bash","tool_input":{"command":"cat \xc0\x80 .env"}}' > "$BADUTF8_FILE"
BADUTF8_PAYLOAD="$(cat "$BADUTF8_FILE")"
rm -f "$BADUTF8_FILE"
expect_never_silent "invalid UTF-8 bytes embedded in command value" "$GUARD" "$BADUTF8_PAYLOAD"

echo "-- 8b. jq-missing forces fail-open even for a would-be-denied payload -"
if PATH="$NOJQ_BIN" command -v jq >/dev/null 2>&1; then
  bad "jq-missing recheck: jq unexpectedly resolvable via isolated PATH -- cannot isolate, counting as FAIL"
else
  OUT2="$(printf '%s' "$(read_payload .env)" | PATH="$NOJQ_BIN" "$GUARD" 2>/dev/null)"
  rc2=$?
  if [ "$rc2" -eq 0 ] && [ -z "$OUT2" ]; then
    ok "jq missing -> even a would-be-denied .env read is allowed cleanly (rc=0, no payload)"
  else
    bad "jq missing did not cleanly fail open for a would-be-denied payload (rc=$rc2, out=[$OUT2])"
  fi
fi

echo "-- 8c. malformed/garbage payload -> clean SILENT allow, not just non-crash --"
expect_clean_allow() {
  desc="$1"; bin="$2"; payload="$3"
  errfile="$TMP/.stderr.ca.$$"
  out="$(printf '%s' "$payload" | perl -e 'alarm(5); exec @ARGV' "$bin" 2>"$errfile")"
  rc=$?
  err="$(cat "$errfile" 2>/dev/null || true)"
  rm -f "$errfile"
  if [ "$rc" -eq 0 ] && [ -z "$out" ] && [ -z "$err" ]; then
    ok "$desc (clean silent allow: rc=0, stdout empty, stderr empty)"
  else
    bad "$desc (expected clean silent allow; got rc=$rc stdout=[$out] stderr=[$err])"
  fi
}
P_TRUNCATED='{"tool_name":"Bash", "tool_input": {"command": "cat .env"'
expect_clean_allow "truncated/malformed JSON" "$GUARD" "$P_TRUNCATED"
P_GARBAGE=$'\x00\x01\xff\xfe garbage not json at all'
expect_clean_allow "completely garbage non-JSON bytes" "$GUARD" "$P_GARBAGE"

echo "-- 9. crashing-mutant red-proof (fail-open assertions must go RED) ----"
# The original 2026-08-30 crash trigger could NOT be reproduced against
# current code (a bounded battery of hostile payloads above all landed on a
# clean 0 or a payload-bearing 2). Per the task's fallback instruction,
# falsifiability of the never-silent assertions is proved instead against a
# DELIBERATELY crashing mutant -- a standalone script, never the real
# committed guard -- that dies from an unguarded internal failure under
# `set -e`, mimicking the reported failure shape: non-zero exit, no
# payload, no explanation.
CRASHER="$TMP/crasher-guard"
cat > "$CRASHER" <<'CRASHEOF'
#!/usr/bin/env bash
set -euo pipefail
INPUT="$(cat)"
false
echo "unreachable"
CRASHEOF
chmod +x "$CRASHER"

_PASS_SNAPSHOT2=$PASS
_FAIL_SNAPSHOT2=$FAIL

expect_never_silent "[red-proof] plain Bash payload vs crashing mutant" "$CRASHER" "$(bash_payload "echo hi")"
expect_never_silent "[red-proof] .env Read payload vs crashing mutant"  "$CRASHER" "$(read_payload .env)"
expect_never_silent "[red-proof] hostile quotes payload vs crashing mutant" "$CRASHER" "$P_QUOTES"

_RED_FAILS2=$((FAIL - _FAIL_SNAPSHOT2))
_RED_TOTAL2=$((PASS - _PASS_SNAPSHOT2 + _RED_FAILS2))

PASS=$_PASS_SNAPSHOT2
FAIL=$_FAIL_SNAPSHOT2

if [ "$_RED_TOTAL2" -gt 0 ] && [ "$_RED_FAILS2" -eq "$_RED_TOTAL2" ]; then
  ok "falsifiability: all $_RED_TOTAL2 never-silent assertions correctly FAILED against a deliberately-crashing mutant"
else
  bad "falsifiability BROKEN: only $_RED_FAILS2/$_RED_TOTAL2 never-silent assertions failed against the crashing mutant -- may be vacuously true"
fi

echo "--------------------------------------------------------------------"
printf 'RESULT: %d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
