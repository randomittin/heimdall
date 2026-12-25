#!/usr/bin/env bash
# ship.sh — bump, scan, push, verify, and release in one step ("step 1", automated).
#
# Runs the full routine you've been doing by hand. The version bump is the LAST mutating
# step and happens ONLY after every pre-push guard is green, so a blocked guard can never
# strand a "chore(release)" commit with no tag/release/npm (the dangling-bump defect):
#   0. PRE-FLIGHT VALIDATION — no mutation, no commit. Resolve the next version (for
#      messages only), prove the release prerequisites (gh/npm auth), then run every gate
#      that can fail a release BEFORE bumping:
#        - bash -n on the release scripts (a broken release script must never be committed)
#        - gitleaks over FULL history (the same secret gate the pre-push hook runs)
#        - heimdall-landmine-lint on the shell scripts (the same strict-mode gate)
#      A failure here leaves ZERO new commits and a working tree `git checkout -- .` restores.
#   1. VERSION BUMP — only now, guards green: bump .claude-plugin/plugin.json (default:
#      patch) + render/sync the tag-derived artifacts + commit, all in one shot. This commit
#      is what makes auto-update fire: bin/heimdall-autoupdate compares the installed
#      plugin.json version to the GitHub releases/latest tag, so a ship MUST advance the
#      version + publish a Release or no client rolls forward.
#   2. git push origin BRANCH  (the repo's own pre-push guard re-runs here as a backstop —
#      but it already passed in step 0, so it cannot strand the bump commit).
#   3. R9 — independent verify from a FRESH clone of origin:
#        (a) gitleaks clean on the pushed history
#        (b) every author+committer email is on the identity allowlist
#        (c) origin HEAD matches local HEAD
#   4. TAG + GitHub RELEASE (only AFTER R9 passes — release only verified-clean history):
#      git tag vX.Y.Z, push the tag, publish a Release whose notes are DERIVED from this
#      repo's conventional commits (bin/generate-changelog), attach the minisign signature.
#   4b. SITE PINS — once the Release is live (the tag is on origin, so the digest a page pins can be
#      checked against the bytes the tag serves): re-render every version pin and the install.sh
#      sha256 in the marketing-site checkout (heimdall-site: $HEIMDALL_SITE_DIR, else ../heimdall-site),
#      REFUSE unless every pinned digest is the sha256 of `git show <tag>:install.sh`, stage only the
#      tracked files that carry those pins, commit them TOGETHER with netlify.toml, run
#      `bin/heimdall-repo-checks run --repo <site>` (the receipt the push gate needs), push main.
#      A site problem never costs the npm publish below: it is reported last, with a non-zero exit.
#   5. NPM PUBLISH — publish the npx wrappers (packages/runheimdall AND packages/runhmd: one
#      release, two npm names, one shared install.sh pin) to the registry, so `npx runheimdall`
#      and `npx runhmd` resolve to the version this ship just cut. Publishing used to live
#      OUTSIDE this script as a human step, and the human forgot: npm sat at 2.0.5 while the
#      plugin shipped 2.2.6. Same disease as the orphaned Releases, same cure.
#
# Stops at the first failure. Nothing is bumped, committed, or pushed if a guard fails.
# Exit 0 = everything green — INCLUDING that the Release is live on GitHub and the wrapper is
# live on npm. A run that cannot publish fails non-zero; it never prints a green banner over an
# unpublished release.
#
# Usage:
#   release/ship.sh            full: patch-bump -> scan -> push -> R9 -> tag+release -> npm
#   release/ship.sh --minor    bump the minor version instead of patch
#   release/ship.sh --major    bump the major version
#   release/ship.sh --version X.Y.Z   set an explicit version
#   release/ship.sh --no-bump  ship without bumping (no new version/tag/release)
#   release/ship.sh --print-next   print the next version per the bump flag, exit (no mutation)
#   release/ship.sh --check    local scan + pending-commit preview, do NOT push/bump
#   release/ship.sh --dry-run  print the exact `gh release` + `npm publish` commands, publish NOTHING
#   release/ship.sh --release-only  publish the manifest's current version (orphan recovery; signs the tagged commit's install.sh)
#   release/ship.sh --npm-only publish the manifest's current version to npm ONLY, from the tagged commit's files (npm drift recovery)
#   release/ship.sh --no-npm   ship without publishing to npm
#   release/ship.sh -h         this help

set -euo pipefail

# ── Config (edit if the repo's facts change) ─────────────────────────────────
BRANCH="main"
# The npx wrappers published to npm: ONE release, TWO package names, one shared install.sh pin —
# packages/runheimdall (installs hmd) and packages/runhmd (the same verified install, then
# `hmd attack <path>`). Neither package.json version is a second source of truth:
# release/sync-release.sh re-points BOTH FROM the plugin manifest on every release sync, and
# publish_npm refuses to publish if either ever disagrees. runheimdall is first, so it is the
# default package for every helper below that is called without a package argument.
NPM_PKG_DIRS="packages/runheimdall packages/runhmd"
# Where the npm helpers read the wrappers (and the default-command notice reads bin/heimdall) from. Empty = this working tree, which is what a full ship has just committed. --npm-only
# sets it to an export of the TAGGED commit, so a recovery publish reads those files and never the working tree (see "The release commit and the sweep receipt" below). Assigned
# here so that a stray environment variable of the same name cannot redirect a publish.
NPM_EXPORT_ROOT=""
# The commit a post-tag run grades and ships from: require_full_sweep_receipt <tag> sets it to the commit that tag names.
RELEASE_COMMIT=""
# What find_archived_receipt reports: the archived sweep receipt that vouches for the tag and what it graded, or why each file it tried does not. Assigned here, and afresh on every call, so that a stray
# environment variable of the same name cannot stand in for a receipt.
ARCHIVED_RECEIPT=""; ARCHIVED_HOW=""; ARCHIVED_NOTES=""
# The author/committer identity allowlist is NOT duplicated here — R9 (b) below
# delegates to bin/heimdall-check-identities, the single source of truth shared
# with the native pre-push hook, so the release gate and pre-push gate can never
# drift apart. (See release/ship.sh R9 step 3(b).)

# ── Output helpers (TTY-gated: plain when piped, no ANSI garbage in logs) ─────
if [ -t 1 ]; then
  R=$'\033[0m'; B=$'\033[1m'; G=$'\033[32m'; RED=$'\033[31m'; Y=$'\033[33m'; D=$'\033[2m'
else
  R=""; B=""; G=""; RED=""; Y=""; D=""
fi
ok()   { printf '  %s✓%s %s\n' "$G" "$R" "$*"; }
warn() { printf '  %s!%s %s\n' "$Y" "$R" "$*"; }
step() { printf '\n%s▸ %s%s\n' "$B" "$*" "$R"; }
die()  { printf '\n  %s✗ %s%s\n' "$RED" "$*" "$R" >&2; exit 1; }

usage() {
  cat <<'USAGE'
ship.sh — bump, scan, push, verify, and release in one step.

  release/ship.sh              patch-bump -> scan -> push -> R9 verify -> tag + release -> npm
  release/ship.sh --minor      bump minor instead of patch
  release/ship.sh --major      bump major
  release/ship.sh --version X.Y.Z   set an explicit version
  release/ship.sh --no-bump    ship without a version bump (no tag/release)
  release/ship.sh --print-next print the next version (no mutation), exit
  release/ship.sh --check      local secret scan + show pending commits, do NOT push/bump
  release/ship.sh --dry-run    print the EXACT gh release + npm publish commands, publish NOTHING
  release/ship.sh --release-only  publish the version already in the manifest (recover a
                               ship that died between the bump commit and the tag) and
                               pin the site to it (idempotent: re-run it to finish a site pin)
  release/ship.sh --npm-only   publish the version already in the manifest to npm ONLY —
                               no bump, no tag, no push (recover npm drift, e.g. npm stuck
                               at 2.0.5 while the manifest ships 2.2.6)
  release/ship.sh --no-npm     ship without publishing to npm
  release/ship.sh -h           this help

A release (tag, GitHub Release or npm publish) requires a green FULL sweep receipt at HEAD
(receipts/last-full-green.json, written by `bash test/run-all.sh`); the incremental `--since-green`
receipt the push gate accepts is not enough, and nothing is bumped without it.
--release-only and --npm-only run AFTER the tag exists, so they grade the TAGGED commit, not HEAD: the receipt
must have graded the tag's own `chore(release): vX.Y.Z` commit, or the commit it was bumped from (journal and
ledger commits aside) while that commit only re-pins version files. Commits after the tag do not matter:
--npm-only publishes the files of the tagged commit (never the working tree) and --release-only signs the
tagged commit's install.sh. Anything else refuses, naming the tag's commit and why. When last-full-green.json
has moved on to a later sweep, the receipt may be the archived one of its own sweep (receipts/full-green/
<head_sha>.json, the newest 20 green full sweeps), held to the same checks.
Stops at the first failure. Nothing is pushed if the local scan finds leaks.
A run that CANNOT publish a release or publish to npm fails loudly in preflight — it
never bumps, warns, and exits 0 (that silent skip is what stranded v2.2.3/v2.0.17/v2.0.13
as unreleased tags, and what let npm drift 20 patch versions behind the repo).
USAGE
}

# ── Version helpers ──────────────────────────────────────────────────────────
PLUGIN_MANIFEST=".claude-plugin/plugin.json"   # the SOLE authoritative plugin version (audit 6634)

read_version() {  # echo the current plugin.json version (X.Y.Z); die on a non-semver value
  local v
  v="$(sed -n 's/.*"version"[[:space:]]*:[[:space:]]*"\([0-9]*\.[0-9]*\.[0-9]*\)".*/\1/p' "$PLUGIN_MANIFEST" | head -1)"
  printf '%s' "$v" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$' || die "plugin.json version not semver: '${v:-<none>}'"
  printf '%s' "$v"
}

compute_next() {  # $1=current X.Y.Z, $2=kind(patch|minor|major|explicit), $3=explicit value
  local cur="$1" kind="$2" explicit="${3:-}"
  local MA MI PA; IFS=. read -r MA MI PA <<<"$cur"
  case "$kind" in
    patch)    printf '%s.%s.%s' "$MA" "$MI" "$((PA+1))" ;;
    minor)    printf '%s.%s.0'  "$MA" "$((MI+1))" ;;
    major)    printf '%s.0.0'   "$((MA+1))" ;;
    explicit) printf '%s' "$explicit" ;;
  esac
}

write_version() {  # $1=new version — rewrite plugin.json's version field in place (atomic)
  local new="$1" tmp="${PLUGIN_MANIFEST}.bump.$$"
  sed "s/\(\"version\"[[:space:]]*:[[:space:]]*\"\)[0-9]*\.[0-9]*\.[0-9]*\(\"\)/\1${new}\2/" \
    "$PLUGIN_MANIFEST" > "$tmp" || { rm -f "$tmp"; die "version rewrite failed"; }
  grep -Eq "\"version\"[[:space:]]*:[[:space:]]*\"${new}\"" "$tmp" \
    || { rm -f "$tmp"; die "version rewrite did not take (manifest format unexpected)"; }
  mv "$tmp" "$PLUGIN_MANIFEST"
}

# ── The release commit and the sweep receipt ─────────────────────────────────
# WHY THIS EXISTS (the bump staled its own receipt). A full ship grades the green FULL sweep receipt BEFORE it bumps, so it grades the commit it was asked to ship.
# The bump then commits `chore(release): vX.Y.Z` -- one commit no sweep ever saw -- and tags it, and from then on every check of the receipt at HEAD refused it: a
# `--npm-only` run after a failed or skipped npm publish (the npm-drift recovery) died with "graded <the commit before the bump>, HEAD is <the bump>" although nothing had
# landed since. The ship had invalidated its own authority.
#
# THE RULE (the post-tag modes only, --npm-only and --release-only; a NEW full ship still grades the commit it is about to bump, strictly). The tag v<version> names the release
# commit T, and a post-tag run grades T and ships T -- HEAD is not looked at. The receipt that graded <receipt-sha> covers T when
#   - <receipt-sha> is T itself (a sweep recorded at the bump), or
#   - <receipt-sha> is T's one parent -- the commit the ship graded and then bumped -- give or take commits that touch only paths this repo's OWN hooks write
#     (bin/lib/hook-owned-path.sh: journal entries, ledger records; the standing rule, the very one the ship applied to that commit before it bumped), AND T does nothing but
#     re-pin version files: exactly one parent, titled exactly `chore(release): v<version>`, really moves the manifest version, and changes only files the bump writes
#     (release_commit_pins_only).
# The tag must also name what it is called: T's own manifest says <version>. Everything after T is irrelevant -- journal commits, code commits, an uncommitted edit -- because
# nothing the receipt proves is read from it.
#
# HEAD OR THE TAG? THE TAG. An earlier version of this rule graded HEAD and walked the chain from the receipt through the hook-owned commits on either side of the bump. That
# graded the wrong object: what a release ships is T, so the receipt is graded at T and what ships is T's own bytes, never the working tree's.
#   --npm-only     exports packages/ of T (and bin/heimdall, for the default-command notice) with `git archive` into a throwaway directory and publishes THERE (export_commit_files,
#                  NPM_EXPORT_ROOT). An uncommitted edit under packages/, or a commit that landed after the tag, cannot ship without proof.
#   --release-only signs T's install.sh -- the bytes the tag serves and bin/heimdall-autoupdate verifies the signature against -- and refuses a release-manifest.json whose
#                  install_sha256 is not that file's (the manifest is ignored build output, so it cannot be read from T; what it claims is checked against T instead).
#   Not read from T, on purpose: the release notes (Release prose, editable afterwards with `gh release edit`; nothing installs or verifies it) and the working tree's plugin.json,
#   which only names WHICH tag a recovery run is about -- T's own manifest must say the same version, and the files that ship come from T.
# A --release-only run that has to CREATE the tag (the ship died between the bump and the tag) has no T to grade: it tags HEAD, so it must pass the strict ordinary check at HEAD,
# exactly as a full ship does. And a sweep recorded at a HEAD past the tag proves HEAD, not T, so it does not cover the tag: the refusal says so and names the commit to re-sweep.
#
# THE ARCHIVE (the anchor moves on). receipts/last-full-green.json is the chain anchor, and every later green sweep of main replaces it -- so a release that WAS swept green could no longer be published once main
# had been swept again: the post-tag modes read only the anchor, and a sweep of later main is a receipt for a commit past the tag, which does not cover it (above). test/run-all.sh therefore also files an atomic
# copy of every green FULL receipt as receipts/full-green/<head_sha>.json (the newest 20 are kept), and when the anchor cannot vouch for the tag the post-tag modes try those (find_archived_receipt): the file filed
# for T, the one for T's parent, then every other. An archived receipt is held to exactly what the anchor is held to -- full_receipt_shape (green, clean, kind full and not aborted, THIS repo), receipt_covers_tag (the
# same coverage rule, journal and ledger commits aside) and full_receipt_verified (verify-receipt when it has a cache block, the cold receipt of an x.y.0 release) -- and to one thing more: the file must be named for
# the commit it graded, which is how test/run-all.sh writes it. The bare path (a NEW full ship) never reads the archive: it grades HEAD, which only the newest sweep can have graded.
#
# FAIL CLOSED. Anything that cannot be answered (a tag that does not resolve, a commit that is no ancestor, a file git cannot show, a mode, a status the bump never produces, an
# export that is not T's own bytes) is a refusal that names its reason. None of the functions below tags, commits or pushes; the only thing they write is the export.

# RELEASE_BUMP_PATHS -- every file the version bump writes and commits, one per line, enumerated from the bump step at the bottom of this script: write_version (the manifest),
# bump_default_ref (install.sh), render_version_surfaces (VERSION, README.md), render_agy_manifest (.antigravity-plugin/plugin.json) and sync_release_artifacts (release/sync-release.sh: both npx wrappers' package.json,
# packages/runheimdall/README.md -- the byte copy of README.md -- vercel.json, _redirects; the manifest again). test/ship-npm-only-after-bump.test.sh runs the REAL bump and
# fails unless the files it changes are exactly this list, and checks the newest real `chore(release)` commit against the shape rule, so a bump that learns a new file cannot
# go unnoticed. CHANGELOG.md is the one other path the exemption admits, and only in its release heading (the bump writes it nowhere today).
RELEASE_BUMP_PATHS=".claude-plugin/plugin.json
.antigravity-plugin/plugin.json
VERSION
README.md
install.sh
_redirects
vercel.json
packages/runheimdall/README.md
packages/runheimdall/package.json
packages/runhmd/package.json"

# What a pure re-pin blanks before two versions of a file are compared: every X.Y.Z and every 64-hex sha256 digest (install.sh's digest moves with its DEFAULT_REF).
RELEASE_PIN_BLANK='s/[0-9]+\.[0-9]+\.[0-9]+/X.Y.Z/g; s/[0-9a-fA-F]{64}/<sha256>/g'

# manifest_version_at <commit> -- the plugin manifest's version (X.Y.Z) as recorded in that commit; prints nothing when it is absent, unreadable or not semver.
manifest_version_at() {
  local v
  v="$(git show "${1}:${PLUGIN_MANIFEST}" 2>/dev/null | jq -r '.version // empty' 2>/dev/null)" || v=""
  [[ "$v" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] && printf '%s' "$v"
  return 0
}

# non_hook_changes <from> <to> -- print every path that differs between the two commits minus the shapes this repo's OWN hooks write (bin/lib/hook-owned-path.sh).
# Empty output + exit 0 = nothing a human or an agent wrote changed. Exit 1 with nothing printed = it cannot be answered (<from> is no ancestor of <to>, the shared allowlist
# is missing, git failed): the caller must read that as "changed". --no-renames so a file renamed INTO a hook-owned shape still shows the path it left.
non_hook_changes() {
  local from="$1" to="$2" paths
  [ -r "$REPO_ROOT/bin/lib/hook-owned-path.sh" ] || return 1
  git merge-base --is-ancestor "$from" "$to" 2>/dev/null || return 1
  paths="$(git diff --name-only --no-renames "$from" "$to" 2>/dev/null)" || return 1
  # shellcheck source=../bin/lib/hook-owned-path.sh disable=SC1091
  . "$REPO_ROOT/bin/lib/hook-owned-path.sh"
  printf '%s\n' "$paths" | sed '/^$/d' | grep -Ev "^${HMD_HOOK_OWNED_PATH_RE}\$" || true
}

# version_pins_only <parent> <commit> <path> -- 0 iff <path> reads the same in both commits once every X.Y.Z and every 64-hex digest is blanked. A file git cannot show on
# either side is a refusal, never two empty streams that compare equal.
version_pins_only() {
  local a="$1" b="$2" path="$3"
  git cat-file -e "${a}:${path}" 2>/dev/null && git cat-file -e "${b}:${path}" 2>/dev/null || return 1
  cmp -s <(git show "${a}:${path}" 2>/dev/null | sed -E "$RELEASE_PIN_BLANK") \
         <(git show "${b}:${path}" 2>/dev/null | sed -E "$RELEASE_PIN_BLANK")
}

# changelog_release_heading_only <parent> <commit> <version> -- 0 iff the CHANGELOG.md diff touches nothing but the release heading: lines added are `## [<version>]...`
# headings, lines removed are the `## [Unreleased]...` or `## [<version>]...` heading they replace, and blank lines. A body line, another release's heading or a diff with no
# hunk at all fails. Read from a zero-context diff: the file header precedes the first `@@` and is skipped, so a body line that merely starts with `--` cannot pass for one.
changelog_release_heading_only() {
  local a="$1" b="$2" ver="$3" out line in_hunk=0
  out="$(git diff -U0 --no-color --no-renames "$a" "$b" -- CHANGELOG.md 2>/dev/null)" || return 1
  while IFS= read -r line; do
    case "$line" in
      "@@"*) in_hunk=1; continue ;;
    esac
    [ "$in_hunk" -eq 1 ] || continue
    case "$line" in
      "\\ "*) ;;   # "\ No newline at end of file"
      "+## [${ver}]"*|"-## [${ver}]"*|"-## [Unreleased]"*) ;;
      *) [[ "$line" =~ ^[+-][[:space:]]*$ ]] || return 1 ;;
    esac
  done <<<"$out"
  [ "$in_hunk" -eq 1 ]
}

# release_commit_pins_only <commit> -- 0 iff <commit> is a version bump and NOTHING but a version bump: exactly one parent; subject exactly `chore(release): v<version>`; the
# manifest version really moved; every changed path is one the bump writes (RELEASE_BUMP_PATHS) or CHANGELOG.md; every one an in-place edit with its file mode untouched; each
# file differing from its parent only in version numbers and sha256 digests (CHANGELOG.md only in its release heading). Prints WHY NOT on one line and returns 1 otherwise.
# Needs only git and the commit, not a receipt or a tag, so it can be pointed at any historical bump.
release_commit_pins_only() {
  local rc="$1" ver tag old_ver p1="" extra="" subject changed meta path status omode nmode
  ver="$(manifest_version_at "$rc")"
  [ -n "$ver" ] || { printf 'cannot read a semver version from %s in the release commit' "$PLUGIN_MANIFEST"; return 1; }
  tag="v$ver"
  read -r _ p1 extra <<<"$(git rev-list --parents -n 1 "$rc" 2>/dev/null)" || true
  [ -n "$p1" ] || { printf 'the release commit has no parent'; return 1; }
  [ -z "$extra" ] || { printf 'the release commit has more than one parent, a version bump has exactly one'; return 1; }
  subject="$(git log -1 --format=%s "$rc" 2>/dev/null)" || subject=""
  [ "$subject" = "chore(release): $tag" ] \
    || { printf 'the release commit is titled "%s", not "chore(release): %s"' "$subject" "$tag"; return 1; }
  old_ver="$(manifest_version_at "$p1")"
  [ "$old_ver" != "$ver" ] \
    || { printf 'the release commit does not move the manifest version (it is still %s)' "$ver"; return 1; }
  changed="$(git diff --raw --no-renames "$p1" "$rc" 2>/dev/null)" || changed=""
  [ -n "$changed" ] || { printf 'cannot list the files the release commit changes'; return 1; }
  while IFS=$'\t' read -r meta path; do
    [ -n "$path" ] || continue
    read -r omode nmode _ _ status <<<"$meta"
    omode="${omode#:}"
    if [ "$path" != "CHANGELOG.md" ] && ! grep -Fxq -- "$path" <<<"$RELEASE_BUMP_PATHS"; then
      printf '%s is not a file the version bump writes' "$path"; return 1
    fi
    case "$status" in
      M) ;;
      A) printf '%s is added in the release commit, only in-place edits of version files are exempt' "$path"; return 1 ;;
      D) printf '%s is deleted in the release commit, only in-place edits of version files are exempt' "$path"; return 1 ;;
      *) printf '%s changes type (%s) in the release commit, only in-place edits of version files are exempt' "$path" "$status"; return 1 ;;
    esac
    [ "$omode" = "$nmode" ] || { printf '%s changes its file mode (%s to %s) in the release commit' "$path" "$omode" "$nmode"; return 1; }
    if [ "$path" = "CHANGELOG.md" ]; then
      changelog_release_heading_only "$p1" "$rc" "$ver" \
        || { printf 'CHANGELOG.md changes more than the %s release heading' "$tag"; return 1; }
    else
      version_pins_only "$p1" "$rc" "$path" \
        || { printf '%s changes more than version numbers and sha256 digests' "$path"; return 1; }
    fi
  done <<<"$changed"
  return 0
}

# receipt_covers_tag <receipt-sha> <tag> <commit> -- can the receipt that graded <receipt-sha> vouch for <commit>, the release commit tag <tag> names? Prints what the receipt graded
# ("the tagged commit itself", "the commit the tag was bumped from (<sha>)", ...) and returns 0 when it can; prints the reason and returns 1 when it cannot. The rule, and why it is
# the tag and not HEAD, are at the top of this section. Nothing past <commit> is looked at.
receipt_covers_tag() {
  local r_sha="$1" tag="$2" rc="$3" ver tag_ver p1 changes why
  ver="${tag#v}"
  tag_ver="$(manifest_version_at "$rc")"
  [ "$tag_ver" = "$ver" ] \
    || { printf 'tag %s names %s, whose manifest says %s, not %s' "$tag" "${rc:0:12}" "${tag_ver:-<unreadable>}" "$ver"; return 1; }
  if [ "$r_sha" = "$rc" ]; then printf 'the tagged commit itself'; return 0; fi
  why="$(release_commit_pins_only "$rc")" \
    || { printf '%s, so only a receipt that graded the tagged commit itself can cover it' "$why"; return 1; }
  p1="$(git rev-parse -q --verify "${rc}^" 2>/dev/null)" || { printf 'the tagged commit has no parent'; return 1; }
  if [ "$r_sha" = "$p1" ]; then printf 'the commit the tag was bumped from (%s)' "${p1:0:12}"; return 0; fi
  changes="$(non_hook_changes "$r_sha" "$p1")" \
    || { printf 'the receipt graded %s, which is not an ancestor of %s, the commit the tag was bumped from' "${r_sha:0:12}" "${p1:0:12}"; return 1; }
  [ -z "$changes" ] \
    || { printf 'the receipt graded %s, not the tagged commit or the commit it was bumped from (%s): commits landed in between that touch: %s' \
           "${r_sha:0:12}" "${p1:0:12}" "$(printf '%s\n' "$changes" | head -3 | paste -sd, -)"; return 1; }
  printf '%s, which only journal/ledger commits separate from the commit the tag was bumped from (%s)' "${r_sha:0:12}" "${p1:0:12}"
}

# sha256_of <file> -- its bare sha256 hex digest (sha256sum on Linux, shasum on macOS); fails when neither is installed.
sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | awk '{print $1}'
  else
    return 1
  fi
}

# export_commit_files <commit> <dest-dir> <path>... -- write the named tracked paths of <commit> under <dest-dir>, exactly as that commit holds them (git archive: nothing is read from
# the working tree or the index), then PROVE it: every file the commit holds under those paths must be there and, for a regular file, hash to the commit's own blob. `git archive`
# obeys .gitattributes and $GIT_DIR/info/attributes -- export-ignore drops a file, export-subst and eol/filter rules rewrite one -- and a publish that quietly differs from the tag is
# the very thing this export exists to prevent, so a mismatch is a refusal, never a warning.
export_commit_files() {
  local commit="$1" dest="$2" listing entry meta path mode oid
  shift 2
  mkdir -p "$dest" || die "cannot create $dest"
  git archive --format=tar "$commit" -- "$@" | tar -x -f - -C "$dest" \
    || die "could not export $* of ${commit:0:12} (git archive failed) — nothing is published or signed from files that cannot be read back out of the commit"
  listing="$(git ls-tree -r -z "$commit" -- "$@" | tr '\0' '\n')" || die "could not list $* of ${commit:0:12}"
  while IFS= read -r entry; do
    meta="${entry%%$'\t'*}"; path="${entry#*$'\t'}"
    read -r mode _ oid <<<"$meta"
    [ -e "$dest/$path" ] || [ -L "$dest/$path" ] \
      || die "the export of ${commit:0:12} is not byte-identical to the commit ($path was not written) — a .gitattributes or info/attributes rule (export-ignore, export-subst, eol) changed what git archive wrote, and bytes the receipt did not prove must not ship"
    case "$mode" in
      100644|100755)
        [ "$(git hash-object --no-filters -- "$dest/$path")" = "$oid" ] \
          || die "the export of ${commit:0:12} is not byte-identical to the commit ($path differs from the commit's blob) — a .gitattributes or info/attributes rule (export-ignore, export-subst, eol) changed what git archive wrote, and bytes the receipt did not prove must not ship" ;;
    esac
  done <<<"$listing"
}

# ── Release notes + publication ──────────────────────────────────────────────
# WHY THIS IS NOT `--generate-notes`: every published Release carried an 83-byte
# GitHub-boilerplate body ("Full Changelog: <compare-link>") — technically a release, but it
# told a reader nothing about what shipped. Notes are now derived from the repo's OWN
# conventional-commit history via bin/generate-changelog, which is the same generator
# CHANGELOG.md uses, so the Release body and the changelog can never tell different stories.

# prev_release_tag — the tag the notes range starts from: the newest vX.Y.Z tag that is an
# ANCESTOR of HEAD and is not $1 itself. Prints nothing when there is no prior tag (the
# caller then falls back to the full history), which is the correct first-release behaviour.
prev_release_tag() {
  local exclude="$1"
  git tag --list 'v[0-9]*.[0-9]*.[0-9]*' --sort=-v:refname --merged HEAD 2>/dev/null \
    | grep -Fxv "$exclude" | head -1
}

# has_content <text> — true iff <text> holds at least one non-whitespace character.
# PURE BASH, on purpose: never `printf '%s' "$text" | grep -q '[^[:space:]]'`. grep -q exits at
# its first match without draining stdin, so a multi-line body bigger than the pipe buffer
# (64 KiB) leaves printf mid-write — EPIPE ("printf: write error: Broken pipe") — and this
# script's `set -o pipefail` turns that into a failed pipeline: a body full of real content then
# reads as EMPTY. That is how the first release whose notes range outgrew 64 KiB (890 commits,
# 74 KB of notes, most of them auto-generated journal:/wip: commits) was refused with "came out
# EMPTY" while the generator had produced every line. A regex test has no pipe, so it has no
# size threshold and no SIGPIPE.
has_content() { [[ "$1" =~ [^[:space:]] ]]; }

# build_release_notes <tag> <outfile> — write the Release body for <tag> to <outfile>.
# Source of truth, in order:
#   1. CHANGELOG.md — if it carries a section for THIS exact version, that hand-curated
#      prose wins (a human wrote something better than a commit list).
#   2. bin/generate-changelog — conventional commits since the previous tag.
# Hard-fails rather than publishing an empty body: a Release with no notes is the boilerplate
# no-op this function exists to end.
build_release_notes() {
  local tag="$1" out="$2" version="${1#v}" prev notes_body=""

  # (1) A curated CHANGELOG.md section for this exact version, if one exists.
  if [ -f "$REPO_ROOT/CHANGELOG.md" ]; then
    notes_body="$(awk -v v="$version" '
      $0 ~ "^## \\[" v "\\]" { grab = 1; next }
      grab && /^## / { exit }
      grab { print }
    ' "$REPO_ROOT/CHANGELOG.md" 2>/dev/null || true)"
    # Strip to nothing if the section held only blank lines.
    has_content "$notes_body" || notes_body=""
  fi

  # (2) Otherwise derive from conventional commits since the previous tag.
  if [ -z "$notes_body" ]; then
    prev="$(prev_release_tag "$tag")"
    local gen="$REPO_ROOT/bin/generate-changelog"
    if [ -x "$gen" ]; then
      if [ -n "$prev" ]; then
        notes_body="$("$gen" --since "$prev" --version "$version" 2>/dev/null || true)"
      else
        notes_body="$("$gen" --version "$version" 2>/dev/null || true)"
      fi
      # generate-changelog emits its own "## [version] - date" heading; drop it so the
      # Release title is not duplicated inside the body.
      notes_body="$(printf '%s\n' "$notes_body" | sed '1{/^## \[/d;}')"
    fi
  fi

  # (3) Last resort: a plain commit list. Still real content, never boilerplate.
  if ! has_content "$notes_body"; then
    prev="$(prev_release_tag "$tag")"
    if [ -n "$prev" ]; then
      notes_body="$(git log --no-merges --pretty=format:'- %s' "${prev}..HEAD" 2>/dev/null || true)"
    else
      notes_body="$(git log --no-merges --pretty=format:'- %s' HEAD 2>/dev/null || true)"
    fi
  fi

  has_content "$notes_body" \
    || die "release notes for $tag came out EMPTY — refusing to publish a boilerplate Release"

  prev="$(prev_release_tag "$tag")"
  {
    printf '%s\n' "$notes_body"
    printf '\n'
    if [ -n "$prev" ]; then
      printf '**Full changelog**: https://github.com/randomittin/heimdall/compare/%s...%s\n' "$prev" "$tag"
    fi
    # shellcheck disable=SC2016 # literal Markdown code fence: the backticks go into the notes file, not a command substitution
    printf '\nInstall/upgrade:\n\n```bash\ncurl -fsSL https://raw.githubusercontent.com/randomittin/heimdall/%s/install.sh | bash\n```\n' "$tag"
    # shellcheck disable=SC2016 # literal Markdown backticks around file names, not a command substitution
    printf '\n`install.sh.minisig` is the detached minisign signature of this release'\''s `install.sh`; `bin/heimdall-autoupdate` verifies it against `release/heimdall-signing.pub` before applying.\n'
  } > "$out" || die "could not write release notes to $out"
}

# publish_release <tag> <notes-file> — create the GitHub Release, or UPDATE it if it already
# exists. IDEMPOTENT by design: a re-run after a partial ship must converge, not error out
# ambiguously. Every gh invocation is exit-checked and dies loudly — no `|| true`, no
# `2>/dev/null` swallowing the reason. gh's stderr is captured and REPRINTED on failure so
# the operator sees what GitHub actually said.
publish_release() {
  local tag="$1" notes="$2" out rc

  # NOTE: `if out="$(cmd)"` — not `out="$(cmd)"; rc=$?`. Under this script's `set -e`, a
  # failing command-substitution in a bare assignment aborts the shell BEFORE the next line,
  # so the recovery `die` message would never print (a loud failure turned silent). An if-
  # condition is exempt from set -e and still captures stdout+stderr into $out.
  if gh release view "$tag" >/dev/null 2>&1; then
    warn "Release $tag already exists — updating its notes + title in place (idempotent re-run)"
    if ! out="$(gh release edit "$tag" --notes-file "$notes" --title "$tag" 2>&1)"; then
      rc=$?; printf '%s\n' "$out" >&2
      die "gh release edit $tag failed (exit $rc) — see gh output above"
    fi
    ok "updated GitHub Release $tag"
  else
    if ! out="$(gh release create "$tag" --notes-file "$notes" --title "$tag" 2>&1)"; then
      rc=$?; printf '%s\n' "$out" >&2
      die "gh release create $tag failed (exit $rc) — the tag is pushed; re-run release/ship.sh --release-only after fixing the cause"
    fi
    ok "published GitHub Release $tag — auto-update's releases/latest now advances"
  fi

  # A Release that GitHub did not actually record is a silent no-op. Read it back.
  gh release view "$tag" >/dev/null 2>&1 \
    || die "post-publish readback failed: GitHub does not report a Release at $tag"
}

# ── Release signing (minisign) ───────────────────────────────────────────────
# After a Release is published, sign the artifact clients auto-update from (install.sh) and
# upload the DETACHED signature (install.sh.minisig) as a Release asset. bin/heimdall-autoupdate
# verifies that signature against the in-repo public key (release/heimdall-signing.pub) BEFORE
# it ever runs the downloaded install.sh — so an unsigned/tampered release is refused.
#
# RJ holds the SECRET key OUTSIDE the repo (default: ~/.heimdall/signing/heimdall-signing.key,
# override with HEIMDALL_SIGNING_KEY). If minisign is not installed OR the secret key is absent,
# we WARN and release UNSIGNED — we do NOT hard-block RJ. (Clients that verify will then REFUSE
# that release until it is signed; that is the point.) See SIGNING.md for key generation + rotation.
DEFAULT_SIGNING_KEY="$HOME/.heimdall/signing/heimdall-signing.key"

sign_release_artifact() {  # $1 = tag (vX.Y.Z), [$2 = the file to sign: --release-only passes the tagged commit's install.sh]. Best-effort: WARN + return 0 when it cannot sign.
  local tag="$1"
  local artifact="${2:-${SHIP_ARTIFACT:-${REPO_ROOT:-$PWD}/install.sh}}"
  # Resolve the key at CALL time so `HEIMDALL_SIGNING_KEY=... ship.sh` and the sourced test seam
  # both take effect (a source-time global would freeze the default before the env is set).
  local seckey="${HEIMDALL_SIGNING_KEY:-$DEFAULT_SIGNING_KEY}"

  if [ ! -f "$artifact" ]; then
    warn "signing: artifact not found ($artifact) — releasing $tag UNSIGNED."
    return 0
  fi
  if ! command -v minisign >/dev/null 2>&1; then
    warn "signing: minisign not installed — releasing $tag UNSIGNED. Clients that verify will REFUSE it."
    warn "  install:  brew install minisign   (or see SIGNING.md), then re-sign:"
    warn "  re-sign:  minisign -Sm '$artifact' -x install.sh.minisig && gh release upload $tag install.sh.minisig --clobber"
    return 0
  fi
  if [ ! -f "$seckey" ]; then
    warn "signing: no signing key at $seckey — releasing $tag UNSIGNED (RJ holds the key)."
    warn "  generate once (see SIGNING.md): minisign -G -W -f -s '$seckey' -p '${REPO_ROOT:-.}/release/heimdall-signing.pub'"
    return 0
  fi

  local sigdir sig
  sigdir="$(mktemp -d "${TMPDIR:-/tmp}/heimdall-sign.XXXXXX")" || { warn "signing: mktemp failed — releasing $tag UNSIGNED."; return 0; }
  sig="$sigdir/install.sh.minisig"   # basename becomes the Release asset name
  if ! minisign -S -s "$seckey" -m "$artifact" -x "$sig" \
        -c "heimdall $tag install.sh" \
        -t "heimdall release $tag — signed $(date -u +%Y-%m-%dT%H:%M:%SZ)" >/dev/null 2>&1; then
    warn "signing: minisign -S failed (bad/locked key?) — releasing $tag UNSIGNED."
    rm -rf "$sigdir"; return 0
  fi
  ok "signed install.sh → install.sh.minisig ($tag)"

  # Past THIS point the artifact IS signed, so a failure to attach is NOT a soft condition:
  # the Release would ship with no signature and every verifying client would REFUSE it.
  # We hold the key, we produced the sig — dropping it silently is the failure mode this
  # whole signing model exists to prevent. Loud failure > quiet skip.
  local out rc
  # if-condition capture (set -e safe — see publish_release for why bare `out=$(...)` aborts).
  if ! out="$(gh release upload "$tag" "$sig" --clobber 2>&1)"; then
    rc=$?; printf '%s\n' "$out" >&2
    rm -rf "$sigdir"
    die "gh release upload failed (exit $rc) — $tag is published but UNSIGNED; verifying clients will REFUSE it. Attach it with: minisign -Sm install.sh -x install.sh.minisig && gh release upload $tag install.sh.minisig --clobber"
  fi
  ok "uploaded install.sh.minisig to Release $tag — auto-update can now VERIFY this release"

  # Read the asset back: an upload that reports success but leaves no asset is the silent
  # no-op class this ship is being fixed for.
  gh release view "$tag" --json assets --jq '.assets[].name' 2>/dev/null | grep -Fxq 'install.sh.minisig' \
    || { rm -rf "$sigdir"; die "post-upload readback failed: Release $tag carries no install.sh.minisig asset"; }
  ok "verified install.sh.minisig is attached to $tag"

  rm -rf "$sigdir"
}

# publish_release_manifest <tag> — attach release-manifest.json to the Release, next to
# install.sh.minisig. release/sync-release.sh writes it (tag, install_sha256, install_url,
# minisig_url) into .heimdall/release/ as ignored build output; the site's CI reads it from
# https://github.com/randomittin/heimdall/releases/latest/download/release-manifest.json.
# Same posture as signing: a manifest that is ABSENT only warns with the exact commands (a repo
# that never ran sync-release has nothing to attach), but one that IS present and cannot be
# attached, or that names a different tag, is a loud failure — the site gate would otherwise
# render a stale version, which is the drift this asset exists to remove.
publish_release_manifest() {  # $1 = tag (vX.Y.Z), [$2 = that tag's install.sh as the tagged commit holds it: --release-only passes it, so the manifest is checked against the tag, not the working tree]
  local tag="$1" artifact="${2:-}"
  local manifest="${SHIP_MANIFEST:-${REPO_ROOT:-$PWD}/.heimdall/release/release-manifest.json}"
  if [ ! -f "$manifest" ]; then
    warn "release manifest: $manifest not found — $tag has NO release-manifest.json asset; the site's version-sync gate reads it."
    warn "  generate + attach:  release/sync-release.sh $tag && gh release upload $tag $manifest --clobber"
    return 0
  fi
  [ "$(jq -r '.tag // empty' "$manifest" 2>/dev/null)" = "$tag" ] \
    || die "release manifest $manifest is not for $tag — re-run release/sync-release.sh $tag, then: gh release upload $tag $manifest --clobber"
  if [ -n "$artifact" ]; then
    # The manifest is ignored build output, so it cannot be read from the tagged commit; what it claims about install.sh is checked against the tagged commit's own copy instead.
    local want have
    want="$(sha256_of "$artifact")" || die "release manifest: cannot hash $artifact (neither sha256sum nor shasum is installed)"
    have="$(jq -r '.install_sha256 // empty' "$manifest" 2>/dev/null)"
    [ "$have" = "$want" ] \
      || die "release manifest $manifest describes install.sh sha256 ${have:-<none>}, but $tag holds install.sh sha256 $want — it was not generated for the bytes this tag serves. Regenerate it from the tagged files (release/sync-release.sh $tag), then: gh release upload $tag $manifest --clobber"
  fi
  local out rc
  if ! out="$(gh release upload "$tag" "$manifest" --clobber 2>&1)"; then
    rc=$?; printf '%s\n' "$out" >&2
    die "gh release upload failed (exit $rc) — $tag is published WITHOUT release-manifest.json. Attach it with: gh release upload $tag $manifest --clobber"
  fi
  gh release view "$tag" --json assets --jq '.assets[].name' 2>/dev/null | grep -Fxq 'release-manifest.json' \
    || die "post-upload readback failed: Release $tag carries no release-manifest.json asset"
  ok "attached release-manifest.json to Release $tag"
}

# bump_default_ref — pin install.sh's `local DEFAULT_REF="vX.Y.Z"` to $1 (a vX.Y.Z tag) and
# `git add` it. Idempotent; a no-op (returns 0) if the file or the line is absent so a repo
# layout change never hard-blocks a release. This is what keeps fresh installs off a stale ref.
bump_default_ref() {
  local tag="$1"
  local file="${SHIP_INSTALL_SH:-${REPO_ROOT:-$PWD}/install.sh}"
  printf '%s' "$tag" | grep -Eq '^v[0-9]+\.[0-9]+\.[0-9]+$' || { warn "bump_default_ref: '$tag' is not a vX.Y.Z tag — skipping"; return 0; }
  [ -f "$file" ] || { warn "bump_default_ref: $file not found — skipping"; return 0; }
  grep -Eq 'local DEFAULT_REF="v[0-9]+\.[0-9]+\.[0-9]+"' "$file" || { warn "bump_default_ref: no DEFAULT_REF line in $file — skipping"; return 0; }
  sed -E -i.bak "s/(local DEFAULT_REF=\")v[0-9]+\.[0-9]+\.[0-9]+(\")/\1${tag}\2/" "$file" \
    && rm -f "$file.bak"
  git add "$file" 2>/dev/null || true
  ok "pinned install.sh DEFAULT_REF → $tag"
}

# render_version_surfaces — RENDER (not hand-patch) the manifest-derived version surfaces:
# the repo-root VERSION mirror and README's generated HEIMDALL:VERSION region. Delegates to
# bin/heimdall-render-version, the single renderer, so ship.sh and the drift gate can never
# disagree about what a surface should say. HARD-fails: a release commit carrying a stale
# README/VERSION is precisely the drift test/version-drift.test.sh exists to catch, so
# discovering it at ship time and warning would just push a known-red commit.
render_version_surfaces() {
  local new="$1"
  local renderer="${SHIP_RENDERER:-${REPO_ROOT:-$PWD}/bin/heimdall-render-version}"
  [ -x "$renderer" ] || die "render_version_surfaces: $renderer missing/not executable — cannot render version surfaces for $new"
  "$renderer" || die "render_version_surfaces: rendering failed for $new"
  git add "${REPO_ROOT:-$PWD}/VERSION" "${REPO_ROOT:-$PWD}/README.md" 2>/dev/null || true
  ok "rendered version surfaces (VERSION, README region) → $new"
}

# render_agy_manifest — RENDER the Antigravity plugin manifest (.antigravity-plugin/plugin.json) from
# the plugin manifest via bin/heimdall-render-agy, the single renderer of that file, so the agy
# manifest never ships a stale version. A repo without the file has no agy surface: skipped.
# HARD-fails when the renderer is missing or fails, or the rendered version is not the new one.
render_agy_manifest() {
  local new="$1" root="${REPO_ROOT:-$PWD}" got
  local agy="$root/.antigravity-plugin/plugin.json"
  [ -f "$agy" ] || { warn "render_agy_manifest: $agy absent — no agy manifest to render"; return 0; }
  local renderer="${SHIP_AGY_RENDERER:-$root/bin/heimdall-render-agy}"
  [ -x "$renderer" ] || die "render_agy_manifest: $renderer missing/not executable — cannot render the agy manifest for $new"
  "$renderer" --repo "$root" || die "render_agy_manifest: rendering failed for $new"
  got="$(jq -r '.version // empty' "$agy" 2>/dev/null)" || got=""
  [ "$got" = "$new" ] || die "render_agy_manifest: $agy says '${got:-<none>}' after rendering, expected $new"
  git add "$agy" || die "render_agy_manifest: cannot stage $agy"
  ok "rendered agy manifest → $new"
}

# check_agy_manifest_version — --check guard: .antigravity-plugin/plugin.json must carry the plugin manifest's version.
check_agy_manifest_version() {
  local agy="${REPO_ROOT:-$PWD}/.antigravity-plugin/plugin.json" want got
  [ -f "$agy" ] || return 0
  want="$(read_version)"
  got="$(jq -r '.version // empty' "$agy" 2>/dev/null)" || got=""
  [ "$got" = "$want" ] || die "agy manifest version mismatch: .antigravity-plugin/plugin.json is '${got:-<none>}', $PLUGIN_MANIFEST is $want — run bin/heimdall-render-agy"
  ok "agy manifest version matches ($want)"
}

# sync_release_artifacts — re-point the TAG-derived artifacts at $1 via release/sync-release.sh:
# the npx wrappers (packages/runheimdall AND packages/runhmd: package.json version/tag/url/sha256),
# and the vanity 302 targets (vercel.json, _redirects). That script also ASSERTS each wrapper's baked
# sha256 equals the digest of the install.sh this tag will serve, so `npx runheimdall`, `npx runhmd`
# and runheimdall.dev/install provably resolve to byte-identical bytes.
#
# This call is why the wrapper stopped drifting: sync-release.sh existed but NOTHING invoked
# it, so the wrapper sat at v2.0.5 while the plugin shipped 2.2.6 — `npx runheimdall`
# installed a months-stale Heimdall and no gate was red. HARD-fails for the same reason
# render_version_surfaces does.
sync_release_artifacts() {
  local tag="$1"
  local sync="${SHIP_SYNC_RELEASE:-${REPO_ROOT:-$PWD}/release/sync-release.sh}"
  [ -x "$sync" ] || [ -f "$sync" ] || die "sync_release_artifacts: $sync not found — cannot sync release artifacts for $tag"
  # --no-site-commit: netlify.toml is rewritten in the site checkout but NOT committed or pushed here — at the bump no tag exists yet. release_site_pins commits it with the pins.
  bash "$sync" "$tag" --no-site-commit || die "sync_release_artifacts: release/sync-release.sh $tag failed — artifacts would drift from the tag"
  git add "${REPO_ROOT:-$PWD}/packages/runheimdall/package.json" \
          "${REPO_ROOT:-$PWD}/packages/runheimdall/README.md" \
          "${REPO_ROOT:-$PWD}/packages/runhmd/package.json" \
          "${REPO_ROOT:-$PWD}/vercel.json" \
          "${REPO_ROOT:-$PWD}/_redirects" \
          "${REPO_ROOT:-$PWD}/install.sh" \
          "$PLUGIN_MANIFEST" 2>/dev/null || true
  ok "synced release artifacts (npx wrapper, vanity 302) → $tag"
}

# ── Site pins: heimdall-site carries the release too ─────────────────────────
# runheimdall.dev is served from the SEPARATE heimdall-site repo, whose pages carry hand-typed pins: the version, and the sha256 of the install.sh that
# the install one-liner checks. bin/heimdall-render-version rewrites them in the site checkout and release/sync-release.sh bumps netlify.toml beside
# them, but nothing committed any of it except netlify.toml, so every release left 15 dirty files behind and the pages kept advertising the previous
# release until a human committed them. release_site_pins is the missing half. It runs AFTER the tag is pushed and the Release is published, not at the
# bump, because the bump cannot meet two of its needs: the digest a page pins must be the sha256 of the bytes the TAG serves (checkable only once the
# tag exists), and the site's own checks fetch that tag from GitHub (gates/install-digest.sh) and ask for the latest Release (gates/release-sync.sh),
# so they can only be green now. Every command in it is exit-checked on purpose: the main flow calls it where errexit is ignored.

# site_dir — the heimdall-site checkout, or nothing. The order release/sync-release.sh uses, so both act on ONE checkout: an explicit HEIMDALL_SITE_DIR
# is authoritative and never falls through (a mistyped override must not retarget the production site), else the sibling ../heimdall-site, else the
# known local checkout.
site_dir() {
  local root="${REPO_ROOT:-$PWD}" d=""
  if [ -n "${HEIMDALL_SITE_DIR:-}" ]; then
    d="$HEIMDALL_SITE_DIR"
  elif [ -d "$root/../heimdall-site" ]; then
    d="$root/../heimdall-site"
  elif [ -n "${HOME:-}" ] && [ -d "$HOME/Downloads/heimdall-site" ]; then
    d="$HOME/Downloads/heimdall-site"
  fi
  if [ -n "$d" ] && [ -d "$d" ]; then ( cd "$d" && pwd ); fi
  return 0
}

# site_prereq_problem <site> — why this checkout cannot take the pins: one line on stdout and return 1, or nothing and return 0.
site_prereq_problem() {
  local site="$1" root="${REPO_ROOT:-$PWD}" branch
  local renderer="${SHIP_RENDERER:-$root/bin/heimdall-render-version}"
  local checks="${SHIP_REPO_CHECKS:-$root/bin/heimdall-repo-checks}"
  branch="$(git -C "$site" symbolic-ref -q --short HEAD 2>/dev/null || true)"
  if [ "$branch" != "main" ]; then
    printf '%s is on %s, not on main: the pins are pushed to main, the branch the host deploys' "$site" "${branch:-a detached HEAD}"
    return 1
  fi
  if ! git -C "$site" cat-file -e "HEAD:.heimdall/repo-checks.json" 2>/dev/null; then
    printf '%s declares no checks at HEAD (.heimdall/repo-checks.json), so there is no receipt to record for the push gate' "$site"
    return 1
  fi
  [ -x "$renderer" ] || { printf 'the renderer %s is missing or not executable' "$renderer"; return 1; }
  [ -x "$checks" ] || { printf 'the repo-checks tool %s is missing or not executable' "$checks"; return 1; }
  command -v python3 >/dev/null 2>&1 || { printf 'python3 is not installed (bin/heimdall-repo-checks needs it)'; return 1; }
  return 0
}

# The 64-hex digests a SHA256 pin governs, one per line: every run on a line that carries an inline HEIMDALL:PIN:<kinds> marker with SHA256 among its
# kinds, and every run from a HEIMDALL:PIN:<kinds>:BEGIN marker (SHA256 among the kinds) to HEIMDALL:PIN:END, the marker lines included. A FROZEN pin is
# left alone, as bin/heimdall-render-version leaves it. The kinds class is [A-Z0-9,] because SHA256 carries digits, and the 64-hex pattern is built by
# repetition because an awk that ignores {64} would match nothing — and a check that matches nothing is a false green. It reads the pins the way the
# renderer WRITES them, but it is its own parser: a gate that asked the renderer what it pinned would agree with a renderer that pinned the wrong thing.
# shellcheck disable=SC2016 # awk source text: $0 is awk's own field, so the single quotes are deliberate
SITE_DIGEST_AWK='
BEGIN { hex = ""; for (i = 0; i < 64; i++) hex = hex "[0-9a-fA-F]" }
{
  gov = ""
  if (match($0, /HEIMDALL:PIN:[A-Z0-9,]+:BEGIN/)) { gov = substr($0, RSTART, RLENGTH); region = gov }
  else if ($0 ~ /HEIMDALL:PIN:END/) { region = "" }
  else if (match($0, /HEIMDALL:PIN:[A-Z0-9,]+/)) { gov = substr($0, RSTART, RLENGTH) }
  else { gov = region }
  if (gov !~ /SHA256/ || gov ~ /FROZEN/) next
  rest = $0
  while (match(rest, hex)) { print substr(rest, RSTART, RLENGTH); rest = substr(rest, RSTART + RLENGTH) }
}'

site_pinned_digests() { awk "$SITE_DIGEST_AWK" "$1"; }   # <file> — the digests its SHA256 pins carry

# site_pin_only_change <site> <path> — 0 iff the work-tree copy of <path> differs from HEAD in nothing but version numbers and sha256 digests (line
# breaks aside): the blanking release_commit_pins_only applies to the release commit. A pin commit goes to production on push, so it must not carry
# the site owner's other uncommitted edits to the same page along with it.
site_pin_only_change() {
  git -C "$1" cat-file -e "HEAD:$2" 2>/dev/null || return 1
  cmp -s <(git -C "$1" show "HEAD:$2" 2>/dev/null | sed -E "$RELEASE_PIN_BLANK" | tr -d '\n') \
         <(sed -E "$RELEASE_PIN_BLANK" "$1/$2" 2>/dev/null | tr -d '\n')
}

# bounded_run <seconds> <command...> — run the command; once <seconds> have passed, stop it and everything it started and return 124 (timeout(1)'s
# status), else return its own status. A stock Mac has no timeout(1), and a perl alarm reaches one process only (the postmortem in
# bin/heimdall-statusline), so this is python3, which the site pin step already requires. TERM first (git removes its own lock files and temp packs on
# it), KILL two seconds later. The command gets its own session and no stdin: it can never sit waiting on a prompt.
# shellcheck disable=SC2016 # python source text: the single quotes are deliberate
BOUNDED_RUN_PY='
import os, signal, subprocess, sys
child = subprocess.Popen(sys.argv[2:], stdin=subprocess.DEVNULL, start_new_session=True)
try:
    code = child.wait(timeout=int(sys.argv[1]))
except BaseException as stop:
    os.killpg(child.pid, signal.SIGTERM)
    try:
        child.wait(timeout=2)
    except subprocess.TimeoutExpired:
        os.killpg(child.pid, signal.SIGKILL)
        child.wait()
    code = 124 if isinstance(stop, subprocess.TimeoutExpired) else 130
sys.exit(code)'

bounded_run() { python3 -I -c "$BOUNDED_RUN_PY" "$@"; }

# site_fetch_origin <site> — bring origin/main of <site> up to date, so that what is counted as unpushed is what origin lacks NOW, not at the last fetch.
# Bounded by SHIP_SITE_FETCH_TIMEOUT whole seconds (default 60): a hung remote must end this step, not wedge the ship. It dies, the site untouched, when
# origin cannot be fetched at all: without origin/main there is no telling what a push would send.
site_fetch_origin() {
  local site="$1" secs="${SHIP_SITE_FETCH_TIMEOUT:-60}" rc=0
  [[ "$secs" =~ ^[1-9][0-9]*$ ]] || die "site pins: SHIP_SITE_FETCH_TIMEOUT='$secs' is not a whole number of seconds"
  bounded_run "$secs" git -C "$site" fetch --quiet --no-tags origin "+refs/heads/main:refs/remotes/origin/main" || rc=$?
  if [ "$rc" -eq 124 ]; then
    die "site pins: fetching origin of $site did not finish within ${secs}s — nothing was changed in $site. Fix the connection (or raise SHIP_SITE_FETCH_TIMEOUT), then re-run: release/ship.sh --release-only"
  elif [ "$rc" -ne 0 ]; then
    die "site pins: cannot fetch origin of $site (above) — nothing was changed in $site. Fix the cause, then re-run: release/ship.sh --release-only"
  fi
}

# site_foreign_commits <site> <pin subject> — the commits main of <site> holds that origin/main lacks and that are not a pin commit (one whose subject is
# exactly <pin subject>): "<short sha> <subject>" lines, newest first, or nothing. Run it after site_fetch_origin: origin/main is only as current as that.
site_foreign_commits() {
  local out line
  out="$(git -C "$1" log --format='%h %s' "origin/main..HEAD")" || return 1
  while IFS= read -r line; do
    if [ -n "$line" ] && [ "${line#* }" != "$2" ]; then printf '%s\n' "$line"; fi
  done <<<"$out"
}

# release_site_pins <tag> — the Release of <tag> is live: pin heimdall-site to it. In order, refusing (die) at the first thing that is wrong:
#   1. the site must be on main and able to record a check receipt; no checkout at all is a WARN (a missing site never blocks a plugin ship);
#   2. origin is fetched (bounded), and main must hold no commit origin lacks that is not a pin commit of this release: the push sends every one of
#      them and the host deploys main, so the site owner's unpushed work would go live with the pins. Nothing in the site is touched when it REFUSES;
#   3. the digest every page must pin is read from the TAG (`git show <tag>:install.sh`), never the working tree, whose install.sh may have moved on;
#   4. bin/heimdall-render-version re-renders every version pin and sha256 in the site; every tracked file that carries a pin is then checked: each
#      digest it pins must BE that digest, and some file must pin one at all — otherwise nothing is committed;
#   5. only the tracked pin-bearing files and netlify.toml that differ from HEAD are staged, and each may differ in nothing but versions and digests;
#      they are committed together; an untracked file (package-lock.json) is never touched;
#   6. when HEAD is ahead of origin/main (this commit, or an earlier run whose push failed): bin/heimdall-repo-checks run, whose receipt the push
#      gate demands, and only then git push. Red checks leave the commit local, unpushed.
release_site_pins() {
  local tag="$1" root="${REPO_ROOT:-$PWD}" site problem tmp want out rel line first ahead n_digest=0
  local renderer="${SHIP_RENDERER:-$root/bin/heimdall-render-version}"
  local checks="${SHIP_REPO_CHECKS:-$root/bin/heimdall-repo-checks}"
  local pin_subject="chore: pin site to $tag (version pins, install.sh sha256, /install redirect)"
  local -a cands=() paths=() changed=()
  step "Site pins ($tag) — pin heimdall-site, commit it with netlify.toml, run its checks, push"
  printf '%s' "$tag" | grep -Eq '^v[0-9]+\.[0-9]+\.[0-9]+$' || die "site pins: '$tag' is not a vX.Y.Z tag"

  site="$(site_dir)"
  if [ -z "$site" ]; then
    warn "no heimdall-site checkout (set HEIMDALL_SITE_DIR, or place it at ../heimdall-site): the site was NOT pinned to $tag and still serves the previous release."
    warn "  once the checkout is there, re-run (idempotent):  release/ship.sh --release-only"
    return 0
  fi
  if ! git -C "$site" rev-parse --git-dir >/dev/null 2>&1; then
    warn "$site is not a git repository: the site was NOT pinned to $tag (nothing to commit or push)."
    return 0
  fi
  problem="$(site_prereq_problem "$site")" || die "site pins: $problem"

  # The push below sends EVERY commit main holds that origin lacks, and the host deploys main: a commit of the site owner's own, unpushed (work not meant for
  # production yet), would go live with the pins. So, before anything in the site is touched, fetch origin (what is counted is what origin lacks NOW) and refuse
  # while main holds a commit origin lacks that is not a pin commit of this release. A pin commit an earlier run left local (red checks, a failed push) is the
  # release's own, and the re-run sends it.
  site_fetch_origin "$site"
  out="$(site_foreign_commits "$site" "$pin_subject")" || die "site pins: cannot list the commits of $site that origin/main lacks"
  if [ -n "$out" ]; then
    warn "$site holds commits that origin/main lacks and that are not the pin commit of $tag:"
    printf '%s\n' "$out" | sed 's/^/      /'
    die "site pins: refusing — pushing main would send the commit(s) above to production along with the pins. Nothing was changed in $site: push them yourself (or move them off main), then re-run: release/ship.sh --release-only"
  fi

  # What the tag serves: the digest every page must pin.
  git -C "$root" cat-file -e "refs/tags/$tag:install.sh" 2>/dev/null \
    || die "site pins: $tag holds no install.sh, so there is no digest for the site to pin"
  tmp="$(mktemp "${TMPDIR:-/tmp}/heimdall-site-pin.XXXXXX")" || die "site pins: mktemp failed"
  git -C "$root" show "refs/tags/$tag:install.sh" > "$tmp" || { rm -f "$tmp"; die "site pins: cannot read install.sh of $tag"; }
  want="$(sha256_of "$tmp")" || { rm -f "$tmp"; die "site pins: cannot hash install.sh (neither sha256sum nor shasum is installed)"; }
  rm -f "$tmp"
  [[ "$want" =~ ^[0-9a-f]{64}$ ]] || die "site pins: '$want' is not a sha256 digest"

  # The renderer pins plugin.json's version; the digest above is the tag's. They must be one release.
  out="$("$renderer" --print)" || die "site pins: '$renderer --print' failed"
  [ "$out" = "${tag#v}" ] \
    || die "site pins: the renderer pins plugin.json's version ($out) but this release is $tag, so the version and the digest would describe different releases"

  out="$(HEIMDALL_SITE_DIR="$site" "$renderer" 2>&1)" || { printf '%s\n' "$out" >&2; die "site pins: rendering the pins failed — nothing was committed"; }
  printf '%s\n' "$out" | sed 's/^/  /'
  out="$(HEIMDALL_SITE_DIR="$site" "$renderer" --list-pins)" || die "site pins: cannot list the pin-bearing files"
  while IFS= read -r line; do
    case "$line" in
      "$site"/*)
        rel="${line#"$site"/}"
        if git -C "$site" ls-files --error-unmatch -- "$rel" >/dev/null 2>&1; then cands+=("$rel"); fi ;;
    esac
  done <<<"$out"
  [ "${#cands[@]}" -gt 0 ] || die "site pins: no tracked file of $site carries a HEIMDALL:PIN marker, so the renderer pinned nothing"

  for rel in "${cands[@]}"; do
    out="$(site_pinned_digests "$site/$rel")" || die "site pins: cannot read $rel"
    if [ -n "$out" ]; then
      line="$(printf '%s\n' "$out" | grep -vxF "$want" || true)"
      if [ -n "$line" ]; then
        first="${line%%$'\n'*}"
        die "site pins: $rel pins install.sh sha256 $first, but $tag holds $want — refusing to commit or push a digest that does not describe the tag's install.sh (the install one-liner would abort at shasum -c)"
      fi
      n_digest=$((n_digest + 1))
    elif grep -Eq 'HEIMDALL:PIN:[A-Z0-9,]*SHA256' "$site/$rel"; then
      die "site pins: $rel carries a SHA256 pin marker but pins no digest under it"
    fi
  done
  [ "$n_digest" -gt 0 ] || die "site pins: no tracked site file pins an install.sh digest, so none could be verified against $tag"

  paths=(netlify.toml "${cands[@]}")
  out="$(git -C "$site" -c core.quotepath=off diff --name-only HEAD -- "${paths[@]}")" || die "site pins: git diff failed in $site"
  while IFS= read -r line; do
    if [ -n "$line" ]; then changed+=("$line"); fi
  done <<<"$out"
  if [ "${#changed[@]}" -eq 0 ]; then
    ok "heimdall-site already pins $tag: nothing to commit"
  else
    for rel in "${changed[@]}"; do
      site_pin_only_change "$site" "$rel" \
        || die "site pins: $rel differs from HEAD in more than version numbers and sha256 digests — refusing to commit edits that are not the release's own; commit or stash them in $site, then re-run: release/ship.sh --release-only"
    done
    git -C "$site" add -- "${changed[@]}" || die "site pins: git add failed in $site"
    git -C "$site" commit -q -m "$pin_subject" \
        -m "Co-Authored-By: runhmd <318965969+runhmd@users.noreply.github.com>" -- "${changed[@]}" \
      || die "site pins: git commit failed in $site"
    ok "committed ${#changed[@]} site file(s) pinned to $tag, netlify.toml with the pages ($(git -C "$site" rev-parse --short HEAD))"
  fi

  # origin/main was fetched above, and everything it lacks is now a pin commit of this release: the whole of what the push sends.
  ahead="$(git -C "$site" rev-list --count "origin/main..HEAD")" || die "site pins: cannot compare HEAD with origin/main in $site"
  if [ "$ahead" -eq 0 ]; then
    ok "heimdall-site: origin/main already has HEAD — nothing to push"
    return 0
  fi
  "$checks" run --repo "$site" \
    || die "site pins: heimdall-site's own checks did not pass (above) — NOT pushing. The pin commit is local in $site; fix the cause, then re-run: release/ship.sh --release-only"
  ok "heimdall-site's own checks are green: the push gate has its receipt"
  git -C "$site" push origin main \
    || die "site pins: pushing heimdall-site main failed (above) — the pin commit is local in $site; re-run: release/ship.sh --release-only"
  ok "pushed heimdall-site main: the host deploys the $tag pins"
  return 0
}

# ── npm publication (the npx wrapper) ────────────────────────────────────────
# ROOT CAUSE (the npm-drift defect): `npm view runheimdall version` said 2.0.5 while the repo
# shipped 2.2.6 — twenty patch releases of drift — because `npm publish` lived OUTSIDE this
# script as a human step, and a human step that is not on the critical path is a step that gets
# forgotten. That is the SAME disease that stranded v2.2.3/v2.0.17/v2.0.13 as orphaned
# Releases: the version bump was committed in one place and the artifact published (or, in
# practice, not) somewhere else. It gets the SAME cure as publish_release:
#   * prove the prerequisites BEFORE any mutation      (preflight_npm_prereqs)
#   * publish inside the ship stage, never beside it   (publish_npm, called from the flow)
#   * exit-check every call, reprint the registry's own words, never `|| true`
#   * be idempotent so a re-run converges               (already-published -> loud skip)
#   * give the operator a recovery flag for drift that already exists   (--npm-only)

# The published packages, one repo-relative dir per line. SHIP_NPM_DIR (the test seam) collapses
# the set to ONE fixture dir, so the single-package unit cases keep working unchanged.
npm_pkg_rels() {
  if [ -n "${SHIP_NPM_DIR:-}" ]; then
    printf '%s\n' "${NPM_PKG_DIRS%% *}"
  else
    # shellcheck disable=SC2086 # NPM_PKG_DIRS is a space-separated list: word splitting is the point
    printf '%s\n' $NPM_PKG_DIRS
  fi
}

# npm_pkg_dir [rel] — absolute dir of one wrapper (default: the first, runheimdall). Under NPM_EXPORT_ROOT when --npm-only has exported the tagged commit's files, this working tree otherwise.
npm_pkg_dir() { printf '%s' "${SHIP_NPM_DIR:-${NPM_EXPORT_ROOT:-${REPO_ROOT:-$PWD}}/${1:-${NPM_PKG_DIRS%% *}}}"; }

npm_pkg_field() {  # $1=field [$2=rel] — read a top-level string field out of that wrapper's package.json
  local field="$1" file v
  file="$(npm_pkg_dir "${2:-}")/package.json"
  [ -f "$file" ] || die "npm: $file not found — cannot resolve .$field"
  v="$(jq -r --arg f "$field" '.[$f] // empty' "$file" 2>/dev/null)" \
    || die "npm: could not parse $file (invalid JSON?)"
  [ -n "$v" ] || die "npm: $file has no .$field"
  printf '%s' "$v"
}

# npm_version_published <pkg> <version> — 0 when that EXACT version is already on the registry.
# `npm view pkg@ver version` prints the version on a hit and exits non-zero (E404) on a miss:
# the registry's own answer to "is this published?". --prefer-online defeats npm's local
# metadata cache, which would otherwise let a stale cache claim a live version is missing.
npm_version_published() {
  local pkg="$1" version="$2" out
  out="$(npm view --prefer-online "${pkg}@${version}" version 2>/dev/null)" || return 1
  [ "$out" = "$version" ]
}

# preflight_npm_prereqs — prove we CAN publish to npm BEFORE the bump mutates a single file.
# Mirrors preflight_release_prereqs, and for the identical reason: a bump we cannot follow
# through with is what strands a version. Every failure here is a HARD, non-zero die. There is
# deliberately NO warn-and-continue branch — a warn-and-exit-0 is exactly what let ship.sh
# print "✓ Shipped & verified" having published nothing. npm's stderr is REPRINTED, never
# swallowed by 2>/dev/null, so the operator sees what the registry actually said.
preflight_npm_prereqs() {
  local rel dir pkg who out rc
  command -v npm >/dev/null 2>&1 \
    || die "npm not found — the npx wrappers cannot be published. Install Node/npm, or re-run with --no-npm to ship without publishing to npm."
  command -v jq >/dev/null 2>&1 \
    || die "jq not found — cannot read the wrappers' package.json files ($NPM_PKG_DIRS). Install it (brew install jq), or re-run with --no-npm."
  for rel in $(npm_pkg_rels); do
    dir="$(npm_pkg_dir "$rel")"
    [ -f "$dir/package.json" ] || die "npm: $dir/package.json not found — there is nothing to publish."
  done

  # if-condition capture (set -e safe — see publish_release for why bare `out=$(...)` aborts).
  if ! who="$(npm whoami 2>&1)"; then
    rc=$?; printf '%s\n' "$who" >&2
    die "npm is not authenticated (npm whoami exit $rc) — the wrappers cannot be published. Run 'npm login', or re-run with --no-npm to ship without publishing to npm."
  fi
  ok "npm prereqs: authenticated as $who"

  # Publish RIGHTS on EACH package. Only checkable when the package already exists — a package
  # that is not on the registry yet is a first publish, which any authenticated user may do.
  for rel in $(npm_pkg_rels); do
    pkg="$(npm_pkg_field name "$rel")"
    if npm view --prefer-online "$pkg" version >/dev/null 2>&1; then
      if ! out="$(npm owner ls "$pkg" 2>&1)"; then
        rc=$?; printf '%s\n' "$out" >&2
        die "npm: could not read the owners of '$pkg' (npm owner ls exit $rc) — publish rights cannot be proven. See npm's output above."
      fi
      if ! printf '%s\n' "$out" | grep -Fq "$who"; then
        printf '%s\n' "$out" >&2
        die "npm: '$who' is NOT an owner of '$pkg' — the publish would be REJECTED *after* the version bump commit was already made. Owners are listed above. Get publish rights, or re-run with --no-npm."
      fi
      ok "npm prereqs: '$who' has publish rights on '$pkg'"
    else
      warn "npm: '$pkg' is not on the registry yet — this would be its FIRST publish"
    fi
    npm_default_command_notice "$rel"
  done
}

# npm_positioning_notice — SURFACE an UNDECIDED §3 positioning, stay SILENT once it is decided.
# package.json's .description and .keywords are what npmjs.com renders as the package's page
# subtitle and search result, and npm versions are IMMUTABLE — publishing pre-launch placeholder
# words means burning a whole version number later to fix them. So while §3 is undecided we warn
# loudly at the npm stage. §3 is DECIDED once .description carries the canonical launch tagline
# "Nothing ships unproven." (candidate A — 12-term keyword list, committed 0185059). The tagline
# in the SHIPPED words is the robust signal: it is exactly what a real ship publishes, so it can
# never drift out of sync with a separate marker file. Decided → silent (no more crying wolf on
# every ship); undecided → still loud. Decision history: .planning/A3-PENDING-POSITIONING.md.
NPM_POSITIONING_TAGLINE="Nothing ships unproven."
npm_positioning_notice() {  # [$1=rel]
  local rel="${1:-${NPM_PKG_DIRS%% *}}" dir desc
  dir="$(npm_pkg_dir "$rel")"
  desc="$(jq -r '.description // empty' "$dir/package.json" 2>/dev/null || true)"
  case "$desc" in
    *"$NPM_POSITIONING_TAGLINE"*) return 0 ;;   # §3 decided — publish the right words, say nothing
  esac
  warn "npm positioning is PENDING RJ's canonical §3 decision:"
  warn "  .description / .keywords in $rel/package.json are still pre-launch text."
  warn "  npm versions are IMMUTABLE — publishing now means publishing AGAIN to fix the words."
  warn "  Decide first (candidates A/B/C): .planning/A3-PENDING-POSITIONING.md"
}

# npm_default_command_notice [rel] — SURFACE a wrapper whose default hmd command this tree does not
# dispatch; stay SILENT otherwise (same contract as npm_positioning_notice). runhmd routes a bare
# path to `hmd attack <path>`: a release whose bin/heimdall has no `attack` subcommand treats that
# as a free-text task prompt and starts an agent session — and an npm version is immutable. A
# WARN, not a die: shipping the rest of a release before `hmd attack` lands is the operator's
# call, but it has to be a SEEN call. SHIP_HMD_BIN points the check at a fixture (test seam). Under --npm-only the bin/heimdall it reads is the tagged commit's own copy (NPM_EXPORT_ROOT).
npm_default_command_notice() {
  local rel="${1:-${NPM_PKG_DIRS%% *}}" dflt name hmd_bin
  dflt="$(jq -r '.heimdall.defaultCommand // empty' "$(npm_pkg_dir "$rel")/package.json" 2>/dev/null || true)"
  [ -n "$dflt" ] || return 0
  hmd_bin="${SHIP_HMD_BIN:-${NPM_EXPORT_ROOT:-${REPO_ROOT:-$PWD}}/bin/heimdall}"
  if [ -f "$hmd_bin" ] && grep -Eq "^  ([a-z0-9-]+\|)*${dflt}(\|[a-z0-9-]+)*\)[[:space:]]*(#.*)?\$" "$hmd_bin"; then
    return 0
  fi
  name="$(npm_pkg_field name "$rel")"
  warn "$name routes a bare path to \`hmd $dflt\`, but bin/heimdall in this tree dispatches no '$dflt' subcommand:"
  warn "  a release without it treats \`hmd $dflt <path>\` as a free-text task prompt and starts an agent session — and an npm version is IMMUTABLE."
  warn "  Land \`hmd $dflt\` before publishing $name (--no-npm skips BOTH wrappers)."
}

# assert_npm_versions <version> — EVERY wrapper must already carry <version>. Checked for ALL of
# them before ANY is published: discovering the second one stale after the first is on an immutable
# registry is exactly the half-shipped state this exists to prevent.
assert_npm_versions() {
  local version="$1" rel have
  for rel in $(npm_pkg_rels); do
    have="$(npm_pkg_field version "$rel")"
    [ "$have" = "$version" ] \
      || die "npm: $rel/package.json is at $have but this ship is publishing $version — release/sync-release.sh did not re-point the wrapper. Refusing to publish a mismatched version."
  done
}

# publish_npm_all <version> — publish every wrapper at <version>, runheimdall first.
publish_npm_all() {
  local version="$1" rel pkg
  assert_npm_versions "$version"
  for rel in $(npm_pkg_rels); do
    pkg="$(npm_pkg_field name "$rel")"
    step "npm publish (${pkg}@${version})"
    publish_npm "$version" "$rel"
    printf '\n%s%s✓ Published %s@%s%s — https://www.npmjs.com/package/%s\n' "$G" "$B" "$pkg" "$version" "$R" "$pkg"
  done
}

# publish_npm <version> [rel] — publish ONE npx wrapper at <version> to the registry.
# IDEMPOTENT by design, exactly like publish_release: a re-run after a partial ship must
# converge, not error out ambiguously. We ask the registry FIRST rather than letting a
# duplicate publish fail, because npm's own duplicate error (E403 "cannot publish over
# previously published version") is indistinguishable at a glance from a real permissions
# failure — so we say plainly which case this is.
publish_npm() {
  local version="$1" rel="${2:-${NPM_PKG_DIRS%% *}}" dir pkg pkg_version rc tries
  dir="$(npm_pkg_dir "$rel")"
  pkg="$(npm_pkg_field name "$rel")"

  # The manifest is the SOLE source of version truth; the wrapper's package.json is a rendered
  # surface that release/sync-release.sh re-points from it. If they disagree, the sync did not
  # run and publishing would put a mislabelled tarball on an immutable registry.
  pkg_version="$(npm_pkg_field version "$rel")"
  [ "$pkg_version" = "$version" ] \
    || die "npm: $rel/package.json is at $pkg_version but this ship is publishing $version — release/sync-release.sh did not re-point the wrapper. Refusing to publish a mismatched version."

  if npm_version_published "$pkg" "$version"; then
    warn "npm: ${pkg}@${version} is ALREADY published — skipping the publish (idempotent re-run)"
    ok "npm: ${pkg}@${version} is live on the registry"
    return 0
  fi

  npm_positioning_notice "$rel"

  # PUBLISH ON THE REAL TTY — deliberately NOT wrapped in $(...) capture (nor piped/tee'd).
  # WHY: RJ's npm 2FA is a passkey/WebAuthn (Apple Keychain). It produces NO typed TOTP code,
  # so npm's ONLY viable second factor here is its browser/web flow: npm prints
  # "Authenticate your account at: https://www.npmjs.com/auth/cli/<uuid>" and opens the browser
  # for the passkey. That interactive web auth runs ONLY when npm's stdout is a real TTY. The
  # moment `npm publish` is captured in a command-substitution (or piped through `tee`), npm
  # sees a non-TTY stdout, abandons web auth, and falls back to DEMANDING a typed `--otp` —
  # which for a passkey can never be satisfied → `npm error code EOTP`, a hard dead-end. The
  # broken scripted path did exactly this: `out="$(cd "$dir" && npm publish … 2>&1)"`. The
  # working manual path was a bare `npm publish --access public` on the terminal. So the publish
  # now INHERITS ship.sh's stdio (the operator's terminal) and we capture only its exit code;
  # npm's own output streams straight to the terminal, so the operator sees the auth URL live
  # and, on failure, the reason. `--auth-type=web` pins the browser flow explicitly instead of
  # trusting npm's version default. CI/automation publishes with an npm AUTOMATION TOKEN, which
  # bypasses 2FA entirely (no prompt, no TTY needed), so this identical line is correct headless.
  rc=0
  ( cd "$dir" && npm publish --access public --auth-type=web ) || rc=$?
  if [ "$rc" -ne 0 ]; then
    die "npm publish failed (exit $rc) for ${pkg}@${version} — see npm's output above. The version bump is already committed and the Release is published; recover with:  release/ship.sh --npm-only"
  fi
  ok "published ${pkg}@${version} to npm — 'npx ${pkg}' now resolves to $version"

  # Post-publish readback — CONFIRM the write is visible on a read replica. This is NOT the
  # gate that catches a failed publish: a real publish failure already died above (npm publish
  # returned non-zero). By the time we reach here npm printed `+ ${pkg}@${version}`, so the
  # publish SUCCEEDED. npm's registry read replicas lag a write by 30s–several minutes, so a
  # miss here is PROPAGATION LAG, not a lost publish. Therefore we poll patiently and, on
  # timeout, WARN and exit SUCCESS — a slow read replica must never report a succeeded ship as
  # failed (the false-negative that failed the real v2.3.1 ship: `+ runheimdall@2.3.1` printed,
  # yet 5 fast attempts × 2s could not outrun the replica lag and the ship was declared dead).
  # Defaults (~13 tries × 14s ≈ 3 min total budget) are overridable for tests via env.
  local rb_max="${SHIP_READBACK_MAX_TRIES:-13}" rb_delay="${SHIP_READBACK_DELAY:-14}"
  tries=0
  until npm_version_published "$pkg" "$version"; do
    tries=$((tries+1))
    if [ "$tries" -ge "$rb_max" ]; then
      warn "npm post-publish readback still lagging after $tries attempts — this read replica has not yet propagated ${pkg}@${version}."
      warn "  This is NOT a failed publish: npm printed '+ ${pkg}@${version}' above, so the publish SUCCEEDED. npm read replicas lag a write by 30s–a few minutes."
      warn "  Verify propagation shortly with:  npm view ${pkg} version   (expect ${version})"
      return 0
    fi
    sleep "$rb_delay"
  done
  ok "verified ${pkg}@${version} is live on the registry"
}

# Test/introspection seam: `SHIP_SOURCE_ONLY=1 . release/ship.sh` defines the functions above
# (read_version, sign_release_artifact, publish_npm, …) WITHOUT running the release flow.
# Executed normally the variable is unset and we fall through to the real pipeline below.
if [ "${SHIP_SOURCE_ONLY:-0}" = "1" ]; then
  # shellcheck disable=SC2317 # return only works when sourced; exit 0 is the fallback when executed directly
  return 0 2>/dev/null || exit 0
fi

# ── Args (multi-flag: parse every argument, not just $1) ─────────────────────
CHECK_ONLY=0; BUMP_KIND="patch"; EXPLICIT_VERSION=""; DO_BUMP=1; PRINT_NEXT=0
DRY_RUN=0; RELEASE_ONLY=0; NPM_ONLY=0; DO_NPM=1
# this invocation, as typed: a refusal that is only about the python3 on PATH prints it back ready to run
RERUN_CMD="./release/ship.sh"; for _a in "$@"; do RERUN_CMD="$RERUN_CMD $(printf '%q' "$_a")"; done
while [ "$#" -gt 0 ]; do
  case "$1" in
    --check|--check-only) CHECK_ONLY=1 ;;
    --minor) BUMP_KIND="minor" ;;
    --major) BUMP_KIND="major" ;;
    --no-bump) DO_BUMP=0 ;;
    --print-next) PRINT_NEXT=1 ;;
    --dry-run) DRY_RUN=1 ;;
    --release-only) RELEASE_ONLY=1; DO_BUMP=0 ;;
    --npm-only) NPM_ONLY=1; DO_BUMP=0 ;;
    --no-npm) DO_NPM=0 ;;
    --version) BUMP_KIND="explicit"; EXPLICIT_VERSION="${2:-}"; shift
               printf '%s' "$EXPLICIT_VERSION" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$' \
                 || die "--version needs X.Y.Z (got '${EXPLICIT_VERSION:-}')" ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown arg: $1  (try -h)" ;;
  esac
  shift
done

# --print-next: compute + print, mutate NOTHING.
if [ "$PRINT_NEXT" -eq 1 ]; then
  _root="$(git rev-parse --show-toplevel 2>/dev/null)" || die "not in a git repo"
  cd "$_root"; compute_next "$(read_version)" "$BUMP_KIND" "$EXPLICIT_VERSION"; echo; exit 0
fi

# ── Preflight ────────────────────────────────────────────────────────────────
command -v git      >/dev/null 2>&1 || die "git not found"
command -v gitleaks >/dev/null 2>&1 || die "gitleaks not found — install it first"

REPO_ROOT="$(git rev-parse --show-toplevel 2>/dev/null)" || die "not inside a git repository"
cd "$REPO_ROOT"

# Self-heal a STALE .git/index.lock left by an INTERRUPTED prior run (the recurring
# "Unable to create '.git/index.lock': File exists" at ship time — an aborted release or a
# racing autocommit that died mid-write). heimdall-git-guard clears ONLY an ownerless lock
# (waits out any LIVE git op, never removes a lock a running op holds). Best-effort.
[ -x "$REPO_ROOT/bin/heimdall-git-guard" ] && "$REPO_ROOT/bin/heimdall-git-guard" "$REPO_ROOT" || true

CUR_BRANCH="$(git rev-parse --abbrev-ref HEAD 2>/dev/null || echo '?')"
if [ "$CUR_BRANCH" != "$BRANCH" ]; then
  warn "on branch '$CUR_BRANCH', not '$BRANCH' — will operate on '$CUR_BRANCH'"
  BRANCH="$CUR_BRANCH"
fi

REMOTE_URL="$(git remote get-url origin 2>/dev/null)" || die "no 'origin' remote configured"
printf '%srepo:   %s%s\n' "$D" "$REPO_ROOT" "$R"
printf '%sbranch: %s%s\n' "$D" "$BRANCH" "$R"
printf '%sorigin: %s%s\n' "$D" "$REMOTE_URL" "$R"

# Refresh the remote ref so the pending-commit preview is accurate (non-fatal).
git fetch origin "$BRANCH" --quiet 2>/dev/null || true

# ── Release preflight — check the RELEASE prerequisites BEFORE mutating anything ──
# ROOT CAUSE (the orphaned-version defect): the version bump was committed in step 0, but the
# tag + Release only happened at the very end, AFTER the push and the three R9 gates. Any
# failure in between left the bump commit in history with NO tag and NO Release — and the next
# ship read the bumped manifest, computed the NEXT version, and skipped the orphan FOREVER.
# That is exactly how v2.2.3 (f6c5f10), v2.0.17 and v2.0.13 became versions that exist in
# plugin.json history and are installable, but have no tag and no GitHub Release.
# Separately, the release step was gated behind `if command -v gh && gh auth status`, whose
# else-branch merely WARNed — so a gh-absent/unauthenticated run printed the green
# "✓ Shipped & verified" banner and EXITED 0 having published nothing.
#
# Both are fixed the same way: the things a release REQUIRES are proven up front, and a
# release-capable run that cannot release is a HARD failure, never a warn-and-exit-0.
preflight_release_prereqs() {
  command -v gh >/dev/null 2>&1 \
    || die "gh CLI not found — a release cannot be published. Install it (brew install gh) or re-run with --no-bump to ship without a release."
  gh auth status >/dev/null 2>&1 \
    || die "gh is not authenticated — a release cannot be published. Run 'gh auth login', or re-run with --no-bump to ship without a release."
  [ -x "$REPO_ROOT/bin/generate-changelog" ] \
    || die "bin/generate-changelog missing/not executable — release notes cannot be derived."
  ok "release prereqs: gh present + authenticated, notes generator present"
}

# full_receipt_shape <receipt> <repo top> -- 0 when the file is, on its face, a green, clean FULL sweep of THIS repo: parseable, not an aborted run, exit_code 0, tree_clean, kind full, and `repo` the toplevel
# of the repo being released. Anything else prints the refusal on one line and returns 1. What every receipt a release can rest on must be, the anchor and an archived one alike.
full_receipt_shape() {
  local fr="$1" canon="$2"
  if [ ! -f "$fr" ] || ! jq -e . "$fr" >/dev/null 2>&1; then
    printf 'a release requires a green FULL sweep receipt at HEAD, and there is none (%s). Run: bash test/run-all.sh  — an incremental --since-green receipt is not enough for a release.' "$fr"
    return 1
  fi
  if ! jq -e '(.kind // "full") != "aborted"' "$fr" >/dev/null 2>&1; then
    printf 'a release requires a green FULL sweep receipt at HEAD, but %s is from an ABORTED run (test/run-all.sh --fail-fast stopped it before every suite ran) and proves nothing. Run: bash test/run-all.sh, without --fail-fast' "$fr"
    return 1
  fi
  if ! jq -e '.exit_code == 0 and .tree_clean == true and ((.kind // "full") == "full")' "$fr" >/dev/null 2>&1; then
    printf 'a release requires a green FULL sweep receipt at HEAD, but %s is not a green, clean full sweep. Run: bash test/run-all.sh' "$fr"
    return 1
  fi
  if [ "$(jq -r '.repo // empty' "$fr")" != "$canon" ]; then
    printf 'a release requires a green FULL sweep receipt at HEAD, but %s was recorded for a different repo. Run: bash test/run-all.sh' "$fr"
    return 1
  fi
}

# full_receipt_verified <receipt> <version> -- 0 when a receipt that carries a suite-cache block (test/run-all.sh served some suites from its per-suite cache) verifies: bin/heimdall-suite-closure re-derives it at the
# commit it graded (every closure hash, the salt, the age of every entry, the audit sample, a green entry per suite), and an x.y.0 release (a minor or a major version) needs a COLD receipt, every suite run in that
# sweep. The flag in the receipt is never taken on its word. A receipt without a cache block is the legacy one (every suite ran) and passes. Otherwise prints the refusal on one line and returns 1.
full_receipt_verified() {
  local fr="$1" version="$2" vr_out vr_rc=0 next
  jq -e '(.cache | type) == "object"' "$fr" >/dev/null 2>&1 || return 0
  if [ ! -x "$REPO_ROOT/bin/heimdall-suite-closure" ]; then
    printf 'the sweep receipt %s carries a suite-cache block and bin/heimdall-suite-closure is not here to verify it -- a receipt nothing can verify authorises nothing. Run: bash test/run-all.sh --no-cache' "$fr"
    return 1
  fi
  vr_out="$("$REPO_ROOT/bin/heimdall-suite-closure" verify-receipt --repo "$REPO_ROOT" --receipt "$fr" --rerun "${RERUN_CMD:-./release/ship.sh}" 2>&1)" || vr_rc=$?
  if [ "$vr_rc" -ne 0 ]; then
    next='Run: bash test/run-all.sh (the cache re-runs only what changed, plus the audit sample)'
    # exit 3: only the python3 on PATH differs from the sweep's, and the reason already says what to do
    [ "$vr_rc" -ne 3 ] || next='For that, no full sweep is needed.'
    printf 'the green FULL sweep receipt %s does not verify (bin/heimdall-suite-closure verify-receipt): %s. A release needs a receipt that verifies. %s' \
      "$fr" "$(printf '%s' "$vr_out" | sed 's/^verify-receipt: //' | paste -sd';' - | sed 's/;/; /g')" "$next"
    return 1
  fi
  case "$version" in
    *.*.0)
      if ! jq -e '.cache.cold == true' "$fr" >/dev/null 2>&1; then
        printf 'a %s release (a minor or major version) needs a COLD sweep receipt -- every suite run in that sweep -- and %s was composed from the suite cache. Run: bash test/run-all.sh --cold' "$version" "$fr"
        return 1
      fi ;;
  esac
}

# find_archived_receipt <home> <tag> <commit> <version> <repo top> -- the archived receipt (<home>/receipts/full-green/<head_sha>.json, one per green FULL sweep, the newest 20) that vouches for <commit>, the release
# commit <tag> names, now that last-full-green.json no longer does. Returns 0 and sets ARCHIVED_RECEIPT (its path) and ARCHIVED_HOW (what it graded, as receipt_covers_tag words it); returns 1 and sets ARCHIVED_NOTES (what
# is wrong with the files it tried, three at most, one line) when none does. The file for <commit> and the one for the commit it was bumped from are tried first, then every other: a receipt a few journal commits behind
# the bump still covers it. Each one is held to what the anchor is held to (full_receipt_shape, receipt_covers_tag, full_receipt_verified) and to one thing more: the file must be named for the commit it graded, which is
# how test/run-all.sh files it and how the archive says what a file vouches for, so a receipt copied under another name is a forgery. The engine, the one expensive question, is asked last, after the coverage rule.
find_archived_receipt() {
  local home="$1" tag="$2" rc="$3" version="$4" canon="$5" arch f p1 r_sha why how tried="" notes=""
  ARCHIVED_RECEIPT=""; ARCHIVED_HOW=""; ARCHIVED_NOTES=""
  arch="$home/receipts/full-green"
  p1="$(git rev-parse -q --verify "${rc}^" 2>/dev/null)" || p1=""
  for f in "$arch/$rc.json" "$arch/$p1.json" "$arch"/*.json; do
    [ -f "$f" ] || continue
    case "$tried" in *"|$f|"*) continue ;; esac
    tried="$tried|$f|"
    why="$(full_receipt_shape "$f" "$canon")" || { notes="$notes$why"$'\n'; continue; }
    r_sha="$(jq -r '.head_sha // empty' "$f")"
    [ "${f##*/}" = "$r_sha.json" ] \
      || { notes="$notes$f is filed under a commit it did not grade (it graded ${r_sha:0:12}), so test/run-all.sh did not write it"$'\n'; continue; }
    how="$(receipt_covers_tag "$r_sha" "$tag" "$rc")" || { notes="$notes${f##*/}: $how"$'\n'; continue; }
    why="$(full_receipt_verified "$f" "$version")" || { notes="$notes$why"$'\n'; continue; }
    ARCHIVED_RECEIPT="$f"; ARCHIVED_HOW="$how"
    return 0
  done
  ARCHIVED_NOTES="$(printf '%s' "$notes" | awk 'NF && n < 3 { n++; printf "%s%s", (n > 1 ? "; " : ""), $0 }')"
  return 1
}

# require_full_sweep_receipt [<tag>] — a release (a tag, a GitHub Release, an npm publish) ships what a FULL sweep proved, and only a FULL
# sweep proves a commit: the incremental `test/run-all.sh --since-green` receipt the push gate accepts re-ran only the suites a diff could
# reach, which is the right trade for a push and the wrong one for a version number. So release/ship.sh reads the chain anchor
# (receipts/last-full-green.json, written by test/run-all.sh ONLY for a green, clean, full sweep) and demands that it is a green
# FULL sweep of THIS repo. Runs in preflight, before anything is bumped, committed, tagged, pushed or published.
#   Bare (a full ship): the receipt must cover HEAD, the commit about to be bumped -- commits that touch only hook-owned paths
#   (bin/lib/hook-owned-path.sh) do not stale it, any other commit does. Only the anchor is read.
#   With a <tag> (--release-only and --npm-only, which run AFTER the tag exists): the receipt must cover the commit that tag names, and HEAD is
#   not looked at at all -- receipt_covers_tag holds the rule, and "The release commit and the sweep receipt" above the reasoning. The anchor is
#   tried first; when it cannot vouch for the tag (a later sweep of main replaced it, or it is unusable) the archive of green full sweeps is
#   (find_archived_receipt, "The archive" above), and the refusal says what was wrong with the receipts it tried. On success RELEASE_COMMIT is
#   that commit: the one these modes ship from.
require_full_sweep_receipt() {
  local tag="${1:-}" version="${2:-}" home="${HEIMDALL_HOME:-$REPO_ROOT/.heimdall}" fr canon head r_sha other rc how why
  fr="$home/receipts/last-full-green.json"
  command -v jq >/dev/null 2>&1 || die "jq not found — the sweep receipt cannot be read, so a release cannot be authorised. Install it (brew install jq)."
  head="$(git rev-parse HEAD 2>/dev/null)" || die "not a git checkout — cannot check the sweep receipt"
  canon="$(git rev-parse --show-toplevel)"
  if [ -n "$tag" ]; then
    rc="$(git rev-parse -q --verify "refs/tags/${tag}^{commit}" 2>/dev/null)" || rc=""
    ARCHIVED_NOTES=""
    if why="$(full_receipt_shape "$fr" "$canon")" && why="$(full_receipt_verified "$fr" "$version")"; then
      [ -n "$rc" ] \
        || die "tag $tag does not exist (or names no commit): a post-tag run grades, and --npm-only publishes, the commit the tag names, and ${tag#v} was never tagged here. Finish the release first (release/ship.sh --release-only), then re-run."
      r_sha="$(jq -r '.head_sha // empty' "$fr")"
      if how="$(receipt_covers_tag "$r_sha" "$tag" "$rc")"; then
        RELEASE_COMMIT="$rc"
        ok "green FULL sweep receipt covers tag $tag (${rc:0:12}): it graded ${how}"
        return 0
      fi
      why="the green FULL sweep receipt is STALE for tag $tag (${rc:0:12}): ${how}. A post-tag run grades the commit the tag names, not HEAD, so it needs a receipt that graded that commit or the one it was bumped from. Re-sweep it (check out ${rc:0:12}, run: bash test/run-all.sh) or cut a new release."
    fi
    if [ -n "$rc" ] && find_archived_receipt "$home" "$tag" "$rc" "$version" "$canon"; then
      RELEASE_COMMIT="$rc"
      ok "green FULL sweep receipt covers tag $tag (${rc:0:12}): it graded ${ARCHIVED_HOW} -- the archived receipt full-green/${ARCHIVED_RECEIPT##*/}; last-full-green.json does not vouch for this tag"
      return 0
    fi
    [ -z "$ARCHIVED_NOTES" ] || why="$why The archive of green full sweeps (full-green/) was tried too: $ARCHIVED_NOTES."
    die "$why"
  fi
  why="$(full_receipt_shape "$fr" "$canon")" || die "$why"
  why="$(full_receipt_verified "$fr" "$version")" || die "$why"
  r_sha="$(jq -r '.head_sha // empty' "$fr")"
  if [ "$r_sha" != "$head" ]; then
    # Commits since the graded one that touch only hook-owned paths never stale it. A question that cannot be answered (not an ancestor, no allowlist) counts as "changed".
    other="$(non_hook_changes "$r_sha" "$head")" || other="changed"
    [ -z "$other" ] \
      || die "the green FULL sweep receipt is STALE: it graded ${r_sha:0:12}, HEAD is ${head:0:12} (commits landed since). A release needs a green FULL sweep receipt at HEAD. Run: bash test/run-all.sh"
  fi
  ok "green FULL sweep receipt at HEAD (${head:0:12})"
}

# require_no_open_findings — bin/heimdall-findings keeps the findings of the ONE review round of a release (.heimdall/findings/, one store per release base = the last release tag).
# An open BLOCKER/HIGH refuses; MEDIUM/LOW never do (they were routed to .planning/BACKLOG.md when recorded). A repo with no store for the base does not use it, and a checkout
# without the tool has none: nothing applies. Called beside the receipt check by the runs that CREATE the tag (a full ship, --release-only before its tag); a post-tag run's base is
# the tag it publishes, whose findings were settled before that tag existed.
require_no_open_findings() {
  local hf="$REPO_ROOT/bin/heimdall-findings" out rc=0
  [ -x "$hf" ] || return 0
  out="$("$hf" gate --repo "$REPO_ROOT" 2>&1)" || rc=$?
  [ "$rc" -eq 0 ] || die "the findings gate is not green (bin/heimdall-findings gate, exit $rc): $out"
  ok "$out"
}

# reconcile_orphan_release — the recovery path the old flow never had. If the CURRENT manifest
# version has no tag and no Release, a prior ship died between the bump commit and the tag.
# Bumping past it would orphan it permanently (the v2.2.3 defect). Refuse, and name the fix.
reconcile_orphan_release() {
  local cur_tag="v$1"
  git rev-parse -q --verify "refs/tags/$cur_tag" >/dev/null 2>&1 && return 0
  git ls-remote --exit-code --tags origin "refs/tags/$cur_tag" >/dev/null 2>&1 && return 0
  # No tag anywhere for the version currently in the manifest. Was it ever released?
  if git log --oneline -1 --grep="chore(release): $cur_tag" >/dev/null 2>&1 \
     && [ -n "$(git log --oneline --grep="chore(release): $cur_tag" 2>/dev/null)" ]; then
    die "orphaned release detected: the manifest is at $1 and a 'chore(release): $cur_tag' commit exists, but $cur_tag has NO tag and NO GitHub Release — a prior ship died between the bump and the tag. Bumping past it would strand $1 forever. Finish it first:  release/ship.sh --release-only"
  fi
  return 0
}

# preflight_push_guards — run the checks that can FAIL a release BEFORE any version bump.
# THE FIX for the dangling-bump defect: these guards used to run AFTER the bump was committed
# (the local gitleaks scan at "step 1", and the pre-push guard — gitleaks + landmine lint via
# bin/heimdall-selfscan — at "step 2"). A blocked push (e.g. a landmine in a release script)
# then left a committed "chore(release): vX.Y.Z" with no tag/release/npm, and the next ship
# read the bumped manifest and skipped the orphan forever. Run pre-bump, a failure here leaves
# ZERO new commits and a working tree `git checkout -- .` restores.
#
# These mirror the pre-push gate (bin/heimdall-selfscan runs the same gitleaks scan + the same
# heimdall-landmine-lint), plus a bash -n syntax check on the release scripts — so anything the
# push would reject is caught here, before the bump, not after it.
preflight_push_guards() {
  # (1) Syntax — a release script that does not parse must never be committed or pushed.
  local s
  for s in "$REPO_ROOT/release/ship.sh" "$REPO_ROOT/release/sync-release.sh"; do
    [ -f "$s" ] || continue
    bash -n "$s" || die "syntax error in $s (bash -n) — refusing to bump/push a broken release script"
  done
  ok "syntax: release scripts parse clean (bash -n)"

  # (2) Secrets — gitleaks over FULL history (every ref). This is the SAME scan the pre-push
  # gate runs; a leak anywhere in history blocks the release. Bare `gitleaks detect` auto-
  # discovers the repo-root .gitleaks.toml allowlist, so this and the pre-push scan agree.
  local gl_rc=0
  gitleaks detect --log-opts=--all || gl_rc=$?
  [ "$gl_rc" -eq 0 ] || die "gitleaks found leaks (exit $gl_rc) — NOT bumping/pushing. Scrub history, then retry."
  ok "no leaks in local history"

  # (3) Landmine lint — the strict-mode silent-failure class (terminal | head SIGPIPE, same-
  # line local self-reference, baked machine paths, non-TTY read hangs, source-after-delete).
  # This is the SAME gate the pre-push hook enforces (bin/heimdall-selfscan). An ABSENT linter
  # is a hard block: the push would refuse it anyway, so refuse here — before the bump.
  local lint="${SHIP_LANDMINE_LINT:-$REPO_ROOT/bin/heimdall-landmine-lint}"
  if [ ! -x "$lint" ] && command -v heimdall-landmine-lint >/dev/null 2>&1; then
    lint="$(command -v heimdall-landmine-lint)"
  fi
  [ -x "$lint" ] || die "heimdall-landmine-lint not found (looked at $lint) — the strict-mode landmine gate cannot run, and the pre-push hook would block the push anyway. Restore bin/heimdall-landmine-lint."
  "$lint" || die "heimdall-landmine-lint found a strict-mode landmine — NOT bumping/pushing. Guard it (|| true / \${var:-default} / [ -t 0 ] / reorder), then retry."
  ok "no strict-mode landmines in shell scripts"
}

# ── --dry-run: prove the release WITHOUT publishing ──────────────────────────
# Prints the EXACT gh and npm invocations that would run and the EXACT notes body that would
# be posted, then exits 0 having mutated nothing (no bump, no commit, no tag, no push, no gh
# write, no npm publish). This is how both publish paths are proven without ever creating a
# real Release or putting a real tarball on an immutable registry —
# test/ship-release.test.sh and test/ship-npm.test.sh assert against this output.
if [ "$DRY_RUN" -eq 1 ]; then
  step "Dry run — nothing will be bumped, committed, tagged, pushed, or published"
  if [ "$RELEASE_ONLY" -eq 1 ] || [ "$NPM_ONLY" -eq 1 ]; then
    DRY_VERSION="$(read_version)"
  else
    DRY_VERSION="$(compute_next "$(read_version)" "$BUMP_KIND" "$EXPLICIT_VERSION")"
  fi
  DRY_TAG="v$DRY_VERSION"
  TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/heimdall-dry.XXXXXX")" || die "mktemp failed"
  trap 'rm -rf "$TMP_DIR" 2>/dev/null || true' EXIT

  if [ "$NPM_ONLY" -eq 0 ]; then
    DRY_NOTES="$TMP_DIR/notes.md"
    build_release_notes "$DRY_TAG" "$DRY_NOTES"

    DRY_PREV="$(prev_release_tag "$DRY_TAG")"
    printf '  current version : %s\n' "$(read_version)"
    printf '  release version : %s (tag %s)\n' "$DRY_VERSION" "$DRY_TAG"
    printf '  notes range     : %s..HEAD\n' "${DRY_PREV:-<first release: full history>}"
    printf '  gh authed       : %s\n' "$(gh auth status >/dev/null 2>&1 && echo yes || echo 'NO — a real run would HARD-FAIL in preflight')"
    if gh release view "$DRY_TAG" >/dev/null 2>&1; then
      printf '  existing release: YES — a real run would UPDATE it (idempotent)\n'
      DRY_VERB="edit"
    else
      printf '  existing release: no — a real run would CREATE it\n'
      DRY_VERB="create"
    fi

    step "Exact command that would run"
    printf '  gh release %s %s --notes-file %s --title %s\n' "$DRY_VERB" "$DRY_TAG" "$DRY_NOTES" "$DRY_TAG"
    printf '  gh release upload %s install.sh.minisig --clobber\n' "$DRY_TAG"

    step "Exact release notes that would be posted"
    sed 's/^/  | /' "$DRY_NOTES"
  fi

  # ── npm stage (dry) ────────────────────────────────────────────────────────
  if [ "$DO_NPM" -eq 1 ]; then
    step "npm publish (dry)"
    if ! command -v npm >/dev/null 2>&1; then
      warn "npm not found — a real run would HARD-FAIL in preflight (or use --no-npm)"
    elif ! command -v jq >/dev/null 2>&1; then
      warn "jq not found — a real run would HARD-FAIL in preflight (or use --no-npm)"
    else
      DRY_NPM_WHO="$(npm whoami 2>/dev/null || echo 'NO — a real run would HARD-FAIL in preflight')"
      # One block per wrapper: name, version, the pinned install.sh tag + sha256, the files that
      # would land in the tarball. A dry run that listed only one would let the other ship unseen.
      for DRY_REL in $(npm_pkg_rels); do
        DRY_NPM_DIR="$(npm_pkg_dir "$DRY_REL")"
        DRY_NPM_PKG="$(npm_pkg_field name "$DRY_REL")"
        DRY_NPM_PKGVER="$(npm_pkg_field version "$DRY_REL")"
        DRY_PIN_TAG="$(jq -r '.heimdall.tag // empty' "$DRY_NPM_DIR/package.json" 2>/dev/null || true)"
        printf '  package         : %s\n' "$DRY_NPM_PKG"
        printf '  package dir     : %s\n' "$DRY_NPM_DIR"
        printf '  publish version : %s\n' "$DRY_VERSION"
        printf '  package.json ver: %s' "$DRY_NPM_PKGVER"
        if [ "$DRY_NPM_PKGVER" = "$DRY_VERSION" ]; then
          printf '  (matches)\n'
        else
          printf '  (release/sync-release.sh re-points this to %s during the bump)\n' "$DRY_VERSION"
        fi
        printf '  pinned tag      : %s' "${DRY_PIN_TAG:-<none>}"
        if [ "$DRY_PIN_TAG" = "$DRY_TAG" ]; then
          printf '  (matches)\n'
        else
          printf '  (release/sync-release.sh re-points the pin to %s during the bump)\n' "$DRY_TAG"
        fi
        printf '  pinned sha256   : %s\n' "$(jq -r '.heimdall.sha256 // "<none>"' "$DRY_NPM_DIR/package.json" 2>/dev/null || echo '<unreadable>')"
        printf '  npm authed      : %s\n' "$DRY_NPM_WHO"
        printf '  registry now at : %s\n' "$(npm view --prefer-online "$DRY_NPM_PKG" version 2>/dev/null || echo '<unreachable or unpublished>')"
        if npm_version_published "$DRY_NPM_PKG" "$DRY_VERSION"; then
          printf '  already on npm  : YES — a real run would SKIP the publish (idempotent)\n'
        else
          printf '  already on npm  : no — a real run would PUBLISH it\n'
        fi

        printf '  files allowlist :\n'
        jq -r '.files[]? // empty' "$DRY_NPM_DIR/package.json" | while IFS= read -r f; do
          if [ -e "$DRY_NPM_DIR/$f" ]; then
            printf '    - %s (present)\n' "$f"
          else
            printf '    - %s (MISSING — the tarball would not carry it)\n' "$f"
          fi
        done

        npm_positioning_notice "$DRY_REL"
        npm_default_command_notice "$DRY_REL"
        printf '\n'
      done

      step "Exact npm commands that would run"
      if [ "$NPM_ONLY" -eq 1 ]; then
        DRY_RC="$(git rev-parse -q --verify "refs/tags/${DRY_TAG}^{commit}" 2>/dev/null || true)"
        if [ -n "$DRY_RC" ]; then
          printf '  note: --npm-only publishes the files of tag %s (%s), exported from git into a temp dir -- not this working tree; the dirs below hold the working tree'\''s copy of them.\n' "$DRY_TAG" "${DRY_RC:0:12}"
        else
          printf '  note: tag %s does not exist, so a real --npm-only run would refuse: it publishes the files of the commit that tag names.\n' "$DRY_TAG"
        fi
      fi
      # Run attached to the terminal (no $(...) capture) so npm's browser/web 2FA works for a
      # passkey/WebAuthn account; --auth-type=web pins that flow. See publish_npm for the full why.
      for DRY_REL in $(npm_pkg_rels); do
        printf '  cd %s && npm publish --access public --auth-type=web\n' "$(npm_pkg_dir "$DRY_REL")"
      done
    fi
  fi

  printf '\n%s%sDry run complete%s — nothing was published. Re-run without --dry-run to release.\n' "$G" "$B" "$R"
  exit 0
fi

# ── --release-only: finish an ORPHANED version (the v2.2.3 recovery path) ────
# Releases the version ALREADY in the manifest: tag it, publish real notes, sign, attach.
# This is the path that did not exist when v2.2.3/v2.0.17/v2.0.13 were stranded — the only
# way to recover was to bump past them, which is what made the hole permanent.
if [ "$RELEASE_ONLY" -eq 1 ]; then
  step "Release-only — publishing the version already in the manifest"
  preflight_release_prereqs
  RO_VERSION="$(read_version)"
  TAG="v$RO_VERSION"
  RO_TAG_EXISTS=0
  if git rev-parse -q --verify "refs/tags/$TAG" >/dev/null 2>&1; then RO_TAG_EXISTS=1; fi
  if [ "$RO_TAG_EXISTS" -eq 1 ]; then
    # The tag exists, so the receipt must cover the commit it names -- not HEAD -- and that commit's own install.sh is what is signed and described below.
    require_full_sweep_receipt "$TAG" "$RO_VERSION"
  else
    # No tag yet: this run creates it at HEAD, so there is no tagged commit to grade instead and HEAD itself must be covered, as for a full ship.
    warn "tag $TAG does not exist yet — this run creates it at HEAD, so the receipt must cover HEAD itself"
    require_full_sweep_receipt "" "$RO_VERSION"
    require_no_open_findings
    RELEASE_COMMIT="$(git rev-parse HEAD)"
  fi
  TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/heimdall-ro.XXXXXX")" || die "mktemp failed"
  trap 'rm -rf "$TMP_DIR" 2>/dev/null || true' EXIT
  # install.sh is the Release asset clients verify the signature against: take it from the commit the receipt proved, never from the working tree.
  export_commit_files "$RELEASE_COMMIT" "$TMP_DIR/tagged" install.sh

  if [ "$RO_TAG_EXISTS" -eq 0 ]; then
    git tag "$TAG" || die "git tag $TAG failed"
    ok "tagged $TAG"
  else
    ok "tag $TAG already exists locally"
  fi
  git push origin "$TAG" 2>/dev/null || warn "tag $TAG already on origin (or push skipped) — continuing"

  # The notes are Release prose -- editable afterwards with `gh release edit`, and nothing installs or verifies them -- so they are still built from this checkout's CHANGELOG.md and history.
  RO_NOTES="$TMP_DIR/notes.md"
  build_release_notes "$TAG" "$RO_NOTES"
  publish_release "$TAG" "$RO_NOTES"
  sign_release_artifact "$TAG" "$TMP_DIR/tagged/install.sh"
  publish_release_manifest "$TAG" "$TMP_DIR/tagged/install.sh"
  release_site_pins "$TAG"
  printf '\n%s%s✓ Released %s%s — https://github.com/randomittin/heimdall/releases/tag/%s\n' \
    "$G" "$B" "$TAG" "$R" "$TAG"
  exit 0
fi

# ── --npm-only: reconcile npm to the manifest's CURRENT version (npm-drift recovery) ──
# The npm analogue of --release-only, with the same semantics: publish the version ALREADY in
# the manifest, cut NO new version, tag nothing, push nothing, touch no file. This is the path
# that did not exist while `npm view runheimdall version` reported 2.0.5 and the repo shipped
# 2.2.6 — the only way to "fix" npm was to cut a fresh release, which is precisely what let the
# gap grow to twenty patch versions instead of closing it.
# What is published is the TAGGED commit's own files: the receipt proves that commit, so packages/ is exported out of git into a throwaway directory and npm publishes from THERE.
# The working tree is never read by the publish -- an uncommitted edit under packages/, or a commit that landed after the tag, cannot ship without proof.
if [ "$NPM_ONLY" -eq 1 ]; then
  step "npm-only — publishing the version already in the manifest to npm"
  NPM_ONLY_VERSION="$(read_version)"
  NPM_ONLY_TAG="v$NPM_ONLY_VERSION"
  require_full_sweep_receipt "$NPM_ONLY_TAG" "$NPM_ONLY_VERSION"
  TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/heimdall-npm.XXXXXX")" || die "mktemp failed"
  trap 'rm -rf "$TMP_DIR" 2>/dev/null || true' EXIT
  export_commit_files "$RELEASE_COMMIT" "$TMP_DIR" packages
  # bin/heimdall is what the pinned install puts on a user's PATH: the default-command notice checks the tagged commit's copy of it (when that commit has one).
  if git cat-file -e "${RELEASE_COMMIT}:bin/heimdall" 2>/dev/null; then
    export_commit_files "$RELEASE_COMMIT" "$TMP_DIR" bin/heimdall
  fi
  NPM_EXPORT_ROOT="$TMP_DIR"
  ok "exported packages of tag $NPM_ONLY_TAG (${RELEASE_COMMIT:0:12}) — npm publishes those files, not the working tree"
  preflight_npm_prereqs
  publish_npm_all "$NPM_ONLY_VERSION"
  printf '\n%s%s✓ npm reconciled to %s%s\n' "$G" "$B" "$NPM_ONLY_VERSION" "$R"
  exit 0
fi

# ── 0. PRE-FLIGHT VALIDATION — resolve the version + run every guard, all BEFORE mutating ──
# ROOT CAUSE (the dangling-bump defect RJ hit): the bump was committed in "step 0", but the
# guards that can block a release — the local gitleaks scan and the pre-push guard (gitleaks +
# heimdall-landmine-lint via bin/heimdall-selfscan) — ran AFTER that commit. A blocked push
# (e.g. a landmine in a release script) left a committed "chore(release): vX.Y.Z" with no tag,
# no Release, no npm, and the next ship read the bumped manifest and skipped the orphan forever.
# The fix: the version bump is the LAST mutating step. We resolve the next version here for
# messages ONLY (nothing is written), prove the release prerequisites, and run every guard —
# so a failure leaves ZERO new commits and a working tree `git checkout -- .` restores.
NEW_VERSION=""; TAG=""; CUR_VERSION=""
if [ "$CHECK_ONLY" -eq 0 ] && [ "$DO_BUMP" -eq 1 ]; then
  step "Release preflight — resolve version (nothing written yet)"
  # Prove we CAN release before we mutate a single file. A bump we cannot follow through
  # with is what strands a version (see preflight_release_prereqs above). npm is proven here
  # for the same reason and at the same moment: an unauthenticated npm discovered at the END
  # of a ship leaves a bumped, tagged, released version that `npx runheimdall` cannot install.
  preflight_release_prereqs
  require_full_sweep_receipt "" "$(compute_next "$(read_version)" "$BUMP_KIND" "$EXPLICIT_VERSION")"
  require_no_open_findings
  if [ "$DO_NPM" -eq 1 ]; then
    preflight_npm_prereqs
  else
    warn "--no-npm: this ship will NOT publish the npx wrapper to npm"
  fi
  CUR_VERSION="$(read_version)"
  reconcile_orphan_release "$CUR_VERSION"
  NEW_VERSION="$(compute_next "$CUR_VERSION" "$BUMP_KIND" "$EXPLICIT_VERSION")"
  TAG="v$NEW_VERSION"
  [ "$NEW_VERSION" = "$CUR_VERSION" ] && die "next version equals current ($CUR_VERSION) — nothing to bump"
  if git rev-parse -q --verify "refs/tags/$TAG" >/dev/null 2>&1 \
     || git ls-remote --exit-code --tags origin "refs/tags/$TAG" >/dev/null 2>&1; then
    die "tag $TAG already exists (local or origin) — refusing to re-release $NEW_VERSION"
  fi
  # A non-fast-forward push is what killed the v2.2.3 ship: main had diverged from origin,
  # the push was rejected, and the bump commit was already made. Catch the divergence in
  # preflight — before the bump — so the operator merges first and no orphan is created.
  if git rev-parse -q --verify "origin/$BRANCH" >/dev/null 2>&1; then
    if ! git merge-base --is-ancestor "origin/$BRANCH" HEAD 2>/dev/null; then
      die "origin/$BRANCH has commits HEAD does not contain — the release push would be REJECTED and the bump commit would be stranded (this is the v2.2.3 defect). Merge/rebase origin/$BRANCH first, then re-run."
    fi
  fi
  ok "release version resolved: $CUR_VERSION → $NEW_VERSION (tag $TAG) — NOT committed yet"
elif [ "$DO_BUMP" -eq 0 ]; then
  warn "--no-bump: shipping without a version bump (no tag/release)"
fi

# ── Preview what will ship (pre-bump; the bump, if any, adds one more commit) ─────────────
step "Pending commits (origin/$BRANCH..HEAD)"
PENDING="$(git log --oneline "origin/$BRANCH..HEAD" 2>/dev/null || true)"
if [ -z "$PENDING" ]; then
  if [ -n "$TAG" ]; then
    warn "nothing pending yet — HEAD matches origin/$BRANCH (the $TAG bump commit will be the first)"
  else
    warn "nothing to push — HEAD matches origin/$BRANCH (verify will still run)"
  fi
else
  printf '%s\n' "$PENDING" | sed 's/^/  /'
fi

# ── 1. Pre-push guards — run BEFORE the bump so a failed guard leaves ZERO new commits ────
# syntax (bash -n) · secrets (gitleaks full history) · strict-mode landmine lint. These are
# exactly the gates the git pre-push hook (bin/heimdall-selfscan) enforces, run here up front
# so a blocked release aborts with nothing committed — the whole point of this ordering.
step "Pre-push guards (syntax · secrets · landmine lint) — BEFORE any version bump"
preflight_push_guards
check_agy_manifest_version

# --check stops here: local guards clean, nothing bumped or pushed.
if [ "$CHECK_ONLY" -eq 1 ]; then
  printf '\n%s%sCheck complete%s — guards clean (syntax, gitleaks, landmine). (--check: did not bump or push.)\n' "$G" "$B" "$R"
  exit 0
fi

# ── 2. Version bump — the LAST mutating step, gated on ALL guards above being green ───────
# TAG is non-empty only for a real bump run (CHECK_ONLY=0 && DO_BUMP=1). Everything the release
# commit carries is rendered/synced into the WORKING TREE and then committed in one shot; if any
# step here fails, the die aborts BEFORE `git commit`, so there is still no dangling bump, and
# `git checkout -- .` discards any partial working-tree render. This is what advances
# releases/latest so bin/heimdall-autoupdate rolls clients forward.
if [ -n "$TAG" ]; then
  step "Version bump ($TAG) — guards green, committing"
  write_version "$NEW_VERSION"
  git add "$PLUGIN_MANIFEST"
  # Pin install.sh's DEFAULT_REF to THIS tag so a fresh `curl|bash` install and hmd --update's
  # reinstall fallback fetch this release, not a stale default (the historical v2.0.5 downgrade
  # bug). Folded into the release commit so main + the tag always carry a current default.
  bump_default_ref "$TAG"
  # Single-source the version: RENDER every version surface from the manifest rather than
  # hand-patching each one. bin/heimdall-render-version owns VERSION + the README generated
  # region; release/sync-release.sh owns the tag-derived artifacts (the npx wrapper's
  # version/tag/url/sha256 and the vanity 302 targets). Both are idempotent and both are
  # gated by test/version-drift.test.sh, so the release commit cannot carry a stale surface.
  render_version_surfaces "$NEW_VERSION"
  render_agy_manifest "$NEW_VERSION"
  sync_release_artifacts "$TAG"
  git commit --no-verify -q -m "chore(release): $TAG" || die "bump commit failed"
  ok "bumped $CUR_VERSION → $NEW_VERSION (commit $(git rev-parse --short HEAD))"
fi

# ── 3. Push (the repo's own pre-push guard re-runs here as a backstop) ────────────────────
LOCAL_HEAD="$(git rev-parse HEAD)"
step "Push to origin/$BRANCH"
# Recompute the pending set now that the bump commit (if any) exists, so the push decision and
# the R9 HEAD comparison see the commit actually being shipped.
PENDING="$(git log --oneline "origin/$BRANCH..HEAD" 2>/dev/null || true)"
if [ -z "$PENDING" ]; then
  warn "already up to date — skipping push, proceeding to verify"
else
  git push origin "$BRANCH" || die "push failed — the pre-push guard may have blocked it (read above)"
  ok "pushed"
fi

# ── 4. R9 — verify from a fresh clone ────────────────────────────────────────
step "R9 verify (fresh clone of origin)"
TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/heimdall-r9.XXXXXX")"
cleanup() { rm -rf "$TMP_DIR" 2>/dev/null || true; }
trap cleanup EXIT
CLONE_DIR="$TMP_DIR/clone"
git clone --quiet "$REMOTE_URL" "$CLONE_DIR" || die "R9 clone failed"

# (a) gitleaks on the fresh clone
R9_GL_RC=0
( cd "$CLONE_DIR" && gitleaks detect --log-opts=--all ) >/dev/null 2>&1 || R9_GL_RC=$?
[ "$R9_GL_RC" -eq 0 ] || die "R9: gitleaks found leaks in the pushed history (exit $R9_GL_RC)"
ok "R9 gitleaks: clean"

# (b) identity allowlist — every author+committer email must be allowed. This
# delegates to bin/heimdall-check-identities, the SINGLE source of truth for the
# allowlist check (the SAME script the native pre-push hook runs), so the release
# gate and the pre-push gate can never disagree. It scans --all over the FRESH
# clone. The escape hatch is intentionally NOT honored here: a release verify runs
# with HEIMDALL_SKIP_ID_GUARD unset so R9 is unbypassable.
IDCHECK="$REPO_ROOT/bin/heimdall-check-identities"
[ -x "$IDCHECK" ] || die "R9: bin/heimdall-check-identities missing/not executable at $IDCHECK"
if ! ( cd "$CLONE_DIR" && HEIMDALL_SKIP_ID_GUARD='' "$IDCHECK" --all ); then
  die "R9: non-allowlisted author/committer identity in pushed history (see above)"
fi
ok "R9 identities: all author+committer emails allowlisted"

# (c) HEAD match
CLONE_HEAD="$( cd "$CLONE_DIR" && git rev-parse HEAD )"
[ "$CLONE_HEAD" = "$LOCAL_HEAD" ] || die "R9: HEAD mismatch — local $LOCAL_HEAD vs origin $CLONE_HEAD"
ok "R9 HEAD matches: $LOCAL_HEAD"

printf '\n%s%s✓ Shipped & verified%s — pushed origin/%s, R9 clean (gitleaks 0, identities ok, HEAD matched).\n' \
  "$G" "$B" "$R" "$BRANCH"

# ── 5. Tag + GitHub Release (ONLY after R9 passed — release verified-clean history) ──
# This advances GitHub releases/latest, which is what bin/heimdall-autoupdate reads
# to roll clients forward. Without a published Release the version lags and no client
# updates — so a gh-absent run WARNS loudly with the exact command, never silently skips.
if [ -n "$TAG" ]; then
  step "Tag + GitHub Release ($TAG)"
  git tag "$TAG" || die "git tag $TAG failed"
  git push origin "$TAG" || die "pushing tag $TAG failed"
  ok "tagged + pushed $TAG"

  # gh presence/auth was PROVEN in preflight before anything was mutated, so there is no
  # warn-and-exit-0 branch here any more: reaching this point and failing to publish is a
  # hard, non-zero failure. Real notes → create-or-update → sign → attach, each exit-checked.
  NOTES_FILE="$TMP_DIR/release-notes-$TAG.md"
  build_release_notes "$TAG" "$NOTES_FILE"
  ok "built release notes for $TAG ($(wc -l < "$NOTES_FILE" | tr -d ' ') lines, from conventional commits)"
  publish_release "$TAG" "$NOTES_FILE"

  # Sign install.sh + attach install.sh.minisig so clients can VERIFY this release before
  # applying it. Key-absent is a documented WARN (RJ holds the key offline); a failure to
  # attach a sig we DID produce is a hard failure — see sign_release_artifact.
  sign_release_artifact "$TAG"
  publish_release_manifest "$TAG"

  printf '\n%s%s✓ Released %s%s — https://github.com/randomittin/heimdall/releases/tag/%s\n' \
    "$G" "$B" "$TAG" "$R" "$TAG"

  # ── 5b. Site pins — the Release is live, so heimdall-site can pin it (see release_site_pins) ─────────
  # Run in a subshell, so a refusal (die) ends only this step: the npm publish below is the one thing a site
  # problem must never cost. The failure is reported after npm, as the last word of the ship, with a non-zero
  # exit: a ship is not green over a site that still advertises the previous release.
  SITE_PIN_FAILED=0
  ( release_site_pins "$TAG" ) || SITE_PIN_FAILED=1

  # ── 6. npm publish (the npx wrapper) ───────────────────────────────────────
  # ORDERING — this is LAST, after the tag is pushed and the Release is live, on purpose. The
  # wrapper's package.json bakes in installScriptUrl = raw.../<TAG>/install.sh and that tag's
  # sha256; publishing to npm BEFORE the tag exists on origin would put a package on the
  # registry whose install URL 404s. npm publishes are effectively IRREVERSIBLE (unpublish is
  # blocked after 72h and a version number can never be reused), whereas a missing Release can
  # be published after the fact with --release-only. So the recoverable step goes first and the
  # unrecoverable one goes last. npm's presence, auth, and publish rights were already PROVEN
  # in preflight before anything was mutated, so reaching this point and failing to publish is
  # a hard, non-zero failure with a named recovery path — never a warn-and-exit-0.
  if [ "$DO_NPM" -eq 1 ]; then
    publish_npm_all "$NEW_VERSION"
  fi

  if [ "$SITE_PIN_FAILED" -eq 1 ]; then
    die "the site pin step FAILED (above): the Release is live, but heimdall-site still serves the previous release. Fix the cause, then re-run (idempotent): release/ship.sh --release-only"
  fi
fi
