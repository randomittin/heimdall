#!/usr/bin/env bash
# Journey 01 -- install hmd on a clean machine (README "Install", "What the installer writes outside the repo", docs/INSTALL.md).
#
#   A developer with Claude Code, git and their own dotfiles runs install.sh. The installer is the real one, pinned to the tag of the checkout under test and
#   fed from a local snapshot of it (no network), against a throwaway HOME with their own .zshrc and ~/.claude/settings.json:
#     1. it finishes (exit 0, no prompt, no hang), says "Heimdall v<this version> installed" and that all systems go
#     2. ~/.heimdall is a clone at exactly the installed commit; ~/.local/bin/hmd and /heimdall are symlinks into it
#     3. in a new shell (their profile sourced) `hmd` resolves by name and `hmd version` reports this version and commit
#     4. it wrote only what the README documents: ~/.heimdall, the two symlinks, the statusLine entries in ~/.claude/settings.json, ONE PATH line in the profile.
#        Their own profile line and settings key are still there; Claude Code was told about the plugin (marketplace add, plugins install); no keychain access
#     5. running it again is idempotent: exit 0, still one PATH line, same commit
#     6. the next step the README gives works from the installed hmd: `hmd attack ~/.heimdall/fixtures/attack/buggy-webhook --yes` is DENIED
#     7. every subcommand that hands over to a sibling tool reaches it through the installed symlink, and `bin/hmd` reached by a symlink does too
#     8. installing over a ~/.heimdall that holds their records and no clone removes nothing and makes it a clone; a file of theirs in the release's way
#        stops the install, untouched
#     9. an upgrade lands although the release changes a C source an older installer had chmod'ed; a failed one never suggests removing ~/.heimdall
#
# Engines reused: test/install-stranger.test.sh (stranger HOME, PATH setup, statusline, idempotency), test/install-validate.test.sh (fake claude, local source).
# Mutants (test/use-cases/mutants.list): the PATH line is never written, the entry points are copies instead of symlinks.
# shellcheck disable=SC2088  # the ~ in the check names is prose for the user's home, never a path this script expands
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib.sh
. "$HERE/../lib.sh"
uc_begin 01_install_on_a_clean_machine
uc_need_node
uc_need_crypto
uc_tree
uc_fakebin
uc_sandbox install

# the developer's own machine: a profile with a line of theirs and a Claude Code settings file with a key of theirs
printf '# my zshrc\nexport EDITOR=vim\n' > "$UC_HOME/.zshrc"
mkdir -p "$UC_HOME/.claude"
printf '{"theme":"dark"}\n' > "$UC_HOME/.claude/settings.json"

# 1. the installer, from the tree under test
uc_install "$UC_HOME" "$UC_WORK" SHELL=/bin/zsh
CARD="$UC_ROOT/install-1.out"; cp "$UC_OUT" "$CARD"
uc_rc "install.sh finishes" 0
uc_has "the card says this version was installed" "$CARD" "Heimdall v$UC_VERSION installed"
uc_has "the validation gate says all systems go" "$CARD" 'all systems go'
uc_lacks "…and never NOT READY" "$CARD" 'NOT READY'

# 2. what was placed
INSTALLED="$UC_HOME/.heimdall"
if [ "$(git -C "$INSTALLED" rev-parse HEAD 2>/dev/null)" = "$UC_SHA" ]; then uc_ok "~/.heimdall is a clone at exactly the installed commit"; else uc_bad "~/.heimdall is not a clone of the tree under test at $UC_SHA"; fi
dirt="$(git -C "$INSTALLED" status --porcelain --untracked-files=no)"
if [ -z "$dirt" ]; then uc_ok "…and the installer left no tracked file modified"; else uc_bad "the installer modified tracked files" "$(printf '%s' "$dirt" | head -c 200)"; fi
real_launcher="$(cd "$INSTALLED/bin" && pwd -P)/heimdall"
for name in hmd heimdall; do
  link="$UC_HOME/.local/bin/$name"
  if [ -L "$link" ] && [ "$(cd "$(dirname "$(readlink -f "$link")")" && pwd -P)/$(basename "$(readlink -f "$link")")" = "$real_launcher" ]; then
    uc_ok "~/.local/bin/$name is a symlink to the installed launcher"
  else
    uc_bad "~/.local/bin/$name is not a symlink into ~/.heimdall/bin/heimdall" "$(ls -l "$link" 2>&1 | head -c 200)"
  fi
done

# 3. a new shell: the profile is sourced, hmd resolves by name
uc_run "$UC_HOME" "$UC_WORK" SHELL=/bin/zsh -- bash -c '. "$HOME/.zshrc"; command -v hmd; hmd version'
uc_rc "in a new shell hmd resolves and runs" 0
uc_has "…as the installed symlink" "$UC_OUT" '/\.local/bin/hmd'
uc_has "hmd version reports this version" "$UC_OUT" "Heimdall v$UC_VERSION"
uc_has "…and the installed commit" "$UC_OUT" "commit $(printf '%s' "$UC_SHA" | cut -c1-7)"

# 4. only what the README documents, and nothing of theirs lost
if [ "$(grep -c '\.local/bin' "$UC_HOME/.zshrc")" = 1 ]; then uc_ok "the profile gained exactly one PATH line"; else uc_bad "the profile has $(grep -c '\.local/bin' "$UC_HOME/.zshrc") lines naming .local/bin, want 1"; fi
uc_has "…and their own profile line is still there" "$UC_HOME/.zshrc" '^export EDITOR=vim$'
uc_jq "their own settings key is still there" '.theme == "dark"' "$UC_HOME/.claude/settings.json"
uc_jq "the statusLine and subagentStatusLine point at the installed scripts, not at an unresolved variable" \
  '(.statusLine.command | contains("/.heimdall/hooks/statusline.sh")) and (.subagentStatusLine.command | contains("/.heimdall/hooks/subagent-statusline.sh")) and ([.statusLine.command, .subagentStatusLine.command] | all(contains("CLAUDE_PLUGIN_ROOT") | not))' \
  "$UC_HOME/.claude/settings.json"
uc_has "Claude Code was asked to register the marketplace" "$UC_CLAUDE_LOG" "^claude plugins marketplace add .*/\\.heimdall\$"
uc_has "…and to install the plugin" "$UC_CLAUDE_LOG" '^claude plugins install hmd@heimdall$'
extra="$(cd "$UC_HOME" && find . -mindepth 1 -maxdepth 1 ! -name .heimdall ! -name .local ! -name .claude ! -name .zshrc | sort | tr '\n' ' ')"
if [ -z "$extra" ]; then uc_ok "HOME holds only .heimdall, .local, .claude and the profile"; else uc_bad "the installer wrote outside the documented paths" "$extra"; fi
extra="$(cd "$UC_HOME/.local" && find . -mindepth 1 ! -path ./bin ! -path ./bin/hmd ! -path ./bin/heimdall | sort | tr '\n' ' ')"
if [ -z "$extra" ]; then uc_ok "~/.local holds only bin/hmd and bin/heimdall"; else uc_bad "unexpected files under ~/.local" "$extra"; fi
extra="$(cd "$UC_HOME/.claude" && find . -mindepth 1 ! -name settings.json | sort | tr '\n' ' ')"
if [ -z "$extra" ]; then uc_ok "~/.claude holds only settings.json"; else uc_bad "unexpected files under ~/.claude" "$extra"; fi
if [ ! -s "$UC_SECURITY_LOG" ]; then uc_ok "the keychain was never asked"; else uc_bad "the installer asked the keychain" "$(head -c 200 "$UC_SECURITY_LOG")"; fi

# 5. again: idempotent
uc_install "$UC_HOME" "$UC_WORK" SHELL=/bin/zsh
uc_rc "running install.sh again" 0
uc_has "…recognises the existing install and updates it in place" "$UC_OUT" "Updating Heimdall \\($UC_REF\\)"
if [ "$(grep -c '\.local/bin' "$UC_HOME/.zshrc")" = 1 ]; then uc_ok "…and does not append a second PATH line"; else uc_bad "the second install appended another PATH line"; fi
if [ "$(git -C "$INSTALLED" rev-parse HEAD 2>/dev/null)" = "$UC_SHA" ]; then uc_ok "…and stays at the same commit"; else uc_bad "the second install moved ~/.heimdall off $UC_SHA"; fi

# 6. the README's next step, from the installed hmd
uc_run "$UC_HOME" "$UC_WORK" -- "$UC_HOME/.local/bin/hmd" attack "$UC_HOME/.heimdall/fixtures/attack/buggy-webhook" --yes
uc_rc "hmd attack ~/.heimdall/fixtures/attack/buggy-webhook, as the README says, is DENIED" 1
uc_has "…with the verdict card" "$UC_OUT" 'VERDICT: DENIED'

# 7. subcommands that hand over to a sibling tool. $0 is the symlink in ~/.local/bin, where no sibling lives, so each must answer exactly as the
# installed tool itself does. Only --help: nothing is started or changed.
for pair in caveman:caveman volatile-repo-guard:volatile-repo-guard ui:ui inbox:inbox-deliver app:app settings-guard:settings-guard hooks:hooks \
  caveman-audit:caveman-compliance cost-forensics:cost-forensics branch-context:branch-context collision:collision task:task land:land \
  issue:issue-corpus memory:memory vm-bench:vm-bench caveman-eval:caveman-eval web:web plan-verify:plan-verify metric-audit:metric-compliance \
  unconnected:unconnected; do
  arm="${pair%%:*}"; tool="$(dirname "$real_launcher")/heimdall-${pair#*:}"
  uc_run "$UC_HOME" "$UC_WORK" -- "$tool" --help
  want_rc="$UC_RC"; want="$(cat "$UC_OUT" "$UC_ERR")"
  uc_run "$UC_HOME" "$UC_WORK" -- "$UC_HOME/.local/bin/hmd" "$arm" --help
  if [ "$UC_RC" = "$want_rc" ] && [ -n "$want" ] && [ "$(cat "$UC_OUT" "$UC_ERR")" = "$want" ]; then
    uc_ok "hmd $arm --help through the symlink reaches heimdall-${pair#*:}"
  else
    uc_bad "hmd $arm --help through the symlink does not answer as heimdall-${pair#*:} does (rc $UC_RC, want $want_rc)" "$(head -c 200 "$UC_ERR")"
  fi
done
# a new arm written the old way is caught here even though it is not in the list above
uc_lacks "no arm of the launcher looks for its sibling beside the path it was invoked by" "$real_launcher" 'dirname "\$0"'
mkdir -p "$UC_ROOT/elsewhere"
ln -s "$(dirname "$real_launcher")/hmd" "$UC_ROOT/elsewhere/hmd"
uc_run "$UC_HOME" "$UC_WORK" -- /bin/bash "$UC_ROOT/elsewhere/hmd" app --help
uc_rc "a symlink to bin/hmd in another directory runs a sibling subcommand" 0

# 8. a home that holds their records and no clone (written there with no program installed in it)
KEPT="$UC_ROOT/kept/home"; mkdir -p "$KEPT/.heimdall/app/pair-optin"
printf 'their recorded off\n' > "$KEPT/.heimdall/app/pair-optin/record.json"; printf 'their team key\n' > "$KEPT/.heimdall/team.json"
uc_install "$KEPT" "$UC_WORK" SHELL=/bin/zsh
uc_rc "install.sh over a home with records and no clone finishes" 0
kept="$(cat "$KEPT/.heimdall/app/pair-optin/record.json" "$KEPT/.heimdall/team.json" 2>/dev/null)"
if [ "$kept" = "$(printf 'their recorded off\ntheir team key')" ]; then uc_ok "…with their records as they were"; else uc_bad "…their records are gone or changed"; fi
if [ "$(git -C "$KEPT/.heimdall" rev-parse HEAD 2>/dev/null)" = "$UC_SHA" ]; then uc_ok "…and it is now a clone at the installed commit"; else uc_bad "…but it is not a clone at the installed commit"; fi
WAY="$UC_ROOT/way/home"; mkdir -p "$WAY/.heimdall"; printf 'theirs\n' > "$WAY/.heimdall/VERSION"
uc_install "$WAY" "$UC_WORK" SHELL=/bin/zsh
uc_rc "a file of theirs where the release has one stops the install" 1
uc_has "…which says nothing was removed" "$UC_OUT" 'nothing in it was removed'
if [ "$(cat "$WAY/.heimdall/VERSION" 2>/dev/null)" = theirs ]; then uc_ok "…and their file is untouched"; else uc_bad "…but their file was overwritten or removed"; fi
uc_lacks "…with no suggestion to remove the directory" "$UC_OUT" 'rm -rf'

# 9. upgrades
NEXT="$UC_ROOT/next"; cp -R "$UC_TREE" "$NEXT"
printf '\n/* the next release */\n' >> "$NEXT/bin/edit-tracker.c"
git -C "$NEXT" -c core.hooksPath=/dev/null -c user.name=uc -c user.email=uc@example.invalid commit -qam 'next release' && git -C "$NEXT" tag v-next
chmod +x "$INSTALLED/bin/edit-tracker.c"   # as an older installer left it
uc_install "$UC_HOME" "$UC_WORK" SHELL=/bin/zsh HEIMDALL_REPO="$NEXT" HEIMDALL_REF=v-next
uc_rc "upgrading to a release that changes bin/edit-tracker.c finishes" 0
if [ "$(git -C "$INSTALLED" rev-parse HEAD)" = "$(git -C "$NEXT" rev-parse HEAD)" ]; then uc_ok "…at the new release"; else uc_bad "…but ~/.heimdall did not move to it"; fi
uc_install "$UC_HOME" "$UC_WORK" SHELL=/bin/zsh HEIMDALL_REF=v-none
uc_rc "an upgrade that cannot fetch fails" 1
uc_lacks "…without suggesting that ~/.heimdall be removed" "$UC_OUT" 'rm -rf'

uc_finish
