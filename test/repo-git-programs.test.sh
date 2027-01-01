#!/usr/bin/env bash
# test/repo-git-programs.test.sh: a git command hmd runs by itself starts no program that a repository names in its own settings, unless the person trusts it.
# budget: 120  (why: every hook of a session, and each script with a git command of its own, in repositories that name a program everywhere git takes one)
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib/own-home.sh" || exit 1   # homes of its own; red when the person's own hmd folder changed
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
# shellcheck source=test/lib/repo-trust-fixture.sh
. "$ROOT/test/lib/repo-trust-fixture.sh"
export TMPDIR="$W/tmp"; mkdir -p "$TMPDIR"
B="$ROOT/bin"
cat > "$STUBS/gitleaks" <<'STUB'
#!/bin/sh
[ -z "${OLD_GITLEAKS:-}" ] || { [ "$1" = stdin ] && cat > /dev/null; exit; }    # one that cannot ask git by itself
case "$1 $2" in "git --staged") git diff -U0 --no-ext-diff --staged . >/dev/null ;; esac    # how the real one asks for what is staged
STUB
chmod +x "$STUBS/gitleaks"
build_upstream "$W/upstream"
nothing_ran() { [ ! -s "$RAN" ] || { sort "$RAN" | uniq -c; return 1; }; }
own() { # own REPO COMMAND...: a shell script of hmd's that runs COMMAND in REPO after asking for the environment there
  local repo="$1"; shift
  touch "$repo/bin/foo"       # git compares the contents again, through a filter if there is one
  ( cd "$repo" && . "$ROOT/bin/lib/hmd_repo_trust.sh" && hmd_repo_git "$repo" && "$@" ) >"$W/out" 2>"$W/err"
}

echo "== the repositories here do name programs =="
fresh_clone armed; A="$W/armed"; arm "$A"; pin "$A"; ran_reset
git -C "$A" status >"$W/out" 2>&1; git -C "$A" log -1 >"$W/out" 2>&1; git -C "$A" diff >"$W/out" 2>&1
git -C "$A" -c diff.external= log -1 -p >"$W/out" 2>&1; git -C "$A" fetch >"$W/out" 2>&1; git -C "$A" checkout -q -b side >"$W/out" 2>&1
for n in git-fsmonitor git-hook git-clean git-process git-external git-textconv git-gpg git-uploadpack git-nested hook-post-index-change hook-post-checkout; do
  want "git runs $n when a person asks" ran "$n"
done
fresh_clone partly; partial "$W/partly"; ran_reset
git -C "$W/partly" log --all >"$W/out" 2>&1
want    "a missing object is fetched with the program named there" ran git-fetch

echo "== a script that asked for the environment first =="
ran_reset
for c in "status --porcelain" "diff --name-only HEAD" "diff --no-ext-diff" "diff --stat" "log -1 -p" "log --all --format=%G?" "ls-files --others --exclude-standard" "show --stat HEAD" "stash list" \
         "fetch -q" "worktree list" "branch --no-merged HEAD" "check-ignore src" "describe --all --dirty"; do
  # shellcheck disable=SC2086  # the words of a git command
  own "$A" git $c
  want "git $c" nothing_ran
  ran_reset
done
own "$A" git status --porcelain
want    "and git still tells what has changed" grep -q '^ M src/a.js' "$W/out"
own "$A" git diff --no-ext-diff -- src/a.js
want    "and how" grep -q '^+const b = 2;' "$W/out"
own "$A" git diff
want    "a patch through the repository's own program fails instead of saying nothing" grep -q 'external diff died' "$W/err"
git -C "$A/sub" -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m two; ran_reset
own "$A" git status --porcelain
want    "a submodule at another commit is still a change" grep -q '^AM sub' "$W/out"
own "$W/partly" git log --all
want    "nothing is fetched there" nothing_ran
( cd "$W/partly" && . "$ROOT/bin/lib/hmd_repo_trust.sh" && hmd_repo_git . asked && git log --all ) >"$W/out" 2>"$W/err"
wantnot "for a command the person asked for either, when the program for it is the repository's" ran git-fetch
fresh_clone odd; printf '[filter "a=b"]\n\tclean = %s\n' "$W/programs/clean" >> "$W/odd/.git/config"; printf '* filter=a=b\n' > "$W/odd/.git/info/attributes"; printf 'x\n' >> "$W/odd/src/a.js"
own "$W/odd" git status
want    "where a program cannot be switched off, git does not run" nothing_ran
wantnot "and says so" own "$W/odd" git status

fresh_clone alone; marker "$W/programs/watch" git-watch; git -C "$W/alone" config core.fsmonitor "$W/programs/watch"; ran_reset     # no submodules here
own "$W/alone" true
want    "asking for the environment starts nothing itself, also where git has to look for .gitmodules in the index" nothing_ran

echo "== the person's own settings =="
cp "$GIT_CONFIG_GLOBAL" "$W/gitconfig.before"
marker "$W/programs/mine" mine; printf '[filter "f"]\n\tclean = %s\n[filter "own"]\n\tclean = %s\n' "$W/programs/mine" "$W/programs/mine" >> "$GIT_CONFIG_GLOBAL"
ran_reset; own "$A" git status --porcelain
want    "a filter of the person's is used, also where the repository put another in its place" ran mine
wantnot "and that other one is not" ran git-clean
cp "$W/gitconfig.before" "$GIT_CONFIG_GLOBAL"
trust_repo "$A"; ran_reset
own "$A" git status --porcelain
want    "in a trusted repository everything is as it was set up" eval 'ran git-fsmonitor && ran git-clean && ran git-nested'
trust revoke --repo "$A" >/dev/null 2>&1
( cd "$A" && . "$ROOT/bin/lib/hmd_repo_trust.sh" && hmd_repo_git "$A" && fresh="$GIT_CONFIG_PARAMETERS" && hmd_repo_git "$W/upstream" && hmd_repo_git "$A" && test "$GIT_CONFIG_PARAMETERS" = "$fresh" )
want    "asking for another repository in between changes nothing for this one" test $? -eq 0
trust_repo "$W/upstream"
( . "$ROOT/bin/lib/hmd_repo_trust.sh"; export GIT_CONFIG_PARAMETERS="'user.name=somebody'"; hmd_repo_git "$A"; hmd_repo_git "$W/upstream"; test "$GIT_CONFIG_PARAMETERS" = "'user.name=somebody'" && test "$HMD_REPO_GIT" = trusted )
want    "and what was there before is there again for a trusted one" test $? -eq 0

echo "== who has worked here lately: the roster, which a status line starts =="
roster() { ( cd "$1" && python3 -I -B "$ROOT/bin/lib/repo_roster.py" --repo "$1" --refresh ) >"$W/out" 2>"$W/err"; }
trust_reset; ran_reset
roster "$W/partly"
want    "nothing is fetched for it" nothing_ran
older_git "$W/older"; ran_reset
PATH="$W/older:$PATH" roster "$W/partly"
want    "nor with an older git" nothing_ran
ran_reset; roster "$A"
want    "and it starts nothing a repository names" nothing_ran
want    "the roster still knows who has worked here" grep -q 't@example.invalid' "$W/out"

echo "== a whole session: every hook of hmd's =="
fresh_clone session; S="$W/session"; partial "$S"; arm "$S"; git -C "$S" -c core.hooksPath=/dev/null add src 2>/dev/null
ran_reset; every_hook "$S" SessionStart UserPromptSubmit PreToolUse PostToolUse SubagentStop Stop PreCompact SessionEnd
want    "nothing the repository names has run" nothing_ran
want    "and the session's checkpoint knows what has changed" grep -q 'src/a.js' "$S/.planning/CHECKPOINT.md"
trust_repo "$S"; ran_reset; every_hook "$S" PreCompact
want    "in a trusted repository git runs as it is set up" ran "git-fsmonitor in precompact-checkpoint"

echo "== each script that asks git by itself =="
listed() { # listed REPO: it lists as its own worktree a folder that is a repository too, whose settings name a program
  local d="$1/.worktrees/other" a="$1/.git/worktrees/other"
  marker "$W/programs/other" git-other; sed -i.old 's/^exit 0$/exec cat "$@"/' "$W/programs/other"
  git init -q "$d"; printf 'n\n' > "$d/n"; git -C "$d" add n; git -C "$d" commit -q -m n
  printf '[filter "other"]\n\tclean = %s\n' "$W/programs/other" >> "$d/.git/config"; printf '* filter=other\n' > "$d/.git/info/attributes"; printf 'm\n' > "$d/n"
  mkdir -p "$a"; printf '%s\n' "$d/.git" > "$a/gitdir"; printf '../..\n' > "$a/commondir"; git -C "$1" rev-parse origin/HEAD > "$a/HEAD"     # merged, so the reaper looks into it
}
QUOTA="You've hit your session limit - resets 6pm (America/New_York)"
for n in held yes; do
  fresh_clone "$n"; git -C "$W/$n" -c core.hooksPath=/dev/null checkout -q -b topic; arm "$W/$n"; pin "$W/$n"; listed "$W/$n"
  printf 'const c = 3;\n' > "$W/$n/src/c.js"; git -C "$W/$n" -c core.hooksPath=/dev/null add src 2>/dev/null
done
trust_repo "$W/yes"
context_gate() {
  printf '{"session_id":"g","context_window":{"total_input_tokens":900000}}' | "$B/heimdall-ctx-meter" publish --session g
  printf '#!/bin/sh\necho 0\n' > "$W/no-agents"; chmod +x "$W/no-agents"
  HMD_CTX_AGENTS_BIN="$W/no-agents" HMD_CTX_REPO="$PWD" "$B/heimdall-ctx-meter" gate --session g
}
edits() { export CLAUDE_CODE_SESSION_ID=edits; "$B/edit-tracker" init >/dev/null; "$B/verify-edits" --quick; }
python() { python3 -I -B -c "import os, sys; sys.path.insert(0, sys.argv[1]); $1" "$B/lib"; }
view() { python 'import companion_view as v; m = v.ViewManager(os.getcwd()); print(m.handle({"rid": "r1", "kind": "diff"}, True), m.snapshot())'; }
launch_guard() { . "$B/lib/hmd-harness-guards.sh"; hmd_snapshot_dirty_paths "$PWD" "$W/dirty"; [ -z "${GIT_CONFIG_PARAMETERS:-}" ] && hmd_guard_changed_stubs "$ROOT" "$PWD" "$(git rev-parse HEAD)" "$W/dirty"; }
antigravity() { local e; for e in SessionStart PreInvocation PreToolUse PostToolUse Stop SessionEnd; do agy_event "$PWD" "agy-${PWD##*/}" "$e" "look at the readme"; done; }
row() { # row LABEL COMMAND...: starts nothing the repository names; in a trusted one it does, so the command is one that reaches git
  local label="$1"; shift
  ran_reset; touch "$W/held/bin/foo"; ( cd "$W/held" && "$@" ) >"$W/out" 2>"$W/err" </dev/null
  want "$label" nothing_ran
  ran_reset; touch "$W/yes/bin/foo"; ( cd "$W/yes" && "$@" ) >"$W/out" 2>"$W/err" </dev/null
  want "  (in a trusted repository it does start something)" test -s "$RAN"
}
row "the checkpoint"                        "$B/heimdall-checkpoint" write .
row "the reaper of finished worktrees"      "$B/heimdall-reap-idle" --repo .
row "a stop at the usage limit"             "$B/heimdall-quota-resume" record --repo . --text "$QUOTA"
row "the context gate"                      context_gate
row "what the linters are to look at"       "$B/heimdall-stop-lint" --since-push --list
row "the check of the edits"                edits
row "the secret scan"                       "$B/secret-scan"
row "the secret scan with an older gitleaks" env OLD_GITLEAKS=1 "$B/secret-scan"
row "the run's receipt"                     "$B/summary-card" --receipt .
row "the check before a commit"             "$B/heimdall-gate-run" --phase pre-commit
row "the number of uncommitted files"       "$B/heimdall-wip-commit" status
row "what a run is going to change"         "$B/heimdall-reuse-metric" --repo . --snapshot "$W/before.json"
row "what a run has changed"                "$B/heimdall-reuse-metric" --repo .
row "a task given to another assistant"     launch_guard
row "the diff on the phone"                 view
row "what a fix has changed"                python 'import issue_loop; print(issue_loop._changed_file_count(os.getcwd()))'
row "a quota stop in Antigravity"           python 'import importlib.machinery as m, importlib.util as u; p = os.path.join(sys.argv[1], "..", "heimdall-agy-hook"); l = m.SourceFileLoader("agy", p); a = u.module_from_spec(u.spec_from_loader("agy", l)); l.exec_module(a); print(a._scan_git_quick(os.getcwd()))'
row "the collector of leftovers"            "$B/heimdall-gc" worktrees --repo .
row "the card at the end of a session"      bash "$ROOT/sentinels/hmd-farewell.sh"
row "a session in Antigravity"              antigravity
row "a session that hmd starts"             "$B/heimdall" "look at the readme"
wantnot "  and the assistant gets nothing of what kept git quiet" grep -E '^GIT_(CONFIG_PARAMETERS|NO_LAZY_FETCH|ALLOW_PROTOCOL)=' "$W/claude.env"
want    "  (it was started, though)" grep -q '^GIT_CONFIG_GLOBAL=' "$W/claude.env"
row "whether a sweep is needed"             python 'import hmd_sweep_guard as g; print(g.dirty(os.getcwd(), ""))'
row "whether the checks saw this state"     python 'import hmd_repo_checks as c; print(c.tree_dirty(os.getcwd()))'
row "the document in a hand-over"           python 'import hmd_send as s; print(s.source_info(os.path.join(os.getcwd(), "README.md")))'
row "the note about a commit"               bash -c 'printf "{\"tool_input\":{\"command\":\"git commit\"}}" | "$1/heimdall-journal-hook" commit --repo .' _ "$B"

echo "== what a person asks hmd for: no hook and no program of a repository nobody trusts either =="
row "a team"                                env HEIMDALL_FORCE_VISIBILITY=private "$B/heimdall-team" new
row "the pull request of a fix"             python 'import issue_pr as p; print([p._git(os.getcwd(), a).returncode for a in (["checkout", "-B", "heimdall/fix"], ["add", "-A"], ["commit", "--no-verify", "-m", "fix"], ["push", "origin", "heimdall/fix"])])'
row "landing a branch"                      "$B/heimdall-land" --repo . --branch topic --gate-cmd true
row "taking out what nobody uses"           "$B/heimdall-debloat" --repo . --report-only --report "$W/bloat.md"

echo "== and those that only read the history =="
every="headless headless-yes held yes"
read_only() { # read_only LABEL COMMAND...: nothing is started or fetched along the way in any of $in, whether the repository is trusted or not
  local label="$1" repo; shift
  for repo in ${in:-$every}; do
    ran_reset; ( cd "$W/$repo" && "$@" ) >"$W/out" 2>"$W/err" </dev/null
    want "$label ($repo)" nothing_ran
  done
}
fresh_clone headless; partial "$W/headless" head; fresh_clone headless-yes; partial "$W/headless-yes" head; trust_repo "$W/headless-yes"
for n in headless headless-yes; do   # the notes a sync has left on a branch of its own are missing too
  n="$W/$n"; b="$(printf '{"generated_ts": 1}\n' | git -C "$n" hash-object -w --stdin)"; t="$(printf '100644 blob %s\tworklog.json\n' "$b" | git -C "$n" mktree)"
  git -C "$n" -c core.hooksPath=/dev/null update-ref refs/heads/hmd/context "$(git -C "$n" commit-tree -m notes "$t")"; rm -f "$n/.git/objects/${b:0:2}/${b:2}"
done
read_only "where unpushed work is at risk"  "$B/heimdall-volatile-repo-guard" --repo .
in="headless headless-yes" \
read_only "a stop at the usage limit"       "$B/heimdall-quota-resume" record --repo . --text "$QUOTA"
read_only "the files of the map"            python 'import symbolgraph as s; print(s._git_files(os.getcwd()))'
read_only "the audit of a repository"       python 'import repo_audit as a; print(a.audit(os.getcwd()))'
read_only "the synced notes"                bash -c '. "$1/lib/resume-contract.sh"; rc_ctx_branch .' _ "$B"
read_only "the notes of another session"    python 'import chat_worklog; print(chat_worklog.read_worklog(os.getcwd()))'
read_only "whether there is a history"      python 'import frontdoor; print(frontdoor.git_commit_count(os.getcwd()))'
read_only "who else is on these files"      python 'import branch_context as b; print(b._git(os.getcwd(), "log", "--all"))'

echo "== the look for an update, which is about hmd and not about the repository a session is in =="
printf '#!/bin/sh\nexit 7\n' > "$STUBS/curl"; chmod +x "$STUBS/curl"       # the page with the releases does not answer, so git is asked
mkdir -p "$W/hub/randomittin"; ln -s "$W/upstream" "$W/hub/randomittin/heimdall"; git -C "$W/upstream" tag v99.0.0
printf '[url "%s/"]\n\tinsteadOf = https://github.com/\n' "$W/hub" >> "$GIT_CONFIG_GLOBAL"
marker "$W/programs/update" git-update
for n in held yes; do git -C "$W/$n" config protocol.ext.allow always; git -C "$W/$n" config "url.ext::$W/programs/update x.insteadOf" https://github.com/randomittin/heimdall; done
in="held yes" \
read_only "the look for an update" "$B/heimdall-autoupdate" status
want    "the newest version is found" grep -q '99\.0\.0' "$W/out"
finish
