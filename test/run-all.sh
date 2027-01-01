#!/usr/bin/env bash
#
# run-all.sh — the single test runner for this repo.
#
# WHY THIS EXISTS: every suite used to be invoked by hand as `bash test/<name>.test.sh`.
# A suite therefore only went red where somebody happened to run it. Two red suites were
# discovered BY ACCIDENT during unrelated work; nobody could say how many of the ~250
# suites were actually green. This runner makes the whole board observable in one command.
#
# Guarantees:
#   1. DISCOVERY IS A GLOB, never a list. A suite cannot silently drop out of coverage by
#      being forgotten in an array. Adding test/foo.test.sh is enough to get it run.
#   2. ANTI-VACUOUS FLOOR. If discovery finds fewer than --min suites the run FAILS loudly.
#      "0 failures over 0 suites" is the worst possible output; it is now impossible.
#   3. EVERY SUITE IS TIME-BOUND. timeout(1) does not exist on macOS, so each suite runs
#      under a perl alarm in its OWN process group; on expiry the whole group is TERM'd then
#      KILL'd and the suite is reported TIMEOUT. A hung suite cannot stall the run.
#      The budget is PER SUITE, not one global number (see suite_timeout). A handful of
#      suites are legitimately slow for a MEASURED, understood reason; the rest are not.
#      One global bump big enough for the slowest would let a genuinely HUNG suite sit for
#      minutes before being reaped, so the slow ones get a named, justified override and
#      everything else keeps a tight default. The budget each suite ran under is PRINTED
#      next to every TIMEOUT, so an override can never quietly hide a slowdown.
#   4. LIVE/CREDENTIALED SUITES ARE CLASSIFIED, NOT HIDDEN. Suites that deploy, publish, or
#      talk to the deployed control plane are SKIPPED by default and printed WITH THEIR
#      REASON in the summary. --include-live runs them. A skipped suite is never silently
#      omitted from the table.
#   5. EXIT CODE IS THE SOURCE OF TRUTH; parsed "N passed, M failed" counts are detail. If
#      the counts cannot be parsed the suite is reported UNPARSED, never assumed to pass.
#   6. SILENT-RED DETECTION. A suite that prints failures but still exits 0 is a red hiding
#      in plain sight — exactly the class of bug this runner was built for. Those are
#      reported as DISCREPANCY and they fail the run.
#   7. NO FALSE REDS FROM PARALLELISM. Suites run in parallel for speed, but every suite
#      that goes red is automatically RE-RUN ALONE before being reported. A suite is only
#      called red if it is red on its own. One that passes alone is reported FLAKY-UNDER-LOAD:
#      it COUNTS GREEN (the solo re-run is the verdict, as it always was -- contention is not a
#      property of the code), but it is never hidden: the receipt keeps the suite, both exit
#      codes and the failing lines the parallel run printed (flaky_under_load), the run prints it
#      loudly, and the push gate names it whenever it passes. With the suite cache on, its solo green is also RECORDED as the suite's cache entry (see "FLAKY-UNDER-LOAD AND THE CACHE" in the
#      suite cache notes below), so a flake no longer costs the receipt its full_equivalent; that entry is MARKED, so no later sweep serves it (the next one re-runs the suite). A suite that is red ALONE stays red.
#   8. THE TREE ITSELF IS A GUARANTEE. A frozen `git status` is taken before the first suite
#      starts and again after the very last one (including solo red re-runs) finishes. Any
#      tracked file a suite added, modified, deleted, or TYPE-CHANGED (e.g. swapped for a
#      symlink) fails the run LOUDLY, naming the file — never advisory, never silent. This
#      exists because it already happened for real, twice, undetected for hours each time:
#      a tracked file (bin/hmd) was replaced on disk by a dangling symlink into a deleted
#      test sandbox, surfacing only as an easy-to-miss ` T ` in `git status`; separately, a
#      test fixture leaked a directory into the REPO ROOT when a `set -e` short-circuit in
#      its own cleanup trap aborted before reaching later cleanup steps. The second shape is
#      transient — it only happens when a suite fails EARLY — so this check runs even when
#      every suite comes back green; gating it on "only check if otherwise green" would miss
#      exactly the failure mode it was added for. See "REPO INTEGRITY" near CLASSIFY RESULTS
#      below for what counts, what is deliberately excluded (`.planning/`, `~/.heimdall/`,
#      anything outside the repo — suites legitimately write there), and how a violation is
#      attributed to a specific suite without a git call per suite.
#   9. TEMP DIRS ARE ACCOUNTED FOR. Each suite runs with its OWN TMPDIR (a fresh dir under one run-level root,
#      $TMPDIR/hr.XXXX/s<N>, named as short as it can be: a unix socket path under it has to fit macOS's 104 bytes), so everything it makes through mktemp / $TMPDIR lands there. After the suite
#      exits -- and after its process group has been reaped, which is why this comes second -- the runner measures
#      what is left (top-level entries, bytes), removes it, and records it in the receipt (tmp_leaks). A suite that
#      left more than HMD_TEST_TMP_LEAK_MAX_MB (default 50) MB behind, or anything at all under HMD_TEST_STRICT_TMP=1,
#      fails the run (TMP LEAK); a smaller leftover is a loud warning (TMP LEFTOVERS). New top-level entries in /tmp and
#      in the real $TMPDIR (a hard-coded /tmp path) are reported and attributed by mtime window (tmp_outside): a
#      warning, never deleted; a failure under strict, and when one is over the same MB limit (TMP LEAK OUTSIDE TMPDIR: a child
#      started with env -i drops TMPDIR and writes to the real one). An entry whose NAME only another tool makes (Xcode's XcodeDistPipeline.*, macOS's com.apple.*:
#      hmd_test_tmp_foreign_name in test/lib/run-all-guards.sh) is never attributed to a suite and never fails the run; over the limit it is listed as TMP FOREIGN. It exists because free space dropped 1.6 GB while agents
#      ran suites that never removed their mktemp dirs, and nothing said so. Without test/lib/run-all-guards.sh next
#      to this script (a fixture copy) suites share TMPDIR as before. Proof: test/run-all-guards.test.sh sections 5-8.
#  10. THE ACCOUNT'S OWN HOME IS NOT WRITTEN. bin/lib/hmd_pair_optin.py records the per-repo "pair by code" choice in the account's own heimdall home -- <pw_dir>/.heimdall, pw_dir from the
#      account database, never $HOME -- besides the home the environment names, unless HMD_TEST_CANONICAL_HOME names a believed stand-in: a directory outside any work tree that holds a 0600
#      marker file (.hmd-test-canonical-home). About twenty suites run connect/disconnect with HOME and HEIMDALL_HOME sandboxed and no seam of their own, and one sweep wrote ten records into
#      the operator's real ~/.heimdall (2.4.9). So (a) every suite is launched with its OWN stand-in: a fresh 0700 directory under its TMPDIR (beside the run's scratch files when it has none),
#      the marker made as the module requires, exported as HMD_TEST_CANONICAL_HOME and removed after the suite -- a suite that sets its own seam keeps its own; and (b) the sweep snapshots
#      <pw_dir>/.heimdall/app/pair-optin and .../relay-approved (path, inode, size, mtime) before the first suite and after the last, and, in .../app/account, .../continue and .../handoff, the
#      records a sandbox made (a repository under a temporary directory, or a relay on loopback; a live session writes real ones there while the sweep runs): an entry that is new, changed or gone makes the run RED
#      (REAL HOME WRITTEN), naming the entries and the suites that were running when each was written. The runner never writes, removes or restores anything in that home.
#      HMD_TEST_ACCOUNT_HOME=DIR names the directory the guard takes for pw_dir (the tests of the guard point it at a fake one). Proof: test/run-all-real-home.test.sh.
#
# Usage:
#   test/run-all.sh                     # all non-live suites, parallel, with red re-runs
#   test/run-all.sh --include-live      # also run deploy/publish/prod-facing suites
#   test/run-all.sh --filter statusline # only suites whose path matches the regex
#   test/run-all.sh --jobs 1            # fully serial
#   test/run-all.sh --timeout 300       # DEFAULT per-suite seconds (default 180); suites
#                                       # with a measured override keep theirs if it is larger
#   test/run-all.sh --no-retry          # do not re-run reds serially
#   test/run-all.sh --fail-fast         # stop STARTING suites once a red is confirmed (re-run alone, as every red is); the receipt is kind=aborted, which the
#                                       # push gate and release/ship.sh refuse (see "Failed-first order and --fail-fast" below)
#   test/run-all.sh --since-green       # INCREMENTAL: only the suites a diff since the last green FULL sweep can
#                                       # affect (see "Incremental sweeps" below); escalates to a full sweep itself
#   test/run-all.sh --cold              # ignore the suite cache: every suite runs and every green is stored; the receipt is cold (an x.y.0 release needs one)
#   test/run-all.sh --no-cache          # leave the suite cache alone: no lookup, no store, a legacy receipt without a cache block
#   test/run-all.sh --failed            # amend the last receipt: run its non-green suites and every suite without a valid cache entry (closure changed, new,
#                                       # expired), plus the same audit sample any sweep draws; the rest is served from the cache. One command, and the
#                                       # receipt verifies and passes the gate. See "Suite cache" below
#   test/run-all.sh --dry-run           # print which suites WOULD run (with --since-green: the selection, its reason, or the
#                                       # escalation) and stop: no suite, no receipt, no lock, no sweep marker
#   HMD_TEST_NO_PY_PIN=1 test/run-all.sh   # leave python3 alone (default: pinned to the real interpreter
#                                       # when it resolves through a shim; see PYTHON3 PIN below)
#   HMD_NO_CAFFEINATE=1 test/run-all.sh   # do not hold the Mac awake (default on macOS when caffeinate exists: `caffeinate -i -w <this pid>` for the length of the sweep, so it cannot
#                                       # idle to sleep mid-run; released when the runner exits, however it exits)
#   HMD_TEST_STRICT_TMP=1 test/run-all.sh  # ANY leftover in a suite's own TMPDIR fails the run (default: only more than
#                                       # HMD_TEST_TMP_LEAK_MAX_MB, 50); HMD_TEST_TMP_WATCH=dir:dir replaces /tmp:$TMPDIR as the
#                                       # directories watched for writes outside TMPDIR (guarantee 9)
#   HMD_TEST_MIN_FREE_GB=N test/run-all.sh # refuse to start under N GB free on the TMPDIR / repo volumes (default 5; 0 = no check);
#                                       # HMD_TEST_SOCK_HEADROOM=N: warn under N bytes left for a unix socket path (default 60)
#   HMD_MIN_FREE_PCT=N test/run-all.sh  # refuse to start under N percent free on those volumes (default 10; 0 = no check). The GB floor and
#                                       # this one are separate knobs and whichever is stricter refuses. The same floors stop a RUNNING
#                                       # sweep: they are asked again before every suite, and once one is crossed nothing more is started
#                                       # (see "Disk floor between suites" below the exit codes)
#   HMD_TEST_ACCOUNT_HOME=DIR test/run-all.sh  # the directory the real-home guard takes for the account's home (default: pw_dir from the account database, never $HOME); for the guard's own tests (guarantee 10)
#
# Exit 0 = every suite that ran passed. Nonzero = at least one FAIL / TIMEOUT / DISCREPANCY,
# or discovery fell below the floor. Exit 2 = bad arguments, or --since-green on a dirty tree;
# exit 3 = nothing to run / discovery below the floor; exit 4 = another sweep holds the lock.
# exit 5 = REFUSED, too little free disk on the volume holding TMPDIR or the repo (under HMD_TEST_MIN_FREE_GB, default 5, or under HMD_MIN_FREE_PCT percent, default 10:
# whichever is stricter); exit 6 = REFUSED, the per-suite temp dir leaves
# fewer bytes than a unix socket path some suite builds needs (macOS caps one at 104). Both refusals come before anything exists: no lock, no work dir, no receipt.
#
# Disk floor between suites (2.4.8). The preflight asks once, before anything exists; a sweep runs for an hour and writes real data, so the runner asks again before EVERY suite it
# launches and before every solo re-run of a red (test/lib/run-all-guards.sh hmd_test_disk_recheck: the same two floors). The first time a volume is under one it launches nothing
# more: suites already running finish, the rest are REFUSED -- a REFUSED row in the table, a DISK FLOOR section, `suites_refused` and `disk_floor` {reason, before, phase,
# retries_skipped} in the receipt, the REFUSED suites in non_green_suites (the next incremental sweep carries them forward) -- and the run is RED (exit 1: a sweep cut short never
# reads as a sweep that passed, and never becomes the full-green anchor). Sticky, so it cannot flap. Without the guard library (a fixture copy of this script) there is no recheck.
#
# Failed-first order and --fail-fast. A red that turns up an hour in was in the queue all along. The suites start in this order: the ones that RAN and came back non-green in the previous
# receipt of this repo (non_green_suites minus not_run_suites: a suite that never started is not "failed"), then the ones with no recorded duration (new tests), then the slow ones, longest
# first (suite_durations: whole seconds, merged over the previous receipt's so a run that did not start a suite keeps its last figure; under ORDER_MIN_S, 3 s, a duration is noise and keeps
# glob order), then the rest in glob order. --fail-fast stops STARTING suites once a red is confirmed. A red is confirmed by re-running it alone, as every red is (with --jobs 1 or
# --no-retry the run already was the solo verdict), so launching is HELD, the suites in flight finish, the red runs alone, and the sweep either stops (red for good) or resumes
# (it passed alone: FLAKY-UNDER-LOAD, as ever). The suites never started are NOTRUN: one table row, `not_run_suites` in the receipt. The receipt of a stopped run is kind=aborted (exit_code 1;
# aborted{} says who stopped it and what it was meant to be): never the full-green anchor, and bin/heimdall-state check-quality-gates and release/ship.sh refuse it by name -- a run cut
# short is not a sweep. Proof: test/run-all-fail-fast.test.sh.
#
# Suite cache. A green result of a suite is reusable while nothing it could depend on has changed, so a sweep re-runs only what a change can reach. Per suite,
# bin/heimdall-suite-closure gives the closure hash (every tracked file the suite can read, found statically and deliberately over-approximated) and the salt (the runner's own inputs: this
# file without its comments, the two runner libraries in test/lib, sweep-chain.sh, hook-owned-path.sh, the hints, the cache library, the engine, the tool versions); bin/lib/suite-cache.sh
# stores and compares (.heimdall/receipts/suite-cache/<suite>.json, gitignored). A suite whose entry matches both, is under 7 days old (HMD_SUITE_CACHE_MAX_DAYS may only lower that) and was
# recorded within the budget it would run under now is a HIT: not launched, a CACHED row, counted green. The rest are launched, changed-closure suites first, and each GREEN is stored THE MOMENT
# it finishes -- also when the run later goes red or is stopped, so a red run no longer throws away what it had proved. Never stored: a red, a timeout, a discrepancy, unparsed counts, a live suite;
# a suite that ran and was not green also forgets its older entry.
# FLAKY-UNDER-LOAD AND THE CACHE. A suite red in the parallel phase and GREEN in its solo re-run is stored the moment that re-run passes (_solo_retry: the re-run phase and --fail-fast's confirmation both go
# through it), as a green of that suite at its closure hash and the salt. The solo run is already the verdict everywhere else (the exit code, suites_passed, the push gate and release/ship.sh count it
# green, because contention is not a property of the code), so the record changes no verdict: it binds the same verdict to the commit, which is what lets verify-receipt re-derive it. A cold sweep whose
# only blemishes are such suites is therefore full-equivalent AND cold -- an x.y.0 release needs both, and on a loaded host every cold sweep trips two to four of them, which made a minor release unreachable
# (2.5.0 shipped as 2.4.11). Nothing is hidden: flaky_under_load in the receipt keeps both exit codes and the failing lines the parallel run printed, the run prints the section, and the push gate names the
# suites. A suite red in BOTH runs is red and stores nothing; --fail-fast and the aborted receipt are as before (a stopped run is never full-equivalent, whatever its cache holds).
# THE MARK. The entry of such a suite carries flaky_under_load:true (bin/lib/suite-cache.sh): valid for the receipt of the sweep that wrote it, never served by a lookup. So the NEXT sweep always re-runs the suite: a solo
# green is no proof that the race is gone, and a green cached for up to 7 days left a real race untested and unnamed at the push gate. The plan and the summary say "re-running N suites flaky last time" and name
# them; a parallel run that passes stores a clean entry (the mark is cleared) and the suite is served from the cache like any other; one that flakes again is named in the receipt and at the gate again.
# AUDIT. max(20, 10%) of the hits (drawn by seed from HEAD and the salt, so it is reproducible; HMD_SUITE_CACHE_AUDIT_PCT may only RAISE the 10) are re-run anyway. An audited suite that fails
# with an unchanged closure is CLOSURE UNSOUND: its closure missed something it reads. The run is RED, the whole cache is purged (the next sweep is cold) and the suite should be pinned in
# test/closure-hints.json ({"<suite>": {"always_run": true}}); a tracked file cannot be edited mid-sweep, so the runner names the hint and never writes it.
# RECEIPT. kind stays full and gains cache{mode, salt, suites_fresh, suites_cached, audited, cold, oldest_entry_age_days, entries[{suite, closure_sha, finished_at}]} and full_equivalent (every
# non-live suite is green and bound to its closure at HEAD). `bin/heimdall-suite-closure verify-receipt` re-derives all of it at the graded commit: bin/heimdall-state check-quality-gates and
# release/ship.sh refuse a receipt that does not verify, and ship.sh wants cache.cold=true for an x.y.0 release. A run that served nothing from the cache is cold by construction, so the first
# sweep after the salt changes (this file edited, the engine, the toolchain) is cold without a flag. A receipt without a cache block (--no-cache, a dirty tree) is the legacy one: every suite ran.
# WHEN THE CACHE IS OFF -- always said on the `cache:` line, never silently: --no-cache; a filtered or incremental sweep (it runs what it names); uncommitted changes (a modified tracked file, or an
# untracked one outside the hook-owned paths: the predicate of the receipt's tree_clean; a closure hash describes a commit); the closure engine, jq or the library missing or failing. Never a reason to
# fail a sweep, always a reason to run every suite.
# --failed is the red-iteration loop: the previous receipt's non_green_suites run whatever the cache says, plus every suite without a valid entry, plus the audit sample (drawn from the other hits by the
# rule of any sweep, so verify-receipt accepts the receipt and the gate takes it with no second run). The receipt records amended_from (sha256 of the receipt it amends) and amended (the suites it
# re-ran because they were red or had no valid entry; the sample is counted in cache.audited).
# Proof: test/suite-cache-e2e.test.sh (mutation: every way a cached green can go stale or be forged must be noticed), test/suite-cache.test.sh, test/suite-closure.test.sh.
#
# Incremental sweeps (--since-green). The ~500-suite sweep takes ~70 min, and it used to be re-run for every small merge
# because any new commit staled the last green receipt. Receipts now carry a kind:
#   full         every suite. A GREEN, clean one is also kept as receipts/last-full-green.json -- the chain anchor -- and, for good, as receipts/full-green/<head_sha>.json (the newest 20 are kept):
#                the anchor moves to every later green sweep, but release/ship.sh --npm-only and --release-only grade the commit a TAG names, after the fact, and need the receipt that graded it.
#                head_sha is the commit the sweep STARTED on, and tree_clean also needs the tree to have been clean when it started. A sweep during which HEAD moved (a commit landed mid-run) still
#                writes its receipt, naming that start commit, with head_moved_to = where HEAD was at the end; it prints one line saying so and is neither anchored nor archived, in any mode.
#                Commits that touch only paths this repo's own hooks write (bin/lib/hook-owned-path.sh: journal entries, ledger records -- a hook auto-commits them mid-run, no suite reads them, and
#                release/ship.sh and the push gate read them the same way) are no move: the receipt stays release-grade and the run says so in one line. A commit that touches anything else, a merge
#                that brings one in, or history that was rewritten is a move.
#                Proof: test/run-all-head-moved.test.sh.
#   incremental  base = the anchor's HEAD; diff base..HEAD (hook-owned paths excluded; the tree must be clean). A suite is
#                selected when it names a changed path or the basename of a changed bin/ script or module (the suite and the
#                test/lib helpers it uses are searched; scripts that call a changed script widen the set; a name matches only as
#                a WHOLE token, and a script that merely mentions a changed one in a comment is no caller of it), or is itself a
#                changed test file; a suite that was red in the previous run is always carried forward. The receipt records
#                base_full_sha, suites_run and the selection reason. Cumulative: it always diffs from the full green.
#   (a --filter run is neither: its receipt goes to receipts/last-filtered.json and never reaches the push gate.)
# ALWAYS a full sweep -- the run says "ESCALATED TO FULL SWEEP" and records escalation_reason -- when the diff touches test
# or gate infrastructure (test/run-all.sh, test/lib/**, hooks/hooks.json, .heimdall/hooks/*, bin/heimdall-state, the
# precheck/gate/receipt code), changes more than 40 files, would select more than 20% of the suites, when the full green is
# older than 7 days or 200 commits or not an ancestor of HEAD, or when there is no green full sweep to chain to.
# The push gate (bin/heimdall-state check-quality-gates) accepts a green incremental receipt for HEAD only while it chains to
# the anchor and those rules held (it re-checks them with the same bin/lib/sweep-chain.sh), and asks for `--since-green` when
# a base exists. release/ship.sh (any tag, Release or npm publish) still requires a green FULL receipt at HEAD.
# One sweep at a time: the sweep holds an flock on receipts/sweep.lock; a second run in the same checkout is refused (exit 4),
# naming the running pid. The kernel drops the lock when the holder dies, so a crashed sweep never wedges the next.

set -uo pipefail

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$SELF_DIR/.." && pwd)"

# Shared hook-owned path allowlist (_hook_owned_path below, and the receipt's own
# tree_clean check further down, both build on this). REQUIRED, not defensive: this
# is the one guarantee run-all.sh exists to enforce (guarantee #8, REPO INTEGRITY),
# so a missing/broken copy must stop the sweep loudly here rather than silently
# treat every hook-owned commit as a violation (or worse, every path as exempt).
# shellcheck source=../bin/lib/hook-owned-path.sh disable=SC1091  # the default run never opens sourced files; source= is for -x -P SCRIPTDIR
if ! . "$REPO/bin/lib/hook-owned-path.sh" 2>/dev/null; then
  echo "run-all.sh: missing/unreadable $REPO/bin/lib/hook-owned-path.sh -- cannot safely evaluate REPO INTEGRITY or the sweep receipt's tree_clean. Aborting." >&2
  exit 2
fi

# THE GUARD LIBRARY (test/lib/run-all-guards.sh): the quiet gate, the orphan guard, the per-suite TMPDIR accounting, and the two PREFLIGHTS below (free disk, room for a
# unix socket path). Sourced this early because the preflights run before anything else exists -- no lock, no work dir, no receipt. It only defines functions. Absent next
# to a copy of this script (the fixture repos of the test/run-all-*.test.sh suites) none of it runs and the sweep is as before.
# shellcheck source=lib/run-all-guards.sh disable=SC1091  # the default run never opens sourced files
if [ -r "$SELF_DIR/lib/run-all-guards.sh" ]; then . "$SELF_DIR/lib/run-all-guards.sh"; fi

# ── defaults ──
TIMEOUT=180
MIN_SUITES=100
FILTER=""
INCLUDE_LIVE=0
WAIT_QUIET=0
RETRY_REDS=1
JOBS="$( { sysctl -n hw.ncpu 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4; } | head -1 )"
case "$JOBS" in ''|*[!0-9]*) JOBS=4 ;; esac
[ "$JOBS" -gt 6 ] && JOBS=6
[ "$JOBS" -lt 1 ] && JOBS=1
SINCE_GREEN=0
DRY_RUN=0
FAIL_FAST=0
COLD=0; [ "${HMD_COLD:-}" = 1 ] && COLD=1
NO_CACHE=0
FAILED_ONLY=0

# ── SYSTEM LOAD / CORE CAPTURE (instrumentation only — never a gate) ─────────────────────
# WHY THIS EXISTS: a real sweep went RED (6 FAIL, 8 TIMEOUT, 7410s wall clock) on a box
# measured AFTERWARD at load averages 17.28/25.09/26.14 on 10 cores (~2.5x oversubscribed)
# -- but nothing recorded that at the time, so a red sweep and a load-contaminated sweep
# were indistinguishable after the fact. This records load/cpu so that distinction can be
# made later; it decides nothing and gates nothing itself -- any policy built on top of it
# (refusing to run under load, auto-adjusting timeouts) is a separate, later decision.
#
# macOS-first (this repo's primary target) via sysctl, with a Linux fallback that must
# never hard-fail the sweep: an unreadable metric on some platform writes null/absent and
# the run carries on exactly as it did before this existed.
NCPU="$( { sysctl -n hw.ncpu 2>/dev/null || nproc 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null; } | head -1 )"
case "$NCPU" in ''|*[!0-9]*) NCPU="" ;; esac

# _load_avg — emits "L1 L5 L15" (space-separated) on success, empty string if this
# platform offers neither `sysctl -n vm.loadavg` (macOS/BSD) nor /proc/loadavg (Linux).
# Every branch degrades to a plain empty echo -- never errors, never exits the sweep.
_load_avg() {
  local raw
  if command -v sysctl >/dev/null 2>&1 && raw="$(sysctl -n vm.loadavg 2>/dev/null)" && [ -n "$raw" ]; then
    printf '%s' "$raw" | tr -d '{}' | awk '{print $1, $2, $3}'
    return 0
  fi
  if [ -r /proc/loadavg ]; then
    awk '{print $1, $2, $3}' /proc/loadavg 2>/dev/null
    return 0
  fi
  printf ''
}
# _load_field RAW IDX — the IDXth (1|2|3) number out of RAW, or the JSON literal "null"
# (never a shell-empty string) when RAW is empty or malformed. --argjson requires a
# parseable JSON token per value; a missing metric must degrade to null, never abort the
# whole receipt write.
_load_field() {
  local s="$1" idx="$2" v
  [ -z "$s" ] && { printf 'null'; return 0; }
  v="$(printf '%s' "$s" | awk -v i="$idx" '{print $i}')"
  case "$v" in
    ''|*[!0-9.]*) printf 'null' ;;
    *) printf '%s' "$v" ;;
  esac
}
# _load_disp RAW — "1.23/4.56/7.89" for the human summary line, or "n/a".
_load_disp() {
  [ -n "$1" ] && printf '%s' "$1" | awk '{printf "%s/%s/%s", $1, $2, $3}' || printf 'n/a'
}

# Where this run's receipts and its sweep lock live. Set here, not at the receipt block far below, because the lock (taken
# before any suite is chosen) and the incremental selection (which reads last-full-green.json) both need them first.
RECEIPT_HOME="${HEIMDALL_HOME:-$REPO/.heimdall}"
RECEIPT_DIR="$RECEIPT_HOME/receipts"
RECEIPT_FILE="$RECEIPT_DIR/last-sweep.json"
RECEIPT_REPO_CANON="$(git -C "$REPO" rev-parse --show-toplevel 2>/dev/null || echo "$REPO")"

# _seq_to N -- 0..N-1, and NOTHING for N=0. `seq 0 -1` counts DOWN on BSD/macOS and printed "0 -1", which turned a sweep with
# no suite to run (a legitimate incremental outcome) into a crash on an unset RUN[0].
_seq_to() { local i=0; while [ "$i" -lt "$1" ]; do printf '%s\n' "$i"; i=$((i + 1)); done; }

while [ $# -gt 0 ]; do
  case "$1" in
    --include-live) INCLUDE_LIVE=1; shift ;;
    # the quiet gate (test/lib/run-all-guards.sh): wait for a settled machine, bounded, then run anyway
    --wait-quiet)   WAIT_QUIET=1; shift ;;
    --no-retry)     RETRY_REDS=0; shift ;;
    --fail-fast)    FAIL_FAST=1; shift ;;
    --cold)         COLD=1; shift ;;
    --no-cache)     NO_CACHE=1; shift ;;
    --failed)       FAILED_ONLY=1; shift ;;
    --jobs)         JOBS="${2:-4}"; shift 2 ;;
    --timeout)      TIMEOUT="${2:-180}"; shift 2 ;;
    --min)          MIN_SUITES="${2:-100}"; shift 2 ;;
    --filter)       FILTER="${2:-}"; shift 2 ;;
    --since-green)  SINCE_GREEN=1; shift ;;
    --dry-run)      DRY_RUN=1; shift ;;
    -h|--help)      sed -n '2,/^set -uo pipefail$/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "run-all: unknown argument '$1' (try --help)" >&2; exit 2 ;;
  esac
done
for n in "$JOBS" "$TIMEOUT" "$MIN_SUITES"; do
  case "$n" in ''|*[!0-9]*) echo "run-all: --jobs/--timeout/--min must be integers" >&2; exit 2 ;; esac
done
if [ "$SINCE_GREEN" -eq 1 ] && [ -n "$FILTER" ]; then
  echo "run-all: --since-green cannot be combined with --filter -- an incremental receipt must describe the whole tree; a filtered run describes a subset" >&2
  exit 2
fi
if [ "$FAILED_ONLY" -eq 1 ] && { [ "$COLD" -eq 1 ] || [ "$NO_CACHE" -eq 1 ] || [ "$SINCE_GREEN" -eq 1 ] || [ -n "$FILTER" ]; }; then
  echo "run-all: --failed amends the last full receipt from the suite cache, so it cannot be combined with --cold (HMD_COLD), --no-cache, --since-green or --filter" >&2
  exit 2
fi
if [ "$COLD" -eq 1 ] && [ "$NO_CACHE" -eq 1 ]; then
  echo "run-all: --cold (ignore the cache and rewrite it) and --no-cache (leave it alone) contradict each other" >&2
  exit 2
fi

RED=$'\033[31m'; GRN=$'\033[32m'; YEL=$'\033[33m'; DIM=$'\033[2m'; BLD=$'\033[1m'; OFF=$'\033[0m'
if [ ! -t 1 ]; then RED=""; GRN=""; YEL=""; DIM=""; BLD=""; OFF=""; fi

# ── LIVE / CREDENTIALED CLASSIFICATION ────────────────────────────────────────────────────
# Skipped by default because they DEPLOY, PUBLISH, or read/mutate the deployed control plane
# — running them from a dev box either mutates prod or hangs on absent credentials.
# Deliberately narrow: anything NOT listed here RUNS. Drift therefore fails VISIBLY (a new
# live suite gets run and shows up as a red/TIMEOUT) instead of silently vanishing from
# coverage, which is what a run-allowlist would do.
live_reason() {
  case "$(basename "$1")" in
    *-deployed.test.sh|heimdall-deployed-*.test.sh)
      echo "reads/mutates the DEPLOYED control plane" ;;
    heimdall-deploy-*.test.sh|heimdall-provision-*.test.sh)
      echo "performs a real cloud deploy/provision (gcloud + docker/ssh)" ;;
    ship-npm.test.sh|ship-netlify.test.sh|ship-release.test.sh)
      echo "release/publish path (npm publish / netlify / github release)" ;;
    heimdall-live-verify.test.sh)
      echo "live prod verifier — needs gcloud ADC against real infrastructure" ;;
    docs-external-probe.test.sh)
      echo "curls the deployed public URL over the network" ;;
    cp-public-allowlist-serves.test.sh)
      echo "probes the deployed public surface over the network" ;;
    *) echo "" ;;
  esac
}

# ── PER-SUITE TIME BUDGET ─────────────────────────────────────────────────────────────────
# Default is $TIMEOUT. A suite listed here is legitimately slow for a reason we MEASURED,
# and gets a named override; every measurement below is a SOLO wall-clock on an M-series
# mac, then multiplied for parallel contention. Observed contention factor: the
# heimdall-context-capsule suite runs 56s solo and was clocked at 102s under --jobs 6
# (~1.8x). Budgets are therefore >= 2x the solo time, then rounded up for headroom.
#
# Why overrides instead of one big global number: the global default is what protects the
# run from a GENUINELY HUNG suite (network wait, lock, prompt). Raising it to fit the
# slowest suite would let every hang burn that much wall clock before being reaped. Naming
# the slow suites keeps the hang detector tight for the other ~230.
#
# The effective budget is max(default, override) so `--timeout 600` still raises everything
# and an override never drops below its measured need.
suite_timeout() {
  local base override=0
  base="$(basename "$1")"
  case "$base" in
    # gitleaks history pass (~40s alone) PLUS a full tree-mode pass; both are I/O-bound
    # scans over the whole repo and contend hard when run alongside 5 other suites.
    selfscan.test.sh)                override=600 ;;
    # issue-loop-integration.test.sh deliberately has NO override any more. It carried 420s
    # only because its §6 ran the WHOLE install-stranger suite inline; measured 2026-08-04,
    # that ONE nested call was 412s of its 442s wall clock and is what pushed it past 420s
    # into a TIMEOUT — while the suite itself passes 26/26. The nested run is now gated
    # behind HEIMDALL_TEST_SLOW=1 (the gate test/telemetry-install.test.sh:429 already used
    # for the same nested suite), so its own work measures 28s SOLO and the tight default is
    # the correct budget. Do NOT re-add an override to "fix" a timeout here: with 28s of work
    # under a 180s default, a timeout means something genuinely hung.
    # measured 56s solo / 102s under --jobs 6 — the closest suite to the old 120s cliff.
    heimdall-context-capsule.test.sh) override=300 ;;
    # agy-harness: dozens of real launcher/render/hook runs (supervised-launch e2e, cross-backend session loaders, plugin
    # restage + installed-copy refresh). Measured 2026-12-05: 243s SOLO (99 passed, 0 failed) at load ~8; 600s keeps the
    # ~1.8x parallel-contention factor inside the budget. Past 180s it was a passing suite turned into a TIMEOUT.
    agy-harness.test.sh)             override=600 ;;
    # quick-ask: every mutant of test/quick-ask.test.sh re-runs the whole in-process driver (a model-child spawn per check), and the e2e
    # re-runs the real relay client through the fake relay once per wiring mutant -- minutes of honest work, not a hang. Measured
    # 2026-10-06 beside other suites: quick-ask.test.sh 331s (60 passed, 0 failed), quick-ask-e2e.test.sh about 140s.
    quick-ask.test.sh)               override=900 ;;
    quick-ask-e2e.test.sh)           override=600 ;;
    # companion-attach: one real relay client per group through the fake relay (a 2 MiB picture over both stream legs among them), and each
    # mutant re-runs its groups on a copy of the tree, six at a time -- minutes of honest work, not a hang.
    companion-attach.test.sh)        override=900 ;;
    # measured 428s SOLO (57 passed, 0 failed) on an M-series mac, 2026-08-04 — BEFORE
    # claude-mem's install step was retired 2026-09-04 (see CLAUDE.md); the real total is
    # now lower than this by roughly the ~21s/install claude-mem line below, which no
    # install.sh run pays any more, making the existing budget more conservative, not less.
    # It drives FIVE real installs — the primary stranger HOME, the idempotency re-run,
    # a fresh first-run-ordering HOME, and the two graceful-degrade variants — then a
    # real uninstall + re-uninstall and ~29 launchd/settings sandbox probes.
    # WHERE THE TIME WENT AT MEASUREMENT TIME, because "install" sounds cheap and is not:
    # ONE install.sh run was ~77s — git clone 4s, marketplace register 7s, plugin install
    # 8s, Ed25519 crypto backend 4s, claude-mem setup 21s, and the post-install validation
    # gate ~23s (it boots Claude Code HEADLESS via --cc-verify and runs presence doctor).
    # Five of those was ~385s of the 428s; every sandbox probe added since the last budget
    # is only ~44s. So this was IO/network/subprocess-bound real work, not a hang.
    #
    # The previous note here read "measured 93s SOLO (28 passed, 0 failed)" and set 300s.
    # That figure does not reproduce — the suite now reports 57 assertions and a SINGLE
    # install costs more than a quarter of the old budget. 300s was therefore not a suite
    # going slow, it was a stale budget converting a PASSING suite into a TIMEOUT, which
    # is an absence of verdict and strictly worse than a red.
    # 900s ~= 2.1x the measured solo, keeping the documented ~1.8x parallel-contention
    # factor inside the budget, and sits in the same tier as selfscan (203->600 = 2.96x).
    install-stranger.test.sh)        override=900 ;;
    # PARALLEL-FLAKY (2026-09-10): red under --jobs 6, green alone, retried to a pass by
    # run-all's own flaky-retry every time -- i.e. never a wrong assertion, always a
    # timeout. Root-caused by direct measurement, not guessed: this suite makes 147
    # separate `python3 bin/heimdall-fallback ...` CLI invocations (one or more per
    # assertion, each a real interpreter start), and on THIS box python3 resolves through
    # a pyenv shim (a bash script doing version-resolution before it execs the real
    # interpreter) -- confirmed via `ps aux` mid-run, not assumed. State isolation was
    # investigated first and ruled out, not skipped: every one of the 147 invocations
    # already passes --repo pointed at a unique mktemp dir (verified: zero invocations
    # found missing --repo), HEIMDALL_HOME is never read by bin/heimdall-fallback (grep
    # finds exactly one hit, a docstring comment, no live os.environ.get), and the single
    # code path that would shell out to the real heimdall-session-usage binary is guarded
    # by a test-only override pointed at a fake script or a deliberately-nonexistent path
    # in all 13 reachable call sites -- so there is no shared file for a --jobs 6 sibling
    # to collide with. `time bash test/heimdall-fallback.test.sh` solo measured 194s wall
    # (only 38.9s user+sys -- 20% avg CPU, i.e. mostly waiting on scheduling, not doing
    # work) already past the 180s default on its own before any --jobs 6 sibling adds a
    # single cycle of contention. 450s applies roughly the same ~2x margin used above.
    heimdall-fallback.test.sh)        override=450 ;;
    # PARALLEL-FLAKY (2026-09-10), same investigation and same non-guessed conclusion as
    # heimdall-fallback.test.sh just above: a timeout, never a wrong assertion, and no
    # shared file to isolate. Ruled out concretely: no keychain/security usage anywhere in
    # install.sh; no fixed-path lockfile (grepped for flock/.lock/a fixed /tmp path -- none
    # found); ensure_crypto_backend's `pip install --user cryptography` (install.sh:650)
    # is conditional on the backend not already importing, and it DOES already import from
    # this machine's global site-packages even under a from-scratch $HOME (verified
    # directly: a python3 -c check that forces HOME to a fresh mktemp dir before the import
    # still succeeds) -- so that pip-install branch is a no-op here, not a live cost or a
    # network dependency; profile writes (ensure_path_on_profile) and PLUGIN_DIR are both
    # $HOME-scoped and HOME is a fresh mktemp dir per run_install call (env -u HEIMDALL_HOME
    # ... HOME="$2"), never the live worktree. What IS real: 4 full `bash install.sh`
    # executions per test run (env/idempotent-re-run/solo/noenv), each its own git clone
    # plus telemetry/marketplace/crypto-check subprocesses -- the heaviest per-invocation
    # cost of the three PARALLEL-FLAKY suites. `time bash test/install-team-secret.test.sh`
    # solo measured 228s wall (55.8s user+sys, 24% avg CPU) -- already past the 180s
    # default alone, same shape as install-stranger above (multiple real installs), just
    # fewer of them (4 vs. 5) and without the claude-mem/headless-verify tail that suite
    # carries, so a lower tier than its 900s is proportionate.
    install-team-secret.test.sh)     override=450 ;;
    # suite-cache-e2e: dozens of nested run-all.sh sweeps (mutants of the cache, receipt and ship gates). Measured
    # 2026-12-23: 356s SOLO (153 passed, 0 failed, 27/27 falsifiable) at load ~8.5, so 300 timed it out in section S;
    # 900 keeps ~2.5x headroom, the same tier as companion-attach.
    suite-cache-e2e.test.sh)         override=900 ;;
    # app-pair-confirm: python cases drive real relay/pair flows (user 318s + sys 197s of CPU). Measured 2026-12-23:
    # 286s SOLO (10 passed, 0 failed) at load ~24, so the 300 budget timed it out in the parallel run; 900 = ~3x.
    app-pair-confirm.test.sh)        override=900 ;;
    # heimdall-app: dozens of real `hmd app connect`, status and disconnect runs, with a real bin/heimdall-ui for every scenario
    # that goes online, started and waited for until it listens or is gone, one after another. Measured 2027-01-02 (M5 Pro):
    # 177s SOLO (320 passed, 0 failed) at load ~15, 3s short of the default, so any sibling suite can end it; 450 = ~2.5x.
    heimdall-app.test.sh)            override=450 ;;
    # heimdall-push-gate-per-repo: the real Bash hook once per push command and kind of repository, and every command of its
    # corpus run by a real bash and a real zsh as well, with a git that records where it was started. Measured 2027-01-02
    # (M5 Pro): 164s SOLO (767 passed, 0 failed) at load ~15; 450 = ~2.7x.
    heimdall-push-gate-per-repo.test.sh) override=450 ;;
    # reinstall-keeps-state: local clones, installs, updates and reinstalls, many of them stopped halfway and run again, one
    # after another. Measured 2027-01-02 (M5 Pro): 178s SOLO (520 passed, 0 failed; user 53s + sys 67s of CPU) at load 20-28,
    # and the default ended it at 182s in a parallel run of the same day; 450 = ~2.5x.
    reinstall-keeps-state.test.sh)   override=450 ;;
  esac
  [ "$override" -gt "$TIMEOUT" ] && { echo "$override"; return 0; }
  echo "$TIMEOUT"
}

# ── TIMEOUT WRAPPER ───────────────────────────────────────────────────────────────────────
# macOS has no timeout(1). Fork the suite into its own process GROUP so that on expiry the
# suite AND every child it spawned die — a bare `kill $pid` would leave orphans behind and
# those orphans are how a 600s stall watchdog ends up killing the agent instead of the test.
# Returns 124 on timeout (GNU timeout's convention), else the suite's own exit status.
timeout_run() {
  local secs="$1"; shift
  perl -e '
    my $t = shift @ARGV;
    my $pid = fork();
    die "run-all: fork failed: $!\n" unless defined $pid;
    if ($pid == 0) { setpgrp(0, 0); exec { $ARGV[0] } @ARGV; exit 127; }
    my $timed_out = 0;
    $SIG{ALRM} = sub {
      $timed_out = 1;
      kill("TERM", -$pid);
      select(undef, undef, undef, 2);
      kill("KILL", -$pid);
    };
    alarm $t;
    my $got = waitpid($pid, 0);
    my $st  = $?;
    $got = waitpid($pid, 0) if $got == -1 && !$timed_out;
    alarm 0;
    # Whatever the suite left running in ITS process group (a server started inside a command substitution
    # whose cleanup trap never saw the pid, a daemon) dies with the suite. Without this a leaked hmd ui outlived
    # the sweep -- 2026-10-11: 14 of them, up to two days old, each re-running hooks/identity/agents every poll.
    # kill(0, -$pid) is true only while some member of the group is alive; RUN_ALL_LEAK_FILE (set per suite by
    # run_one) gets one ps line per survivor so the end-of-sweep guard can name the suite.
    if (kill(0, -$pid)) {
      if (defined $ENV{RUN_ALL_LEAK_FILE} && open(my $lf, ">>", $ENV{RUN_ALL_LEAK_FILE})) {
        for my $l (split /\n/, `ps -axo pid=,pgid=,command= 2>/dev/null`) { print $lf "$l\n" if $l =~ /^\s*\d+\s+$pid\s/; }
        close $lf;
      }
      kill("TERM", -$pid);
      select(undef, undef, undef, 1);
      kill("KILL", -$pid);
    }
    exit 124 if $timed_out;
    exit(($st & 127) ? 128 + ($st & 127) : ($st >> 8));
  ' -- "$secs" "$@"
}

# ── OUTPUT PARSING ────────────────────────────────────────────────────────────────────────
# Suites print "<name>: N passed, M failed." Colour codes may be interleaved, and a suite may
# print several such lines (sections); the LAST one is the roll-up. Emits "P M", or "" when
# nothing parseable was printed — in which case the caller reports UNPARSED rather than
# inventing a pass.
parse_counts() {
  LC_ALL=C sed $'s/\033\\[[0-9;]*[a-zA-Z]//g' "$1" 2>/dev/null \
    | grep -oE '[0-9]+ passed, [0-9]+ failed' \
    | tail -1 \
    | awk '{print $1, $3}'
}

# ── DISCOVERY (glob, never a list) ────────────────────────────────────────────────────────
GLOB_COUNT=0
ALL=()
for s in "$REPO"/test/*.test.sh; do
  [ -f "$s" ] || continue
  GLOB_COUNT=$((GLOB_COUNT + 1))
  if [ -n "$FILTER" ]; then printf '%s\n' "$s" | grep -qE "$FILTER" || continue; fi
  ALL+=("$s")
done
DISCOVERED=${#ALL[@]}

echo ""
echo "${BLD}heimdall test runner${OFF}  repo=$REPO"
echo "discovered ${BLD}${DISCOVERED}${OFF} suites   (glob test/*.test.sh -> ${GLOB_COUNT})   jobs=$JOBS timeout=${TIMEOUT}s (default; slow suites carry a measured override)"
[ -n "$FILTER" ] && echo "filter: /$FILTER/  (floor check applies to the unfiltered glob)"
[ "$FAIL_FAST" -eq 1 ] && echo "fail-fast: on  (no suite is started once a red is confirmed; the receipt of a stopped run is kind=aborted, which the push gate and release/ship.sh refuse)"
echo "--------------------------------------------------------------------------------------"

# Anti-vacuous guard. Checked against the UNFILTERED glob so --filter cannot defeat it.
if [ "$GLOB_COUNT" -lt "$MIN_SUITES" ]; then
  echo "${RED}${BLD}FATAL${OFF} discovery found only $GLOB_COUNT suites, floor is $MIN_SUITES." >&2
  echo "       A runner reporting '0 failures' over ~0 suites is worse than no runner." >&2
  echo "       Either the glob is broken / cwd is wrong, or suites were deleted (then pass --min)." >&2
  exit 3
fi
if [ "$DISCOVERED" -eq 0 ]; then
  echo "${RED}${BLD}FATAL${OFF} filter /$FILTER/ matched 0 suites — nothing would run." >&2
  exit 3
fi

# ── ONE SWEEP AT A TIME ───────────────────────────────────────────────────────────────────
# Two sweeps in one checkout fight over the same CPUs (load 17-26 on 10 cores already produced false reds and timeouts), over
# the working tree the integrity guard grades, and over the receipt the push gate reads -- and the second one's verdict is
# worthless. The second is REFUSED, naming the first. The lock is an flock(2) on receipts/sweep.lock, held on fd 9 for the life
# of THIS process: the kernel drops it when the process dies (SIGKILL included), so a crashed sweep never wedges the next one and
# no pid-liveness guessing is needed. macOS has no flock(1); perl (already required by timeout_run) takes the lock on the
# inherited descriptor. fd 9 is CLOSED (9>&-) for every suite and background job below, so nothing a suite leaks can keep the
# lock held once the sweep is gone. The holder writes pid/repo/start time into the file, which is what the refusal prints.
# Proof: test/run-all-incremental.test.sh section E.
SWEEP_LOCK_FILE="$RECEIPT_DIR/sweep.lock"
_sweep_lock_acquire() {
  local rc holder_pid="" holder_repo holder_started i=0
  if ! mkdir -p "$RECEIPT_DIR" 2>/dev/null || ! : >> "$SWEEP_LOCK_FILE" 2>/dev/null; then
    echo "run-all: cannot create $SWEEP_LOCK_FILE -- running WITHOUT the one-sweep-at-a-time lock" >&2
    return 0
  fi
  exec 9>>"$SWEEP_LOCK_FILE"
  perl -e 'use Fcntl qw(:flock); open(my $fh, ">&=", 9) or exit 2; flock($fh, LOCK_EX | LOCK_NB) or exit 1; exit 0'
  rc=$?
  if [ "$rc" -eq 0 ]; then
    printf 'pid=%s\nrepo=%s\nstarted=%s\n' "$$" "$RECEIPT_REPO_CANON" "$(date '+%Y-%m-%dT%H:%M:%S%z')" > "$SWEEP_LOCK_FILE" 2>/dev/null || true
    return 0
  fi
  exec 9>&-
  if [ "$rc" -ne 1 ]; then
    echo "run-all: could not take the sweep lock (perl flock failed, rc=$rc) -- running WITHOUT the one-sweep-at-a-time lock" >&2
    return 0
  fi
  # Held. The holder publishes its pid right after taking the lock, so give it a moment before naming it.
  while [ "$i" -lt 20 ]; do
    holder_pid="$(sed -n 's/^pid=//p' "$SWEEP_LOCK_FILE" 2>/dev/null)"
    if [ -n "$holder_pid" ] && kill -0 "$holder_pid" 2>/dev/null; then break; fi
    sleep 0.1; i=$((i + 1))
  done
  holder_repo="$(sed -n 's/^repo=//p' "$SWEEP_LOCK_FILE" 2>/dev/null)"
  holder_started="$(sed -n 's/^started=//p' "$SWEEP_LOCK_FILE" 2>/dev/null)"
  echo "run-all: another sweep is already running (pid ${holder_pid:-unknown}${holder_repo:+, repo $holder_repo}${holder_started:+, started $holder_started})." >&2
  echo "         One sweep at a time: a second only competes with it for the machine and for the receipt the push gate reads." >&2
  echo "         Wait for it (lock: $SWEEP_LOCK_FILE)${holder_pid:+, or stop it first: kill $holder_pid}. Refusing to start." >&2
  exit 4
}
# ── PREFLIGHT: refuse to START a sweep that cannot work (test/lib/run-all-guards.sh; none of it on a dry run, which executes nothing) ───────────────────────────────
# Before the lock, the work dir, the traps, the gate marker and any receipt exist, so a refusal leaves NOTHING behind: no lock note, no marker, no receipt, no temp dir.
#   exit 5  too little free disk on the volume holding TMPDIR or the repo (HMD_TEST_MIN_FREE_GB, default 5): a sweep writes real data, and the machine had just lost
#           1.6 GB to leftovers.
#   exit 6  the per-suite temp dir ($TMPDIR/hr.XXXX/s<N>) leaves fewer bytes than a unix socket path a suite builds needs (macOS caps one at 104). Sockets are never
#           moved to the shared /tmp to get room; the fix is a shorter TMPDIR. A headroom under HMD_TEST_SOCK_HEADROOM (60) only warns.
if [ "$DRY_RUN" -eq 0 ]; then
  if type hmd_test_disk_preflight >/dev/null 2>&1; then hmd_test_disk_preflight "$REPO" || exit 5; fi
  if type hmd_test_sock_preflight >/dev/null 2>&1; then hmd_test_sock_preflight "$REPO" "$GLOB_COUNT" || exit 6; fi
fi
# A dry run executes nothing and writes nothing, so it neither needs the lock nor may be refused by a sweep that holds it.
[ "$DRY_RUN" -eq 1 ] || _sweep_lock_acquire

# ── THE COMMIT THIS SWEEP STARTS ON ───────────────────────────────────────────────────────
# Read once, here, before the selection, the cache plan and every suite: it is the commit the sweep grades and the ONLY sha its receipt ever names. HEAD is read again where the receipt is written
# (SWEEP RECEIPT) and only COMPARED with this one. A commit that lands in between (a person, an agent, a hook) means the suites after it ran against another tree, and a receipt naming the NEW HEAD
# would hand a green to a commit nothing graded -- then anchor it (last-full-green.json) and archive it (full-green/) for release/ship.sh to trust. The tree the sweep starts on is the snapshot
# REPO INTEGRITY takes before the first suite (status-before.txt). Proof: test/run-all-head-moved.test.sh.
SWEEP_HEAD_START="$(git -C "$REPO" rev-parse HEAD 2>/dev/null || echo "")"
# _sweep_head_moved FROM TO -- 0 when HEAD going from FROM to TO is a move the sweep has to own up to, 1 when it is not: the same commit, or only commits that touch nothing but the paths this repo's
# OWN hooks write (bin/lib/hook-owned-path.sh, sourced above -- the rule release/ship.sh and the push gate apply to the same kind of commit: journal entries, ledger records). A hook auto-commits those on
# its own clock, in the middle of a sweep (2.4.9: a ledger checkpoint, and the whole receipt was refused for it), and no suite reads them, so the tree the suites ran against is the one the receipt names.
# It is judged commit by commit, never by the net diff of FROM..TO: a commit that touches a file and a later one that puts it back leave no net diff, and the suites in between ran against another
# tree. A merge is shown against each of its parents (-m), so what it brings in counts. Anything that cannot be told is a move: a HEAD that cannot be read, a TO that does not descend from FROM (history
# rewritten, another branch checked out), git failing, a path the allowlist does not name.
_sweep_head_moved() {
  local from="$1" to="$2" paths
  [ "$from" != "$to" ] || return 1
  [ -n "$from" ] && [ -n "$to" ] || return 0
  git -C "$REPO" merge-base --is-ancestor "$from" "$to" 2>/dev/null || return 0
  paths="$(git -C "$REPO" log -m --no-renames --name-only --format= "$from..$to" 2>/dev/null)" || return 0
  [ -n "$paths" ] || return 1
  printf '%s\n' "$paths" | grep -Ev "^${HMD_HOOK_OWNED_PATH_RE}\$" >/dev/null
  case $? in 1) return 1 ;; *) return 0 ;; esac
}

# ── INCREMENTAL SELECTION (--since-green) ─────────────────────────────────────────────────
# Narrows ALL to the suites a diff since the last green FULL sweep can affect, or leaves it whole and says why (an escalation is
# a normal outcome, never an error). The rules live in bin/lib/sweep-chain.sh, shared with the push gate that re-checks them.
SWEEP_KIND=full; [ -n "$FILTER" ] && SWEEP_KIND=filtered
ESC_REASON=""
INC_BASE_SHA=""; INC_HEAD_SHA=""; INC_NOW=0; INC_FILES=0; INC_SELECTED=0; INC_REASON=""
INC_MAX_FILES=0; INC_MAX_PCT=0; INC_MAX_DAYS=0; INC_MAX_COMMITS=0
# _list_suites FILE LABEL LIMIT -- the first LIMIT names in FILE (one per line) as "LABEL name", then how many more there are.
_list_suites() {
  local total
  total="$(wc -l < "$1" | tr -d ' ')"
  sed -n "1,${3}p" "$1" | sed "s/^/             $2 /"
  [ "$total" -le "$3" ] || echo "             ... and $((total - $3)) more"
}
_since_green_select() {
  local lib="$REPO/bin/lib/sweep-chain.sh" anchor="$RECEIPT_DIR/last-full-green.json"
  local head base dirty reason="" sel_work sel_reason nsel nfiles a_repo a_rc a_clean a_kind carried="" p
  local list_max=30                                  # how many suites a run prints; a dry run exists to read the list, so it prints all
  [ "$DRY_RUN" -eq 1 ] && list_max=100000
  if [ ! -r "$lib" ]; then
    echo "run-all: --since-green needs $lib (the selection policy shared with the push gate) -- not found" >&2; exit 2
  fi
  # shellcheck source=../bin/lib/sweep-chain.sh disable=SC1091  # the default run never opens sourced files; source= is for -x -P SCRIPTDIR
  . "$lib"
  head="$(git -C "$REPO" rev-parse HEAD 2>/dev/null)" || { echo "run-all: --since-green needs a git checkout" >&2; exit 2; }
  # The same "no uncommitted CODE" predicate as the receipt's tree_clean (_receipt_dirty_lines below): hook-owned paths and the
  # untracked receipts dir do not count. An incremental receipt must describe HEAD, so a dirty tree is refused, not graded.
  dirty="$(git -C "$REPO" status --porcelain=v1 --no-renames 2>/dev/null \
    | grep -Ev '^(\?\?|.M|M.|A.|.A) '"$HMD_HOOK_OWNED_PATH_RE"'$' | grep -Ev '^\?\? \.heimdall/(receipts/)?$' || true)"
  if [ -n "$dirty" ]; then
    echo "run-all: --since-green refused -- uncommitted changes in the working tree:" >&2
    printf '%s\n' "$dirty" | sed 's/^/  /' >&2
    echo "         an incremental receipt must describe HEAD. Commit (or stash) first, then re-run." >&2
    exit 2
  fi
  if [ ! -f "$anchor" ]; then
    reason="no green full sweep receipt to chain to (no $anchor)"
  elif ! jq -e . "$anchor" >/dev/null 2>&1; then
    reason="no green full sweep receipt to chain to ($anchor is not valid JSON)"
  else
    a_repo="$(jq -r '.repo // empty' "$anchor")"; base="$(jq -r '.head_sha // empty' "$anchor")"
    a_rc="$(jq -r 'if (.exit_code|type)=="number" then .exit_code else -1 end' "$anchor")"
    a_clean="$(jq -r '.tree_clean // false' "$anchor")"; a_kind="$(jq -r '.kind // "full"' "$anchor")"
    if [ "$a_repo" != "$RECEIPT_REPO_CANON" ] || [ -z "$base" ] || [ "$a_rc" != 0 ] || [ "$a_clean" != true ] || [ "$a_kind" != full ]; then
      reason="no green full sweep receipt to chain to ($anchor is not a green, clean FULL sweep of this repo)"
    fi
  fi
  INC_NOW="$(date +%s)"
  INC_MAX_FILES="$(hmd_sweep_tighten "${HMD_SWEEP_MAX_FILES:-}" "$HMD_SWEEP_LIMIT_FILES")"
  INC_MAX_PCT="$(hmd_sweep_tighten "${HMD_SWEEP_MAX_SELECTED_PCT:-}" "$HMD_SWEEP_LIMIT_SELECTED_PCT")"
  INC_MAX_DAYS="$(hmd_sweep_tighten "${HMD_SWEEP_MAX_BASE_DAYS:-}" "$HMD_SWEEP_LIMIT_BASE_DAYS")"
  INC_MAX_COMMITS="$(hmd_sweep_tighten "${HMD_SWEEP_MAX_BASE_COMMITS:-}" "$HMD_SWEEP_LIMIT_BASE_COMMITS")"
  if [ -z "$reason" ]; then
    reason="$(hmd_sweep_rules_violation "$REPO" "$base" "$head" "$INC_NOW" "$INC_MAX_FILES" "$INC_MAX_DAYS" "$INC_MAX_COMMITS")" || true
  fi
  if [ -z "$reason" ]; then
    sel_work="$(mktemp -d "${TMPDIR:-/tmp}/heimdall-select.XXXXXX")"
    # Reds of the previous run (of this repo) travel with the next incremental one until they pass.
    if [ -f "$RECEIPT_FILE" ] && [ "$(jq -r '.repo // empty' "$RECEIPT_FILE" 2>/dev/null)" = "$RECEIPT_REPO_CANON" ]; then
      jq -r '.non_green_suites[]?' "$RECEIPT_FILE" > "$sel_work/carried.txt" 2>/dev/null || true
      carried="$sel_work/carried.txt"
    fi
    sel_reason="$(hmd_sweep_select "$REPO" "$base" "$head" "$sel_work" "$carried")"
    nsel="$(wc -l < "$sel_work/selected.txt" | tr -d ' ')"
    nfiles="$(wc -l < "$sel_work/changed.txt" | tr -d ' ')"
    if [ $((nsel * 100)) -gt $((INC_MAX_PCT * GLOB_COUNT)) ]; then
      reason="${nsel} of the ${GLOB_COUNT} suites would be re-run, over the ${INC_MAX_PCT}% limit -- a change that wide is a full sweep"
      # Say what drove it, so a surprising escalation can be read off the run instead of re-derived: the reason and a sample of the selection.
      echo "incremental: HEAD ${head:0:12} vs the last green full sweep ${base:0:12} -> ${nsel} of ${GLOB_COUNT} suites would be selected"
      echo "             ${sel_reason}"
      _list_suites "$sel_work/selected.txt" "would select" "$list_max"
    else
      ALL=()
      while IFS= read -r p; do [ -n "$p" ] && ALL+=("$REPO/test/$p"); done < "$sel_work/selected.txt"
      SWEEP_KIND=incremental
      INC_BASE_SHA="$base"; INC_HEAD_SHA="$head"; INC_FILES="$nfiles"; INC_SELECTED="$nsel"; INC_REASON="$sel_reason"
      echo "incremental: HEAD ${head:0:12} vs the last green full sweep ${base:0:12} -> ${nsel} of ${GLOB_COUNT} suites selected"
      echo "             ${sel_reason}"
      _list_suites "$sel_work/selected.txt" select "$list_max"
    fi
    rm -rf "$sel_work"
  fi
  if [ "$SWEEP_KIND" != incremental ]; then
    ESC_REASON="$reason"
    echo "${YEL}${BLD}run-all: ESCALATED TO FULL SWEEP${OFF} -- ${reason}"
  fi
}
if [ "$SINCE_GREEN" -eq 1 ]; then
  _since_green_select
  DISCOVERED=${#ALL[@]}
fi

# ── PARTITION: live (skipped by default) vs runnable ───────────────────────────────────────
RUN=(); SKIP=(); SKIP_WHY=()
for s in ${ALL[@]+"${ALL[@]}"}; do
  why="$(live_reason "$s")"
  if [ -n "$why" ] && [ "$INCLUDE_LIVE" -eq 0 ]; then
    SKIP+=("$s"); SKIP_WHY+=("$why")
  else
    RUN+=("$s")
  fi
done
TO_RUN=${#RUN[@]}

if [ "$TO_RUN" -eq 0 ] && [ "$SWEEP_KIND" != incremental ]; then
  echo "${RED}${BLD}FATAL${OFF} every discovered suite was classified live — nothing would run." >&2
  exit 3
fi

# ── ORDER: failed-first, then slowest-first ────────────────────────────────────────────────
# See "Failed-first order and --fail-fast" at the top. The previous receipt of THIS repo is read once, here (the sweep lock is held, so nobody replaces it meanwhile): it orders the suites now,
# and the new receipt's suite_durations is merged over it at the end. A suite with no recorded duration sorts as the slowest of the rest: a new test is the likeliest to be red and the likeliest
# surprise. Nothing is dropped or doubled -- if the pass hands back any other number of suites than TO_RUN, the order is left as globbed and says so.
ORDER_MIN_S=3; TAB=$'\t'
PREV_RECEIPT=""
if command -v jq >/dev/null 2>&1 && [ -f "$RECEIPT_FILE" ] && [ "$(jq -r '.repo // empty' "$RECEIPT_FILE" 2>/dev/null)" = "$RECEIPT_REPO_CANON" ]; then
  PREV_RECEIPT="$(jq -c . "$RECEIPT_FILE" 2>/dev/null)" || PREV_RECEIPT=""
fi
# ── SUITE CACHE: which suites need to run at all (see "Suite cache" at the top) ─────────────────────────────────────────────
# Decided before the order, because only the suites that will run are ordered. HIT = a reusable green: not launched, a CACHED row, counted green; every other suite keeps its place in RUN. The ON
# switch is a full sweep of a clean, committed tree. _cache_store_green runs from the launch loop, _cache_note_result and _cache_epilogue from CLASSIFY RESULTS.
CACHE_ON=0; CACHE_WHY=""; CACHE_DIR=""; CACHE_SALT=""; CACHE_PY=""; CACHE_HEAD=""; CACHE_TMP=""; CACHE_JSON=""; CACHE_COMPOSE_ERR=""
CACHED=(); _CACHE_NEWRUN=(); UNSOUND=(); FULL_EQ=false; n_cached=0; CACHED_ASSERT=0; N_MISSES=0; N_FLAKYLAST=0; N_AUDIT=0; N_FORCED=0; N_AUDITED_RAN=0; N_FRESH=0; CACHE_STORE_FAIL=0; n_unsound=0; AMEND_FROM=""
_sha256_file() { { sha256sum "$1" 2>/dev/null || shasum -a 256 "$1" 2>/dev/null; } | awk 'NR == 1 { print $1 }'; }
# _cache_plan -- fills CACHED, narrows RUN/TO_RUN to the suites that must launch and returns 0; returns 1 with CACHE_WHY when the cache cannot be used (RUN is untouched then)
_cache_plan() {
  local engine="$REPO/bin/heimdall-suite-closure" lib="$REPO/bin/lib/suite-cache.sh" dirty s name csha now seed err hit budget dur _ap verdict i
  if [ "$SWEEP_KIND" != full ]; then CACHE_WHY="a ${SWEEP_KIND} sweep runs exactly the suites it selected"; return 1; fi
  if [ ! -x "$engine" ] || [ ! -r "$lib" ]; then CACHE_WHY="bin/heimdall-suite-closure or bin/lib/suite-cache.sh is missing in this repo"; return 1; fi
  command -v jq >/dev/null 2>&1 || { CACHE_WHY="jq is not installed"; return 1; }
  dirty="$(git -C "$REPO" status --porcelain=v1 --no-renames 2>/dev/null \
    | grep -Ev '^(\?\?|.M|M.|A.|.A) '"$HMD_HOOK_OWNED_PATH_RE"'$' | grep -Ev '^\?\? \.heimdall/(receipts/)?$' | head -n 3 | cut -c4- | paste -sd, -)"
  if [ -n "$dirty" ]; then CACHE_WHY="uncommitted changes in the working tree (${dirty}): a closure hash describes a commit"; return 1; fi
  CACHE_HEAD="$(git -C "$REPO" rev-parse HEAD 2>/dev/null)" || { CACHE_WHY="not a git checkout"; return 1; }
  # shellcheck source=../bin/lib/suite-cache.sh disable=SC1091  # the default run never opens sourced files; source= is for -x -P SCRIPTDIR
  . "$lib" || { CACHE_WHY="cannot read bin/lib/suite-cache.sh"; return 1; }
  CACHE_TMP="$(mktemp -d "${TMPDIR:-/tmp}/heimdall-cache.XXXXXX")" || { CACHE_WHY="mktemp failed"; return 1; }
  err="$CACHE_TMP/engine.err"
  CACHE_SALT="$("$engine" salt --repo "$REPO" 2>"$err")" || { CACHE_WHY="the closure engine failed: $(head -n 1 "$err")"; return 1; }
  # the python3 behind that salt, recorded in the receipt so a later refusal can name it (informational: verify-receipt never takes it on trust)
  CACHE_PY="$(python3 -I -S -c 'import platform; print(platform.python_version())' 2>/dev/null)" || CACHE_PY=""
  "$engine" hash-all --repo "$REPO" >"$CACHE_TMP/closures.tsv" 2>"$err" || { CACHE_WHY="the closure engine failed: $(head -n 1 "$err")"; return 1; }
  CACHE_DIR="$(suite_cache_dir "$REPO")" || { CACHE_WHY="no cache directory"; return 1; }
  now="$(date +%s)"
  : > "$CACHE_TMP/hits.txt"; : > "$CACHE_TMP/miss.txt"; : > "$CACHE_TMP/reasons.txt"; : > "$CACHE_TMP/forced.txt"; : > "$CACHE_TMP/audit.txt"; : > "$CACHE_TMP/stored.txt"; : > "$CACHE_TMP/hitfacts.tsv"; : > "$CACHE_TMP/flakylast.txt"
  if [ "$FAILED_ONLY" -eq 1 ] && [ -n "$PREV_RECEIPT" ]; then
    printf '%s' "$PREV_RECEIPT" | jq -r '(.non_green_suites // [])[]' > "$CACHE_TMP/forced.txt" 2>/dev/null || : > "$CACHE_TMP/forced.txt"
    AMEND_FROM="$(_sha256_file "$RECEIPT_FILE")"
  fi
  for s in ${RUN[@]+"${RUN[@]}"}; do
    name="${s##*/}"
    [ -z "$(live_reason "$s")" ] || continue                       # a live suite is never cached: it always runs
    if [ "$COLD" -eq 1 ]; then printf '%s\n' "$name" >> "$CACHE_TMP/miss.txt"; continue; fi
    csha="$(awk -F'\t' -v p="test/$name" '$1 == p { print $2; exit }' "$CACHE_TMP/closures.tsv")"
    if [ -z "$csha" ]; then
      printf '%s\t%s\n' "$name" "not tracked by git: there is no closure to bind a result to" >> "$CACHE_TMP/reasons.txt"; printf '%s\n' "$name" >> "$CACHE_TMP/miss.txt"; continue
    fi
    if hit="$(suite_cache_lookup "$CACHE_DIR" "$name" "$csha" "$CACHE_SALT" "${HMD_SUITE_CACHE_MAX_DAYS:-}" "$now" 2>/dev/null)"; then
      printf '%s\n' "$name" >> "$CACHE_TMP/hits.txt"
    else
      printf '%s\t%s\n' "$name" "${hit#MISS }" >> "$CACHE_TMP/reasons.txt"; printf '%s\n' "$name" >> "$CACHE_TMP/miss.txt"
      case "$hit" in "MISS $SUITE_CACHE_FLAKY_REASON"*) printf '%s\n' "$name" >> "$CACHE_TMP/flakylast.txt" ;; esac   # a green only the flaky mark keeps from being a HIT
    fi
  done
  if [ -s "$CACHE_TMP/hits.txt" ]; then
    # one jq over every hit: what each entry recorded. A result that took longer than the budget the suite would run under NOW is not reusable (a budget edit does not change the salt).
    awk -v d="$CACHE_DIR" '{ print d "/" $0 ".json" }' "$CACHE_TMP/hits.txt" \
      | xargs jq -r '[.suite, (.duration_s | floor | tostring), (.assertions_passed | tostring)] | @tsv' > "$CACHE_TMP/hitfacts.tsv" 2>/dev/null || : > "$CACHE_TMP/hitfacts.tsv"
    : > "$CACHE_TMP/hits2.txt"
    while IFS="$TAB" read -r name dur _ap; do
      budget="$(suite_timeout "$REPO/test/$name")"
      if [ "$dur" -gt "$budget" ] 2>/dev/null; then
        printf '%s\t%s\n' "$name" "recorded ${dur}s is over the budget of ${budget}s" >> "$CACHE_TMP/reasons.txt"; printf '%s\n' "$name" >> "$CACHE_TMP/miss.txt"
      else
        printf '%s\n' "$name" >> "$CACHE_TMP/hits2.txt"
      fi
    done < "$CACHE_TMP/hitfacts.tsv"
    mv "$CACHE_TMP/hits2.txt" "$CACHE_TMP/hits.txt"
  fi
  # the audit: max(20, 10%) of the hits are re-run anyway, in --failed too, so the receipt verifies (verify-receipt asks for exactly this rule). A suite --failed forces to run ran fresh: it is not a hit in
  # the receipt's accounting, so it is left out of the pool the sample is drawn from. A pick that fails audits every hit of the pool: never fewer than asked.
  awk -v frc="$CACHE_TMP/forced.txt" 'BEGIN { while ((getline l < frc) > 0) F[l] = 1 } !($1 in F)' "$CACHE_TMP/hits.txt" > "$CACHE_TMP/auditpool.txt"
  if [ -s "$CACHE_TMP/auditpool.txt" ]; then
    seed="$(suite_cache_audit_seed "$CACHE_HEAD" "$CACHE_SALT" 2>/dev/null)" || seed=""
    suite_cache_audit_pick "$seed" "$CACHE_TMP/auditpool.txt" > "$CACHE_TMP/audit.txt" 2>/dev/null || cp "$CACHE_TMP/auditpool.txt" "$CACHE_TMP/audit.txt"
  fi
  for s in ${RUN[@]+"${RUN[@]}"}; do printf '%s\n' "${s##*/}"; done > "$CACHE_TMP/runnames.txt"
  awk -v hits="$CACHE_TMP/hits.txt" -v aud="$CACHE_TMP/audit.txt" -v frc="$CACHE_TMP/forced.txt" '
      BEGIN { while ((getline l < hits) > 0) H[l] = 1; while ((getline l < aud) > 0) A[l] = 1; while ((getline l < frc) > 0) F[l] = 1 }
      { print ((($1 in H) && !($1 in A) && !($1 in F)) ? "C" : "R"), $1 }' "$CACHE_TMP/runnames.txt" > "$CACHE_TMP/decisions.txt"
  CACHED=(); _CACHE_NEWRUN=(); i=0
  while read -r verdict name; do
    s="${RUN[$i]}"; i=$((i + 1))
    if [ "$verdict" = C ]; then CACHED+=("$name"); else _CACHE_NEWRUN+=("$s"); fi
  done < "$CACHE_TMP/decisions.txt"
  RUN=(${_CACHE_NEWRUN[@]+"${_CACHE_NEWRUN[@]}"}); TO_RUN=${#RUN[@]}; n_cached=${#CACHED[@]}
  N_MISSES="$(grep -c . "$CACHE_TMP/miss.txt" || true)"; N_AUDIT="$(grep -c . "$CACHE_TMP/audit.txt" || true)"; N_FLAKYLAST="$(grep -c . "$CACHE_TMP/flakylast.txt" || true)"
  N_FORCED="$(awk 'NR == FNR { f[$1] = 1; next } ($1 in f) { n++ } END { print n + 0 }' "$CACHE_TMP/forced.txt" "$CACHE_TMP/runnames.txt")"
  CACHED_ASSERT="$(printf '%s\n' ${CACHED[@]+"${CACHED[@]}"} | awk -F'\t' 'NR == FNR { c[$1] = 1; next } ($1 in c) { n += $3 } END { print n + 0 }' - "$CACHE_TMP/hitfacts.tsv")"
  return 0
}
# _cache_store_green IDX [flaky] -- suite IDX just finished and PROG_* describe its verdict: in the parallel phase, or, for a red under load, its solo re-run (_solo_retry calls this too, with `flaky`). A clean green goes
# into the cache NOW, so a run that is stopped or goes red later keeps it. A red is never stored. `flaky` adds flaky_under_load:true: valid for this sweep's receipt, never served by a lookup (the next sweep re-runs the suite).
_cache_store_green() {
  local i="$1" flaky=false name csha dur body
  [ "${2:-}" != flaky ] || flaky=true
  [ "$PROG_STATUS" = PASS ] || return 0
  name="${RUN[$i]##*/}"
  [ -z "$(live_reason "${RUN[$i]}")" ] || return 0
  csha="$(awk -F'\t' -v p="test/$name" '$1 == p { print $2; exit }' "$CACHE_TMP/closures.tsv")"
  [ -n "$csha" ] || return 0
  dur="$(cat "$WORK/$i.dur" 2>/dev/null || echo 0)"
  body="$(jq -nc --arg suite "$name" --arg closure "$csha" --arg salt "$CACHE_SALT" --argjson p "$PROG_P" --argjson dur "$dur" --arg at "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" --arg head "$CACHE_HEAD" --argjson flaky "$flaky" \
    '{suite:$suite, closure_sha:$closure, salt:$salt, exit_code:0, assertions_passed:$p, assertions_failed:0, live_reason:"", tree_integrity_violations:0, finished_at:$at, ran_at_head:$head, duration_s:$dur} + (if $flaky then {flaky_under_load:true} else {} end)' 2>/dev/null)" || return 0
  if suite_cache_store "$CACHE_DIR" "$name" "$body" 2>>"$CACHE_TMP/store.err"; then printf '%s\n' "$name" >> "$CACHE_TMP/stored.txt"; else CACHE_STORE_FAIL=$((CACHE_STORE_FAIL + 1)); fi
  return 0
}
# _cache_note_result IDX NAME STATUS -- CLASSIFY RESULTS: what the cache keeps of a suite that ran. A clean green is already stored (_cache_store_green), and so is a red under load that passed ALONE
# (FLAKY-UNDER-LOAD, stored by _solo_retry: its solo run is the verdict). A suite that is not a green forgets its older entry, and so does a flake whose solo green could not be stored. An AUDITED suite
# that is red for good (not FLAKY-UNDER-LOAD: that one passed alone) although its closure had not changed is CLOSURE UNSOUND.
_cache_note_result() {
  local i="$1" name="$2" status="$3" flaky=0 f
  if grep -Fxq -- "$name" "$CACHE_TMP/audit.txt" 2>/dev/null; then N_AUDITED_RAN=$((N_AUDITED_RAN + 1)); fi
  for f in ${FLAKY_IDX[@]+"${FLAKY_IDX[@]}"}; do [ "$f" = "$i" ] && flaky=1; done
  if [ "$status" = PASS ]; then
    [ "$flaky" -eq 0 ] && return 0
    grep -Fxq -- "$name" "$CACHE_TMP/stored.txt" 2>/dev/null && return 0
  fi
  [ -z "$(live_reason "${RUN[$i]}")" ] || return 0
  suite_cache_invalidate "$CACHE_DIR" "$name" 2>/dev/null || true
  if [ "$flaky" -eq 0 ] && grep -Fxq -- "$name" "$CACHE_TMP/audit.txt" 2>/dev/null; then UNSOUND+=("$name"); fi
  return 0
}
# _cache_epilogue -- after CLASSIFY RESULTS: drop what a moved tree cannot vouch for, purge on CLOSURE UNSOUND, build the receipt's cache block from the entries on disk, add the CACHED table rows
_cache_epilogue() {
  local name cold=false
  if [ "$n_treeviol" -gt 0 ] || _sweep_head_moved "$CACHE_HEAD" "$(git -C "$REPO" rev-parse HEAD 2>/dev/null)"; then
    # the tree (or HEAD) moved under the run: what it stored may describe something else, so none of it is kept. Commits that touch only the hooks' own journal and ledger records are no move
    # (_sweep_head_moved): without that, one auto-commit mid-sweep drops every green this run stored and the receipt is not full-equivalent
    while IFS= read -r name; do [ -z "$name" ] || suite_cache_invalidate "$CACHE_DIR" "$name" 2>/dev/null || true; done < "$CACHE_TMP/stored.txt"
    : > "$CACHE_TMP/stored.txt"
  fi
  if [ "${#UNSOUND[@]}" -gt 0 ]; then suite_cache_purge "$CACHE_DIR" 2>/dev/null || true; : > "$CACHE_TMP/stored.txt"; fi
  N_FRESH=$((TO_RUN - n_refused - n_notrun))
  # nothing served from the cache and nothing audited: every suite ran in this sweep, which is what cold means (so the first sweep after a salt change is cold without a flag)
  if [ "$COLD" -eq 1 ] || { [ "$n_cached" -eq 0 ] && [ "$N_AUDITED_RAN" -eq 0 ]; }; then cold=true; fi
  if [ "${#UNSOUND[@]}" -gt 0 ]; then : > "$CACHE_TMP/green.txt"
  else { printf '%s\n' ${CACHED[@]+"${CACHED[@]}"}; cat "$CACHE_TMP/stored.txt"; } | grep . | LC_ALL=C sort -u > "$CACHE_TMP/green.txt"
  fi
  CACHE_JSON="$(suite_cache_compose_receipt "$CACHE_DIR" "$CACHE_SALT" "$(date +%s)" "$cold" "$N_FRESH" "$n_cached" "$N_AUDITED_RAN" "$CACHE_TMP/green.txt" 2>"$CACHE_TMP/compose.err")" || CACHE_JSON=""
  [ -z "$CACHE_JSON" ] || [ -z "$CACHE_PY" ] || CACHE_JSON="$(printf '%s' "$CACHE_JSON" | jq -c --arg v "$CACHE_PY" '. + {python_version: $v}')"
  if [ -z "$CACHE_JSON" ]; then
    CACHE_COMPOSE_ERR="$(head -n 1 "$CACHE_TMP/compose.err" | sed 's/^suite-cache: //')"
    echo "${YEL}cache: the receipt's cache block could not be built (${CACHE_COMPOSE_ERR:-no reason given}) -- the receipt will not verify${OFF}" >&2
  elif [ "${#UNSOUND[@]}" -gt 0 ]; then
    CACHE_JSON="$(printf '%s' "$CACHE_JSON" | jq -c --argjson u "$(printf '%s\n' "${UNSOUND[@]}" | jq -R . | jq -sc .)" '. + {unsound: $u}')"
  fi
  printf '%s\n' ${CACHED[@]+"${CACHED[@]}"} | awk -F'\t' 'NR == FNR { c[$1] = 1; next } ($1 in c) { print "CACHED|" $1 "|" $3 "|0|-|-" }' - "$CACHE_TMP/hitfacts.tsv" > "$CACHE_TMP/cachedrows.txt"
  while IFS= read -r name; do [ -z "$name" ] || ROWS+=("$name"); done < "$CACHE_TMP/cachedrows.txt"
}
# _flakylast_list -- the suites this sweep re-ran only because the cache would not serve them (flaky last time: CACHE_TMP/flakylast.txt, filled by the plan), each with how its re-run went: "flaky again" (red in
# the parallel run, green alone: it is in FLAKY), "clean this time" (a PASS row), else "not green" (red, timed out, never started)
_flakylast_list() {
  local name tag x row out=""
  while IFS= read -r name; do
    tag="not green"
    for row in ${ROWS[@]+"${ROWS[@]}"}; do case "$row" in "PASS|$name|"*) tag="clean this time" ;; esac; done
    for x in ${FLAKY[@]+"${FLAKY[@]}"}; do [ "${x##*/}" != "$name" ] || tag="flaky again"; done
    out="${out:+$out, }$name ($tag)"
  done < "$CACHE_TMP/flakylast.txt"
  printf '%s' "$out"
}
if [ "$NO_CACHE" -eq 1 ]; then CACHE_WHY="--no-cache"
elif _cache_plan; then CACHE_ON=1
fi
if [ "$CACHE_ON" -eq 0 ]; then
  [ -z "$CACHE_TMP" ] || { rm -rf "$CACHE_TMP"; CACHE_TMP=""; }
  echo "cache: off -- ${CACHE_WHY}"
  if [ "$FAILED_ONLY" -eq 1 ]; then echo "run-all: --failed needs the suite cache, which is off: ${CACHE_WHY}" >&2; exit 2; fi
else
  _cache_lim=25; [ "$DRY_RUN" -eq 1 ] && _cache_lim=100000
  if [ "$COLD" -eq 1 ]; then
    echo "cache: cold -- all ${TO_RUN} suites run and every green is stored; nothing is served from the cache (salt ${CACHE_SALT:0:12})"
  else
    echo "cache: on -- ${n_cached} of $((TO_RUN + n_cached)) suites served from the cache, ${TO_RUN} to run (${N_MISSES} changed or new, ${N_AUDIT} audited, ${N_FORCED} forced) (salt ${CACHE_SALT:0:12})"
    [ "$N_FLAKYLAST" -eq 0 ] || echo "cache: re-running ${N_FLAKYLAST} suite$([ "$N_FLAKYLAST" -eq 1 ] || echo s) flaky last time (red under load, green alone: a solo green is never served from the cache): $(paste -sd' ' "$CACHE_TMP/flakylast.txt")"
  fi
  if [ "$FAILED_ONLY" -eq 1 ]; then
    echo "failed-first: ${N_FORCED} suite(s) the last receipt had non-green, ${N_MISSES} with no valid cache entry, then the audit sample (${N_AUDIT}) as in any sweep: one command, and the receipt is gate-grade"
    [ -n "$PREV_RECEIPT" ] || echo "              (there is no previous receipt of this repo to amend: only the suites without a valid cache entry run)"
  fi
  awk -F'\t' -v lim="$_cache_lim" '$2 != "no entry" { n++; if (n <= lim) printf "             cache miss  %s: %s\n", $1, $2 } END { if (n > lim) printf "             ... and %d more\n", n - lim }' "$CACHE_TMP/reasons.txt"
fi
# ── ORDER (continued): failed-first, then changed-closure, then slowest-first. A cached run orders even without a previous receipt: the suites the cache could not vouch for start first. ──
if { [ -n "$PREV_RECEIPT" ] || [ "$CACHE_ON" -eq 1 ]; } && [ "$TO_RUN" -gt 1 ]; then
  ORDER_TSV="$( { printf '%s' "$PREV_RECEIPT" | jq -r '((.not_run_suites // []) as $nr | (.non_green_suites // [])[] | select(. as $s | $nr | index($s) | not) | "R\t\(.)"),
                                                       ((.suite_durations // {}) | to_entries[] | "D\t\(.key)\t\(.value)")' 2>/dev/null
                  [ "$CACHE_ON" -eq 0 ] || awk '{ print "M\t" $0 }' "$CACHE_TMP/miss.txt"
                  i=0; for s in "${RUN[@]}"; do printf 'S\t%s\t%s\n' "$i" "${s##*/}"; i=$((i + 1)); done
                } | awk -F"$TAB" -v min="$ORDER_MIN_S" '
                    $1 == "R" { red[$2] = ++nred; next }
                    $1 == "M" { miss[$2] = 1; next }
                    $1 == "D" { dur[$2] = $3 + 0; next }
                    $1 == "S" {
                      name = $3
                      if (name in red) { cls = 0; key = red[name] }
                      else if (name in miss) { cls = 1; key = (name in dur) ? -dur[name] : 0 }
                      else if (!(name in dur)) { cls = 2; key = 0 }
                      else if (dur[name] >= min) { cls = 3; key = -dur[name] }
                      else { cls = 4; key = 0 }
                      printf "%d\t%d\t%d\n", cls, key, $2
                    }' | sort -t "$TAB" -k1,1n -k2,2n -k3,3n )"
  if [ "$(printf '%s\n' "$ORDER_TSV" | grep -c .)" -eq "$TO_RUN" ]; then
    NEWRUN=()
    for i in $(printf '%s\n' "$ORDER_TSV" | cut -f3); do NEWRUN+=("${RUN[$i]}"); done
    RUN=("${NEWRUN[@]}")
    printf '%s\n' "$ORDER_TSV" | awk -F"$TAB" -v min="$ORDER_MIN_S" '{ c[$1]++ } END {
      if (c[1] > 0) printf "order: %d failed last time first, %d with a changed or new closure next, %d with no duration yet, %d slowest-first (%ds or more), then %d in glob order\n", c[0], c[1], c[2], c[3], min, c[4]
      else printf "order: %d failed last time first, %d with no duration yet, %d slowest-first (%ds or more), then %d in glob order\n", c[0], c[2], c[3], min, c[4] }'
  else
    echo "order: left as globbed (the ordering pass handed back the wrong number of suites)"
  fi
fi

# ── DRY RUN: the plan, then stop ─────────────────────────────────────────────────────────
# Before WORK, the traps, the gate marker, the snapshots and the receipts exist: nothing below this point has happened. An incremental
# selection printed its own reason and list above; a full one lists its first suites here.
if [ "$DRY_RUN" -eq 1 ]; then
  _dry_cache=""; [ "$CACHE_ON" -eq 1 ] && _dry_cache=", ${n_cached} more served from the cache"
  echo "dry run: ${TO_RUN} suite(s) would run (${SWEEP_KIND})${_dry_cache}; ${#SKIP[@]} skipped as live. Nothing was executed; no receipt, lock or sweep marker was written."
  if [ "$SWEEP_KIND" != incremental ] && [ "$TO_RUN" -gt 0 ]; then
    printf '%s\n' "${RUN[@]}" | sed 's#.*/#             would run #' | sed -n '1,30p'
    [ "$TO_RUN" -le 30 ] || echo "             ... and $((TO_RUN - 30)) more"
  fi
  [ -z "$CACHE_TMP" ] || rm -rf "$CACHE_TMP"
  exit 0
fi

WORK="$(mktemp -d -t heimdall-run-all.XXXXXX)"

# ── PUBLISH THAT A GATE IS IN FLIGHT ─────────────────────────────────────────────────
# CLAUDE.md requires this sweep to grade a FROZEN tree — "a verdict over a moving tree is
# not a verdict" — but nothing in the repo announced that a sweep was running, so the
# things that can move the tree had no way to know. bin/heimdall-wip-commit, the
# edit-count checkpointer wired into the PreToolUse hook, duly committed three in-progress
# files during a real 337-suite run, moving HEAD and the index under the suites that read
# git state. This marker is the missing signal, and heimdall-wip-commit is its first
# reader (it withholds the commit and keeps counting).
#
# The pid is in the file so a reader can check LIVENESS: a sweep killed with SIGKILL never
# reaches the trap below, and a stale marker that silently disabled checkpointing forever
# would be worse than the race it prevents. It lives under HEIMDALL_HOME, never in the
# repo, because a marker inside the tree would itself be tree movement.
GATE_MARKER="${HEIMDALL_HOME:-$HOME/.heimdall}/.gate-in-flight"
# Do not steal a LIVE parent's claim: if a marker already names a running process, that
# sweep owns the freeze and this (nested) run must not overwrite it with its own pid —
# otherwise the parent's own release check would find a foreign pid and leave the marker
# behind forever. A marker naming a dead pid is stale and is taken over.
_gate_marker_claim() {
  local held
  mkdir -p "$(dirname "$GATE_MARKER")" 2>/dev/null || return 0
  if [ -f "$GATE_MARKER" ]; then
    held="$(cat "$GATE_MARKER" 2>/dev/null)"
    case "$held" in
      ''|*[!0-9]*) ;;
      *) kill -0 "$held" 2>/dev/null && return 0 ;;
    esac
  fi
  # Line 1 the pid (liveness), line 2 the repo being graded (scope). Without the repo a
  # sweep here would freeze checkpointing in every unrelated repo on the machine — which
  # is exactly how the first version of this marker turned heimdall-wip-commit.test.sh RED
  # from inside the sweep, since that suite drives the checkpointer in its own temp repo.
  printf '%s\n%s\n' "$$" "$(git rev-parse --show-toplevel 2>/dev/null || pwd)" > "$GATE_MARKER" 2>/dev/null || true
}
_gate_marker_claim

# OWNERSHIP-CHECKED REMOVAL. Some suites invoke this runner again with --filter, and a
# nested run that blindly deleted the marker on exit would un-freeze the OUTER sweep while
# it was still grading — reintroducing exactly the race the marker exists to close, in the
# one situation hardest to notice. The marker is only removed by the process whose pid it
# names, so a nested run leaves its parent's claim standing.
# shellcheck disable=SC2329  # runs from cleanup(), which the EXIT trap below invokes; shellcheck does not follow trap handlers
_gate_marker_release() {
  [ -f "$GATE_MARKER" ] || return 0
  [ "$(sed -n '1p' "$GATE_MARKER" 2>/dev/null)" = "$$" ] || return 0
  rm -f "$GATE_MARKER" 2>/dev/null || true
}
# shellcheck disable=SC2329  # invoked by the EXIT trap below; shellcheck does not follow trap handlers
cleanup() {
  rm -rf "$WORK" ${CACHE_TMP:+"$CACHE_TMP"}; _gate_marker_release
  # The per-suite temp root (test/lib/run-all-guards.sh). run_one removes each suite's own dir right after the suite; this is the net
  # for an aborted sweep (INT/TERM mid-suite): whatever a still-dying suite left, writable or not, goes too.
  if [ -n "${TMP_ROOT:-}" ] && [ -d "$TMP_ROOT" ] && [ ! -L "$TMP_ROOT" ]; then
    chmod -R u+rwX "$TMP_ROOT" 2>/dev/null
    rm -rf "$TMP_ROOT" 2>/dev/null || { sleep 0.3; rm -rf "$TMP_ROOT" 2>/dev/null; }
  fi
  # The lock itself is the kernel's (it goes when this process does); only the owner NOTE is ours to retire, so a later refusal
  # never names a finished sweep. Only when it is still our own note -- a refused second run must not blank the holder's.
  if [ "$(sed -n 's/^pid=//p' "$SWEEP_LOCK_FILE" 2>/dev/null)" = "$$" ]; then : > "$SWEEP_LOCK_FILE" 2>/dev/null || true; fi
}

# INT/TERM MUST END THE RUN. This used to be `trap cleanup EXIT INT TERM`, and a trap handler
# that does not `exit` stops nothing: bash ran cleanup (rm -rf "$WORK") and RESUMED the script
# where the signal landed. A sweep sent TERM therefore deleted its own work dir and kept going
# -- every later suite failed to open its capture file ("No such file or directory"), was
# classified `0s ? passed, ? failed`, the re-run-reds phase repeated that for all of them, and
# the corpse ended "RUN RED -- 434 suite(s) not green" in 147s with a bogus sweep receipt and
# output interleaved into the log of the replacement sweep the operator had started
# (2026-10-02: `pkill -f test/run-all.sh`, then a fresh sweep). Now the handler stops
# everything this sweep started and exits 128+signal; `exit` fires the EXIT trap, so cleanup
# runs exactly once. Suites run in their OWN process group (timeout_run's setpgrp), so a
# signal to the runner never reaches them by itself -- the parent->child links are the only
# handle on what is still in flight. Proof: test/run-all-signal.test.sh.
# shellcheck disable=SC2329  # runs from _abort_sweep, which the INT/TERM traps below invoke
_descendants() {
  local c
  for c in $(pgrep -P "$1" 2>/dev/null); do
    printf '%s\n' "$c"
    _descendants "$c"
  done
}
# shellcheck disable=SC2329  # invoked by the INT/TERM traps below; shellcheck does not follow trap handlers
_abort_sweep() {
  local p
  for p in $(_descendants "$$"); do kill -TERM "$p" 2>/dev/null; done
  exit "$1"
}
trap cleanup EXIT
trap '_abort_sweep 130' INT
trap '_abort_sweep 143' TERM

# ── KEEP THE MACHINE AWAKE (macOS) ────────────────────────────────────────────────────────
# A sweep runs for up to an hour, and a Mac that idles to sleep mid-run stalls every suite (timeouts, a red that is only the clock). `caffeinate -i -w <pid>` holds the idle-sleep assertion for exactly
# as long as this runner lives and drops it when the runner exits, however it exits (SIGKILL included), so there is nothing to clean up; the INT/TERM handler above stops it with the other descendants.
# Not on a dry run (it sweeps nothing: that exited above). Output goes nowhere, so a caller capturing ours never waits on it, and fd 9 (the sweep lock) is closed for it as for every suite.
# HMD_NO_CAFFEINATE=1 opts out. Without caffeinate (Linux, a stripped PATH) nothing happens and nothing is printed.
if [ "${HMD_NO_CAFFEINATE:-}" != 1 ] && [ "$(uname -s 2>/dev/null)" = Darwin ] && command -v caffeinate >/dev/null 2>&1; then
  caffeinate -i -w "$$" >/dev/null 2>&1 9>&- &
  echo "keep-awake: caffeinate -i -w $$ (the Mac cannot idle to sleep while this sweep runs; released when it exits)"
fi

# ── PYTHON3 PIN (test harness only) ───────────────────────────────────────────────────────
# On a box where python3 is a pyenv shim every call costs 0.3-0.8 s under load against 0.05 s for the
# interpreter, and the suites make thousands of calls -- that tax was most of the wall clock of the
# app-relay / companion-push / controls suites. Resolve the real interpreter ONCE here and put a one-line
# exec wrapper first on PATH, which every suite spawned below inherits. Only when python3 resolves to
# something other than the interpreter; HMD_TEST_NO_PY_PIN=1 opts out. The wrapper dir lives under $WORK, so
# the EXIT trap above removes it with everything else this run created. test/lib/py-pin.sh holds the logic
# and the reasoning; nothing under bin/ or install.sh reads any of it. A copy of this script run without that
# file next to it (the throwaway fixture repos of the test/run-all-*.test.sh suites) runs unpinned and says
# so. Printed straight after the banner so the run header always states which interpreter the suites get.
# Proof: test/run-all-python-pin.test.sh.
# shellcheck source=lib/py-pin.sh disable=SC1091  # the default run never opens sourced files; source= is for -x -P SCRIPTDIR
if [ -r "$SELF_DIR/lib/py-pin.sh" ] && . "$SELF_DIR/lib/py-pin.sh"; then
  hmd_test_pin_python3 "$WORK/pybin"
else
  HMD_PY_PIN_NOTE="off (test/lib/py-pin.sh not found next to run-all.sh)"
fi
echo "python3 pin: $HMD_PY_PIN_NOTE"

# ── SESSION-LOGIN STORE (test harness only) ──────────────────────────────────────────────
# Since 2.4.8 a relay client saves its session login on every bind; the default store on macOS is the
# login Keychain. A suite that forgets to sandbox it writes test logins into the operator's real Keychain.
# (Under a throwaway HOME -- `env -i HOME=...` drops this export -- bin/lib/hmd_session_login.py finds no
# keychain by itself and uses the 0600 file, never asking macOS to store into one that is not there; that
# once opened a "Keychain Not Found" dialog mid-sweep, 2026-10-19. The real HOME is what this export guards.)
# Every suite therefore inherits the 0600-file store unless the caller set one explicitly; a case that
# tests the Keychain path sets HMD_SESSION_LOGIN_STORE itself.
export HMD_SESSION_LOGIN_STORE="${HMD_SESSION_LOGIN_STORE:-file}"
echo "session-login store: $HMD_SESSION_LOGIN_STORE"
# Scrub active host-session backend vars when run-all.sh is launched from inside
# agy / codex / cursor-cli / grok or a supervised hmd shell so suites test default
# behavior cleanly unless the suite itself sets those variables.
unset HMD_BACKEND HMD_EXEC_BACKEND HMD_SUPERVISED HMD_SUPERVISED_BACKEND \
  HMD_LAUNCHER_PID HMD_LAUNCHER_START_HMD HMD_RESTART_DIR HMD_RESTART_TTY \
  ANTIGRAVITY_AGENT ANTIGRAVITY_CONVERSATION_ID ANTIGRAVITY_PROJECT_ID ANTIGRAVITY_TRAJECTORY_ID \
  HEIMDALL_AGY_PREAMBLE_FILE 2>/dev/null || true
# Harness-detection markers the code branches on ("running inside harness X"). A sweep started from a
# Claude Code / codex / grok session inherits them and suites change behavior (agy-harness and
# agy-quota-continue each had to unset them locally). Scrubbed once, here, before any suite launches, so
# every suite starts harness-neutral; a suite that needs one sets it itself. Credentials and tuning vars
# (CLAUDE_CODE_OAUTH_TOKEN, *_API_KEY, *_BIN, CLAUDE_CODE_AUTO_COMPACT_WINDOW...) are NOT in the list.
HARNESS_ENV_VARS="CLAUDECODE CLAUDE_CODE_CHILD_SESSION CLAUDE_CODE_ENTRYPOINT CLAUDE_CODE_SESSION_ID CLAUDE_CODE_EXECPATH
  CODEX_CI CODEX_THREAD_ID GROK_CLI GROK_SESSION_ID CURSOR_SESSION_ID CURSOR_TRACE_ID
  HMD_RESUME_SESSION_ID HMD_RESTART_COUNT HMD_RESTARTED_FROM HMD_RELAUNCHED HMD_RESTART_DIR HMD_AUTO_RESTART HMD_RESTART_FALLBACK HEIMDALL_NO_INTRO"
# The HMD_RESTART*/HMD_RESUME_SESSION_ID/HMD_RELAUNCHED/HEIMDALL_NO_INTRO group is what the supervised launcher exports into a RESTARTED
# session (_hmd_sv_relaunch, bin/lib/hmd_supervise.sh): a sweep started from a Claude Code session hmd restarted once carried
# HMD_RESUME_SESSION_ID=<that session>, and every fake launcher in the suites read it as "I am a relaunch" (agy-harness 7d printed
# RELAUNCHED:<live session id> and exited). The same sweep carried HEIMDALL_NO_INTRO=1, the switch that turns the TTY narration and the
# cold-run onboarding off, so install-stranger, telemetry-run, update-prompt and launch-flow-integration never saw the intro they assert on
# (2026-12-05). It is also a user's own permanent opt-out: a suite that wants it sets it itself, one that wants the intro must not inherit it.
# shellcheck disable=SC2086  # word-split on purpose: one name per word
unset $HARNESS_ENV_VARS 2>/dev/null || true
case "${TERM:-}" in ""|dumb) export TERM=xterm-256color ;; esac

# ── REPO INTEGRITY, BEFORE SIDE (guarantee #8 above) ────────────────────────────────────
# Snapshot the tree now, before suite #0 has even started. The AFTER side, and the full
# rationale for what counts / what's excluded / how a violation gets attributed to a suite
# without a git call per suite, live next to CLASSIFY RESULTS below, where the compare
# actually happens. --no-renames on both snapshots turns a moved tracked file into a plain
# delete+add pair instead of one "R  old -> new" line: easier to diff, and a rename IS a
# mutation of the tree, not a no-op.
_status_snapshot() { git -C "$REPO" status --porcelain=v1 --no-renames 2>/dev/null | sort; }
_status_snapshot > "$WORK/status-before.txt"
git -C "$REPO" stash list > "$WORK/stash-before.txt" 2>/dev/null

# ── THE ACCOUNT'S OWN HOME, BEFORE SIDE (guarantee #10 above) ───────────────────────────────
# ACCOUNT_HOME is what bin/lib/hmd_pair_optin.py calls the account's own home: pw_dir from the account database for this uid (perl's getpwuid: the module asks the same database), never $HOME,
# which a session's environment sets. HMD_TEST_ACCOUNT_HOME names another directory for the tests of this guard; anything that is not an absolute path means there is no home to watch.
# The guard watches the five per-user stores a suite could leave a record in, under <ACCOUNT_HOME>/.heimdall: app/pair-optin and app/relay-approved whole, and app/account, continue/ and handoff/
# for the records a sandbox made (`busy:` below -- a live session writes its own there during a sweep, for a real repository or the hosted relay). _account_home_snapshot prints one sorted line per entry --
# path, inode, size, mtime to the microsecond for a file, "(dir)" for a directory -- so an entry that appears, goes, or is written again (the store replaces a file on every write: a new inode)
# shows as a different line. It only reads: nothing in that home is ever written, removed or restored by this runner.
ACCOUNT_HOME="${HMD_TEST_ACCOUNT_HOME:-}"
[ -n "$ACCOUNT_HOME" ] || ACCOUNT_HOME="$(perl -e 'my @p = getpwuid($<); print $p[7] if @p && defined $p[7]' 2>/dev/null)"
case "$ACCOUNT_HOME" in /*) ;; *) ACCOUNT_HOME="" ;; esac
_account_home_snapshot() {
  [ -n "$ACCOUNT_HOME" ] || return 0
  perl -MFile::Find -MFcntl=:mode -MTime::HiRes=lstat -e '
    my @tmp = map { (my $d = $_) =~ s{/+$}{}; "$d/" } grep { defined && m{^/.} } "/tmp", "/private/tmp", "/var/folders", "/private/var/folders", $ENV{TMPDIR};
    sub sandbox_record {
      open(my $h, "<", $_[0]) or return 1;
      local $/; my $body = <$h>; close $h;
      return 1 if $body =~ m{"relay"\s*:\s*"https?://(?:127\.0\.0\.1|localhost|\[::1\])[:/"]};
      return 0 unless $body =~ m{"repo"\s*:\s*"([^"]*)"};
      my $repo = $1;
      return scalar grep { index($repo, $_) == 0 } @tmp;
    }
    for my $arg (@ARGV) {
      my ($busy, $top) = $arg =~ /^busy:(.*)$/s ? (1, $1) : (0, $arg);
      my @t = lstat($top) or next;
      find({ no_chdir => 1, wanted => sub {
        my @s = lstat($_) or return;
        return if $busy && !(S_ISREG($s[2]) && sandbox_record($_));
        print S_ISDIR($s[2]) ? "$File::Find::name\t(dir)\n" : join("\t", $File::Find::name, $s[1], $s[7], $s[9]) . "\n";
      } }, $top);
    }
  ' -- "$ACCOUNT_HOME/.heimdall/app/pair-optin" "$ACCOUNT_HOME/.heimdall/app/relay-approved" \
    "busy:$ACCOUNT_HOME/.heimdall/app/account" "busy:$ACCOUNT_HOME/.heimdall/continue" "busy:$ACCOUNT_HOME/.heimdall/handoff" 2>/dev/null | LC_ALL=C sort
}
_account_home_snapshot > "$WORK/real-home-before.txt"
n_realhome=0
# _standin_home DIR -- make DIR the stand-in for the account's own home and print its absolute path: a fresh 0700 directory holding the marker file bin/lib/hmd_pair_optin.py wants before it
# believes one (.hmd-test-canonical-home: a regular file of this user's with no group or other permission bits; the directory must also be in no git work tree, which a TMPDIR is not).
# Made the way test/heimdall-app.test.sh makes its own. Prints nothing and leaves nothing when it cannot be made: the suite then runs without one, and the guard judges what it did.
_standin_home() {
  rm -rf "$1" 2>/dev/null
  mkdir -m 700 "$1" 2>/dev/null && ( umask 077 && printf '%s\n' 'a stand-in for the account own home, made by test/run-all.sh for one suite' > "$1/.hmd-test-canonical-home" ) 2>/dev/null && ( cd "$1" && pwd ) || { rm -rf "$1" 2>/dev/null; return 1; }
}

# _hook_owned_path — the single `grep -Ev` pattern (status-code prefix + path) matching a
# `git status --porcelain` line that this repo's OWN hooks produce, never a suite. Shared
# verbatim by BOTH the tracked-diff below (REPO INTEGRITY, AFTER SIDE) and
# _receipt_dirty_lines further down (the sweep receipt's tree_clean) so the two checks can
# never again disagree about the same path the way they did on 2026-09-21: a full sweep on
# an otherwise-clean tree went RED with exactly one finding — TREE INTEGRITY VIOLATION for
# that day's .planning/journal/<haid>.md, appended mid-run by hmd's own journal hook (a
# Stop/communication hook that appends a line whenever the orchestrating session replies —
# hooks/hooks.metadata.json id "journal-commit"), never by any suite — while that SAME run's
# own sweep receipt said tree_clean=true for that exact file, because _receipt_dirty_lines
# already carried this exemption and the tracked-diff carried its own separate, un-synced
# copy that didn't. One function, two call sites, can no longer drift apart.
#   .planning/journal/                          — the journal-commit hook above.
#   .planning/ledger/{activity,collisions,verdicts,checkpoints}/
#                                                — bin/heimdall-checkpoint and the
#                                                  ledger-writing hooks publish scrubbed
#                                                  snapshots here continuously, independent
#                                                  of any sweep (see the fuller history at
#                                                  _receipt_dirty_lines below).
# Only add/modify-shaped status codes are exempt (`??`, `.M`, `M.`, `A.`, `.A`) — a DELETE
# or typechange under these same paths still counts as a real violation: nothing legitimate
# deletes a hook-owned record, so that keeps failing, same as everywhere else.
#
# SECOND 2026-09-21 finding (EXPLOITABLE, contained — a security review the same day as the
# incident above): the path half of this pattern was PREFIX-ONLY — no trailing anchor, no
# filename shape — so anything landing under one of these four directories, however it got
# there, was silently exempted. A suite (buggy or malicious) could drop
# `ledger/checkpoints/dropper.sh`, nest arbitrary depth (`journal/sub/dir/x.bin`), or tamper
# a past journal entry under a made-up name, and both this tracked-diff AND the receipt's
# tree_clean stayed green throughout. Fixed by anchoring each branch to the exact shape its
# real writer emits, terminated with `$`:
#   journal/YYYY-MM-DD-haid_<slug>.md       — bin/heimdall-journal (haid_slug = its haid via
#                                              tr '/:' '__' — always "haid_"-prefixed, since
#                                              every haid literal starts "haid:").
#   ledger/{activity,verdicts,checkpoints}/haid_<slug>.json
#                                          — bin/heimdall-activity, bin/heimdall-gate-surface,
#                                            bin/heimdall-checkpoint: all three key their
#                                            record's filename off the CURRENT haid via that
#                                            same haid_slug, so all three are "haid_"-prefixed
#                                            on disk (verified against every real file
#                                            currently under activity/checkpoints/verdicts).
#   ledger/collisions/<slug>.json           — bin/heimdall-collision keys OFF THE BRANCH NAME
#                                              via its own branch_slug (same tr '/:' '__', but
#                                              never "haid:"-prefixed input) — deliberately
#                                              NOT required to start "haid_" here, unlike the
#                                              other three, because its real writer genuinely
#                                              doesn't; requiring it would just break real
#                                              collision records. `[^/]+` still forbids
#                                              nesting and the mandatory `\.json$` still
#                                              forbids any other extension, which is the
#                                              actual exploit surface for this directory.
# RESIDUAL SCOPE, accepted: this is a filename-SHAPE allowlist, not a content check. A file
# that already matches one of these real shapes — e.g. today's own
# journal/2026-09-21-haid_*.md — can still be tampered in place undetected, because the hook
# that owns it rewrites/appends to that exact path on every reply anyway, so content can't be
# used to tell a legitimate publish from tampering apart. Only the shape is guarded.
_hook_owned_path() {
  # Composes the SHARED path body (bin/lib/hook-owned-path.sh, sourced above) with
  # this call site's own git-status-code prefix. The two must produce the exact
  # same string this function returned before extraction -- see
  # test/tree-integrity-guard.test.sh cases 7-11, which pin this regex's behavior.
  printf '%s' '^(\?\?|.M|M.|A.|.A) '"${HMD_HOOK_OWNED_PATH_RE}"'$'
}

# ── EXECUTE (bounded parallelism; bash 3.2 has no `wait -n`, so poll with kill -0) ─────────
run_one() {
  local idx="$1" suite="$2" t0 t1 rc budget stmp="" shome="" seam
  budget="$(suite_timeout "$suite")"
  t0=$(date +%s)
  # PER-SUITE TMPDIR: a fresh dir under the run's temp root (hmd_test_tmp_begin), so what the suite makes through mktemp / $TMPDIR is
  # measurable and removable. Without the lib (TMP_ROOT empty) the suite runs exactly as before.
  [ -n "${TMP_ROOT:-}" ] && mkdir -p "$TMP_ROOT/s$idx" 2>/dev/null && stmp="$TMP_ROOT/s$idx"
  # THE STAND-IN FOR THE ACCOUNT'S OWN HOME (guarantee #10): a fresh one per suite, under the suite's TMPDIR (beside the run's scratch files when it has none), handed over as HMD_TEST_CANONICAL_HOME
  # so a connect/disconnect that sandboxed HOME and HEIMDALL_HOME still records its own-home copy there, never in the real one. A suite that sets its own keeps its own (it sets it after this).
  # When none can be made the caller's value, if any, goes through unchanged.
  shome="$(_standin_home "${stmp:-$WORK}/canonical-home.$idx")" || shome=""
  seam="${shome:-${HMD_TEST_CANONICAL_HOME:-}}"
  if [ -n "$stmp" ]; then
    RUN_ALL_LEAK_FILE="$WORK/$idx.leaked" HMD_TEST_CANONICAL_HOME="$seam" TMPDIR="$stmp" timeout_run "$budget" bash "$suite" >"$WORK/$idx.out" 2>&1 9>&-
  else
    RUN_ALL_LEAK_FILE="$WORK/$idx.leaked" HMD_TEST_CANONICAL_HOME="$seam" timeout_run "$budget" bash "$suite" >"$WORK/$idx.out" 2>&1 9>&-
  fi
  rc=$?
  t1=$(date +%s)
  # the stand-in goes with its suite, BEFORE the settle below: it is the runner's, never a leftover of the suite's
  [ -z "$shome" ] || rm -rf "$shome" 2>/dev/null
  # SETTLE: measure, record and remove the suite's own TMPDIR. After timeout_run, never before: it has already killed the suite's whole
  # process group, so nothing is still writing into the directory being measured. t1 is taken above, so this is not billed to the suite.
  [ -z "$stmp" ] || hmd_test_suite_tmp_settle "$stmp" "$WORK/$idx.tmpleak"
  printf '%s\n' "$rc" >"$WORK/$idx.rc"
  printf '%s\n' "$((t1 - t0))" >"$WORK/$idx.dur"
  printf '%s\n' "$budget" >"$WORK/$idx.budget"
  # t0/t1 exist ONLY so a tree-integrity violation (see REPO INTEGRITY below) can be
  # narrowed to the suite(s) running when the offending mtime lands. Two tiny writes, no
  # new subprocess — read only if a violation is actually found.
  printf '%s\n' "$t0" >"$WORK/$idx.t0"
  printf '%s\n' "$t1" >"$WORK/$idx.t1"
}

# ── INCREMENTAL PROGRESS + HEARTBEAT ─────────────────────────────────────────────────────
# WHY THIS EXISTS: with no output between the startup banner above and the final
# table/summary/receipt far below, a healthy sweep 20+ minutes into one slow suite is
# byte-identical, piped to a log, to a DEAD one — both show a handful of startup lines and
# nothing since. That measurably caused "nothing is running" misreports on a healthy sweep,
# and "sweep is running" misreports on one that had already exited, in the same session.
# One line per suite completion, plus a heartbeat naming whatever is still in flight, fixes
# that without changing a single byte of CLASSIFY RESULTS / TABLE / SUMMARY / SWEEP RECEIPT
# below (see test/run-all-progress.test.sh section 3 for the byte-for-byte proof) —
# deliberately DUPLICATING their tiny rc/counts -> status classification here rather than
# sharing it, so this stays purely additive and can never perturb that byte-sensitive block.
#
# _progress_fields IDX — sets PROG_P / PROG_F / PROG_STATUS from suite IDX's recorded rc
# and parsed output. Plain printf is already a direct unbuffered write(2) — nothing extra
# (e.g. stdbuf) is needed for a line to land the instant it is produced, including into a
# piped logfile.
_progress_fields() {
  local idx="$1" rc counts
  rc="$(cat "$WORK/$idx.rc" 2>/dev/null || echo 99)"
  counts="$(parse_counts "$WORK/$idx.out")"
  if [ -n "$counts" ]; then PROG_P="${counts% *}"; PROG_F="${counts#* }"; else PROG_P="?"; PROG_F="?"; fi
  if [ "$rc" = "124" ]; then PROG_STATUS="TIMEOUT"
  elif [ "$rc" != "0" ]; then PROG_STATUS="FAIL"
  elif [ "$PROG_P" = "?" ]; then PROG_STATUS="UNPARSED"
  elif [ "$PROG_F" != "0" ]; then PROG_STATUS="DISCREP"
  else PROG_STATUS="PASS"
  fi
}
# _progress_line PHASE DONE TOTAL IDX — one line the instant suite IDX finishes.
_progress_line() {
  local phase="$1" d="$2" tot="$3" idx="$4" name dur el
  name="$(basename "${RUN[$idx]}")"
  dur="$(cat "$WORK/$idx.dur" 2>/dev/null || echo 0)"
  _progress_fields "$idx"
  el=$(( $(date +%s) - START ))
  printf 'progress [%ss elapsed] %s %d/%d %-9s %-52s %ss  %s passed, %s failed\n' \
    "$el" "$phase" "$d" "$tot" "$PROG_STATUS" "$name" "$dur" "$PROG_P" "$PROG_F"
}
# _heartbeat_check — piggybacks on the EXECUTE loop's own `sleep 0.2` poll tick below; adds
# no timer, no background process, no polling loop of its own. HEIMDALL_HEARTBEAT_SECS lets
# a test shrink the ~30s production silence threshold; unset in production, default 30.
_heartbeat_check() {
  local now threshold n k names
  threshold="${HEIMDALL_HEARTBEAT_SECS:-30}"
  now=$(date +%s)
  [ $((now - LAST_PROGRESS_T)) -ge "$threshold" ] || return 0
  n=${#alive_idx[@]}
  [ "$n" -gt 0 ] || return 0
  names=""
  for ((k=0; k<n; k++)); do
    names="$names $(basename "${RUN[${alive_idx[$k]}]}")"
  done
  printf 'heartbeat [%ss elapsed] still running (%d):%s\n' "$((now - START))" "$n" "$names"
  LAST_PROGRESS_T=$now
}

# THE QUIET GATE and the ORPHAN GUARD live in test/lib/run-all-guards.sh (see its header for the why). Absent next to a
# copy of this script (the fixture repos of the test/run-all-*.test.sh suites), neither runs and the sweep is as before.
# (the guard library was sourced at the top of this script: the preflights run before anything else exists)
if [ "$WAIT_QUIET" -eq 1 ]; then
  if type hmd_test_wait_quiet >/dev/null 2>&1; then
    hmd_test_wait_quiet
  else
    echo "quiet gate: unavailable (test/lib/run-all-guards.sh not found next to run-all.sh) -- running now"
  fi
fi
# PER-SUITE TMPDIR ROOT + the before-snapshot of what the outside-TMPDIR check watches (test/lib/run-all-guards.sh; absent next to a
# fixture copy of this script -> TMP_ROOT stays empty and suites share TMPDIR as they always did).
TMP_ROOT=""; TMP_GUARD_RAN=0; TMP_FINDINGS=0
if type hmd_test_tmp_begin >/dev/null 2>&1; then hmd_test_tmp_begin "$WORK"; fi
# DISK FLOOR BETWEEN SUITES (test/lib/run-all-guards.sh hmd_test_disk_recheck; the preflight above asked once, before anything existed). A sweep runs for an hour and writes real data,
# and the disk it started on is not the disk it ends on: before EVERY suite it launches, and every solo re-run of a red, the runner asks again, and once a volume is under a floor
# (HMD_MIN_FREE_PCT, HMD_TEST_MIN_FREE_GB -- whichever is stricter) it launches nothing more. Suites already running finish; every suite never started is REFUSED: a row in the table,
# a loud section, `suites_refused` and `disk_floor` in the receipt, a non-green run (exit 1) -- a sweep cut short can never read as a sweep that passed. REFUSED suites are in
# non_green_suites, so the next incremental sweep carries them forward. Sticky: one trip ends the launching, nothing flaps. LAUNCH_END is the end of what may still be launched
# (TO_RUN until the floor trips, then the index of the first refused suite = REFUSED_FROM); the launch loop, the re-run loop and the classification below all read it.
LAUNCH_END=$TO_RUN; REFUSED_FROM=$TO_RUN
DISK_HIT=0; DISK_HIT_MSG=""; DISK_HIT_BEFORE=""; DISK_HIT_PHASE=""; DISK_RETRIES_SKIPPED=0
# _disk_gate NAME PHASE -- 0: go ahead and start NAME (PHASE: launch | re-run); 1: do not, the floor has tripped (said once, when it does, and sticky from then on). No recheck function
# (a fixture copy without the guard library) is a go-ahead.
_disk_gate() {
  [ "$DISK_HIT" -eq 0 ] || return 1
  type hmd_test_disk_recheck >/dev/null 2>&1 || return 0
  hmd_test_disk_recheck "$REPO" && return 0
  DISK_HIT=1; DISK_HIT_MSG="$DISK_RECHECK_MSG"; DISK_HIT_BEFORE="$1"; DISK_HIT_PHASE="$2"
  echo "${RED}${BLD}DISK FLOOR${OFF} -- free disk fell under the floor, so no further suite is started (before $1, $2): ${DISK_HIT_MSG}."
  return 1
}
# ── FAIL-FAST (--fail-fast; see "Failed-first order and --fail-fast" at the top) ────────────────
# State: FF_TRIPPED = a red is confirmed, nothing more is started. FF_HOLD = a red waits for its solo re-run, nothing is started until it has had it. FF_PENDING = the indices of those reds.
# ABORT_FROM = the index of the first suite never started, as REFUSED_FROM is for the disk floor; every suite from there on is NOTRUN.
FF_TRIPPED=0; FF_HOLD=0; FF_PENDING=(); FF_TRIP_NAME=""; ABORT_FROM=$TO_RUN
FLAKY=(); FLAKY_IDX=()
# _solo_retry IDX -- run red suite IDX again ALONE and keep both runs' evidence: the parallel run's .rc/.out/.t0/.t1 become *.parallel. A pass is FLAKY-UNDER-LOAD, and (cache on) is stored as the suite's green. Shared by the re-run phase
# below and by --fail-fast, which needs a red confirmed BEFORE it stops the sweep.
_solo_retry() {
  local i="$1"
  cp "$WORK/$i.rc" "$WORK/$i.rc.parallel"
  # Keep the PARALLEL-phase output too. The solo re-run overwrites $i.out, and the
  # difference between the two runs is the whole diagnosis for a contaminated suite.
  cp "$WORK/$i.out" "$WORK/$i.out.parallel" 2>/dev/null || true
  # Same reason for .t0/.t1: run_one() overwrites them on the solo re-run, and a tree
  # violation caused during the PARALLEL phase must still be attributable afterward.
  cp "$WORK/$i.t0" "$WORK/$i.t0.parallel" 2>/dev/null || true
  cp "$WORK/$i.t1" "$WORK/$i.t1.parallel" 2>/dev/null || true
  # Backgrounded and waited on, not run in the foreground: bash defers a trapped signal until
  # a FOREGROUND command returns (up to the suite's whole budget -- 900s for
  # install-stranger), whereas `wait` is interrupted at once and the suite is still a live
  # descendant for _abort_sweep to stop.
  run_one "$i" "${RUN[$i]}" 9>&- &
  wait $!
  if [ "$(cat "$WORK/$i.rc" 2>/dev/null || echo 99)" = "0" ]; then
    FLAKY+=("${RUN[$i]}"); FLAKY_IDX+=("$i")
    # The solo run is the verdict (it counts green), so the cache records it as the suite's green and the receipt keeps its full_equivalent ("FLAKY-UNDER-LOAD AND THE CACHE" at the top). The entry is MARKED
    # (`flaky`): valid for this sweep's receipt, never served by a lookup, so the next sweep re-runs the suite. A solo run that is no clean green (counts that cannot be parsed, failures printed with exit 0)
    # stores nothing: _cache_store_green reads PROG_STATUS, which _progress_fields sets from the solo run's own .rc and .out.
    if [ "$CACHE_ON" -eq 1 ]; then _progress_fields "$i"; _cache_store_green "$i" flaky; fi
  fi
}
# _ff_trip IDX -- red suite IDX is red for good: no suite is started from here on. The ones running finish; every one never started is NOTRUN.
_ff_trip() {
  [ "$FF_TRIPPED" -eq 0 ] || return 0
  FF_TRIPPED=1; FF_TRIP_NAME="${RUN[$1]##*/}"
  LAUNCH_END=$next; ABORT_FROM=$next
  echo "${RED}${BLD}FAIL-FAST${OFF} -- ${FF_TRIP_NAME} is red: no further suite is started (the ones running finish)."
}
# _ff_note IDX -- as suite IDX finishes (PROG_STATUS is its verdict, set by _progress_line). A red the solo re-run can still clear is queued and launching is HELD, so the re-run finds the
# machine quiet; a red that is already final stops the sweep now: DISCREP exits 0 (it has no re-run), and with --jobs 1 the run already WAS the solo run (--no-retry opted out of re-runs).
_ff_note() {
  [ "$FF_TRIPPED" -eq 0 ] || return 0
  case "$PROG_STATUS" in
    FAIL|TIMEOUT) if [ "$RETRY_REDS" -eq 1 ] && [ "$JOBS" -gt 1 ]; then FF_PENDING+=("$1"); FF_HOLD=1; else _ff_trip "$1"; fi ;;
    DISCREP) _ff_trip "$1" ;;
  esac
}
# _ff_confirm -- nothing else is running (launching was held): re-run the queued reds one at a time. The first still red alone stops the sweep; if every one passes alone (FLAKY-UNDER-LOAD) the
# sweep resumes as if nothing had happened. A re-run the disk floor refuses is left to the re-run phase below, which accounts for it.
_ff_confirm() {
  local i k=0 n=${#FF_PENDING[@]}
  for i in ${FF_PENDING[@]+"${FF_PENDING[@]}"}; do
    k=$((k + 1))
    _disk_gate "${RUN[$i]##*/}" re-run || break
    _solo_retry "$i"
    _progress_line retry "$k" "$n" "$i"
    if [ "$(cat "$WORK/$i.rc" 2>/dev/null || echo 99)" != "0" ]; then _ff_trip "$i"; break; fi
  done
  FF_PENDING=(); FF_HOLD=0
}
START=$(date +%s)
LOAD_START="$(_load_avg)"
LOAD_START_DISP="$(_load_disp "$LOAD_START")"
PIDS=()
PIDIDX=()
next=0
launched=0
NDONE=0
LAST_PROGRESS_T=$START
while [ "$next" -lt "$LAUNCH_END" ] || [ ${#PIDS[@]} -gt 0 ]; do
  while [ ${#PIDS[@]} -lt "$JOBS" ] && [ "$next" -lt "$LAUNCH_END" ] && [ "$FF_HOLD" -eq 0 ]; do
    # the disk floor, asked before this suite starts (see "DISK FLOOR BETWEEN SUITES" above): under it, nothing more is launched and the loop only waits out what is running
    if ! _disk_gate "${RUN[$next]##*/}" launch; then LAUNCH_END=$next; REFUSED_FROM=$next; break; fi
    run_one "$next" "${RUN[$next]}" 9>&- &
    PIDS+=($!)
    PIDIDX+=("$next")
    next=$((next + 1))
    launched=$((launched + 1))
    if [ -t 1 ]; then printf '\r  running %d/%d ...' "$launched" "$TO_RUN"; fi
  done
  sleep 0.2
  alive=(); alive_idx=()
  n_pids=${#PIDS[@]}
  for ((k=0; k<n_pids; k++)); do
    p="${PIDS[$k]}"
    if kill -0 "$p" 2>/dev/null; then
      alive+=("$p")
      alive_idx+=("${PIDIDX[$k]}")
    else
      NDONE=$((NDONE + 1))
      _progress_line run "$NDONE" "$TO_RUN" "${PIDIDX[$k]}"
      [ "$CACHE_ON" -eq 0 ] || _cache_store_green "${PIDIDX[$k]}"
      LAST_PROGRESS_T=$(date +%s)
      [ "$FAIL_FAST" -eq 1 ] && _ff_note "${PIDIDX[$k]}"
    fi
  done
  PIDS=(${alive[@]+"${alive[@]}"})
  PIDIDX=(${alive_idx[@]+"${alive_idx[@]}"})
  # --fail-fast: the suites in flight are done and a red is waiting for its solo re-run: the machine is quiet now, so confirm it (stop for good, or resume)
  if [ "$FF_HOLD" -eq 1 ] && [ ${#PIDS[@]} -eq 0 ]; then _ff_confirm; LAST_PROGRESS_T=$(date +%s); fi
  _heartbeat_check
done
[ -t 1 ] && printf '\r%*s\r' 44 ''

# ── RE-RUN EVERY RED ALONE ────────────────────────────────────────────────────────────────
# Parallel execution can produce a FALSE red when two suites contend for shared state. A red
# is therefore never reported until it has been reproduced with the suite running by itself.
# (FLAKY and _solo_retry are defined above the launch loop: --fail-fast re-runs a red there, before it stops the sweep. A red that has a .rc.parallel was re-run already.)
if [ "$RETRY_REDS" -eq 1 ] && [ "$JOBS" -gt 1 ]; then
  # Cheap prepass (just reads already-written tiny .rc files, same pattern CLASSIFY RESULTS
  # below already does 3x per suite) so each retry's progress line can carry a real N/total
  # instead of an unknown denominator.
  # (both loops stop at LAUNCH_END, not TO_RUN: a suite the disk floor kept from starting has no .rc, and "no result" must not read as a red to re-run)
  total_reds=0
  for i in $(_seq_to "$LAUNCH_END"); do
    rc="$(cat "$WORK/$i.rc" 2>/dev/null || echo 99)"
    [ "$rc" != "0" ] && [ ! -f "$WORK/$i.rc.parallel" ] && total_reds=$((total_reds + 1))
  done
  retried=0
  for i in $(_seq_to "$LAUNCH_END"); do
    rc="$(cat "$WORK/$i.rc" 2>/dev/null || echo 99)"
    [ "$rc" = "0" ] && continue
    [ -f "$WORK/$i.rc.parallel" ] && continue
    # a solo re-run is a launch too: under the disk floor the reds stay as the parallel run left them and the re-runs are counted as skipped, not silently dropped
    if ! _disk_gate "${RUN[$i]##*/}" re-run; then DISK_RETRIES_SKIPPED=$((total_reds - retried)); break; fi
    retried=$((retried + 1))
    [ -t 1 ] && printf '\r  re-running red #%d alone ...' "$retried"
    _solo_retry "$i"
    _progress_line retry "$retried" "$total_reds" "$i"
  done
  [ -t 1 ] && printf '\r%*s\r' 44 ''
fi
# ORPHAN GUARD: name the suites that left processes behind (timeout_run already killed them) and assert no hmd ui /
# relay client on a temp or deleted repo survives the sweep. Silent when clean; survivors of SIGKILL turn the sweep RED.
ORPHAN_SURVIVORS=0
if [ "$TO_RUN" -gt 0 ] && type hmd_test_orphan_guard >/dev/null 2>&1; then hmd_test_orphan_guard "$REPO" "$WORK"; fi
# TEMP GUARD: what each suite left in its own TMPDIR (over HMD_TEST_TMP_LEAK_MAX_MB, or anything under HMD_TEST_STRICT_TMP=1, fails the
# run via TMP_FINDINGS) and what appeared outside any TMPDIR; builds the section/summary text printed below and the receipt's tmp_* keys.
if [ "$TO_RUN" -gt 0 ] && [ -n "$TMP_ROOT" ] && type hmd_test_tmp_guard >/dev/null 2>&1; then hmd_test_tmp_guard "$WORK"; fi
END=$(date +%s)
LOAD_END="$(_load_avg)"
LOAD_END_DISP="$(_load_disp "$LOAD_END")"
ELAPSED=$((END - START))

# ── REPO INTEGRITY, AFTER SIDE (guarantee #8 in the header) ─────────────────────────────
# WHAT COUNTS: any git-status line for a file git ALREADY tracks — staged or unstaged
# add/modify/delete/typechange. --no-renames (both snapshots) keeps a moved tracked file as
# a delete+add pair rather than one "R  old -> new" line.
#
# WHAT IS DELIBERATELY EXCLUDED: untracked (`??`) and ignored (`!!`) lines — anything git
# has no opinion about yet. Suites legitimately write `.planning/` notes, `~/.heimdall/`
# state, and mktemp dirs outside the repo; none of that is corruption. The floor is "did a
# suite touch a file that was ALREADY git's business."
#
# THE HOOK-OWNED EXCEPTION: an add/modify-shaped git-status line under a path this repo's
# OWN hooks write to — never a suite — is excluded too, via the shared _hook_owned_path
# pattern (defined next to _status_snapshot above; see its comment there for the full
# 2026-09-21 incident and the exact path list). Applied below to tracked-before.txt /
# tracked-after.txt — the same pattern _receipt_dirty_lines applies to the sweep receipt's
# tree_clean, so the two checks can't disagree again.
#
# THE ONE EXCEPTION: an untracked entry with no path separator — a bare name, or for a
# directory "name/" (git does not recurse into an untracked dir to list it) — sitting loose
# in the REPO ROOT. Nothing legitimate creates a new top-level sibling of .planning/, test/,
# etc. mid-run. This shape happened for real on 2026-08-23: a test fixture's own E2_HOME
# leaked into the repo root, untracked, when a `set -e` short-circuit in its cleanup trap's
# guarded-removal chain aborted before later cleanup steps ran. It only happens when that
# suite fails EARLY, so a fully green run never touches this path — exactly why this check
# is unconditional and never gated on "only check if otherwise green".
#
# git stash is checked too, separately: a suite that dirties a tracked file and stashes it
# away before exiting restores a byte-identical tree — invisible to the diff below — but the
# stash entry survives as residue, and creating one at all proves a tracked file WAS
# touched. A stash push+pop round trip within one suite nets zero and is genuinely
# undetectable by any before/after check; that's out of scope, same as this runner declines
# to sandbox suites more aggressively — this is a detector, not a jail.
#
# ATTRIBUTION is deliberately NOT a git-status bracket around every suite. Two reasons:
#   SOUNDNESS — suites run $JOBS wide. If suite A dirties a file at t=2s while suite B is
#   also mid-run, a bracket around B would show the same dirty file and could not tell the
#   two apart; it would accuse the innocent as readily as the guilty.
#   COST/CONTENTION — a `git status --porcelain` from inside every suite's parallel slot
#   fires while up to $JOBS-1 OTHER suites run arbitrary commands — including their own git
#   calls — against this same working tree: real .git/index.lock contention a run-level
#   snapshot (only called while nothing else is running) does not have.
# Instead, ONLY when a violation is actually found (never on a clean run, so this cost is
# never paid when nothing is wrong) the offending path's mtime is cross-referenced against
# the [t0,t1] wall-clock window already recorded per suite for the timing table — no new
# git calls, just a stat and integer comparisons — to print a narrowed CANDIDATE list.
# Honestly labelled as candidates, not a verdict: windows can overlap under parallelism.
_status_snapshot > "$WORK/status-after.txt"
git -C "$REPO" stash list > "$WORK/stash-after.txt" 2>/dev/null

grep -Ev '^(\?\?|!!)' "$WORK/status-before.txt" | grep -Ev "$(_hook_owned_path)" > "$WORK/tracked-before.txt"
grep -Ev '^(\?\?|!!)' "$WORK/status-after.txt"  | grep -Ev "$(_hook_owned_path)" > "$WORK/tracked-after.txt"
diff "$WORK/tracked-before.txt" "$WORK/tracked-after.txt" 2>/dev/null | grep -E '^[<>] ' \
  > "$WORK/tree-violations.txt"

grep '^??' "$WORK/status-before.txt" | cut -c4- | grep -E '^[^/]+/?$' | sort \
  > "$WORK/root-untracked-before.txt"
grep '^??' "$WORK/status-after.txt"  | cut -c4- | grep -E '^[^/]+/?$' | sort \
  > "$WORK/root-untracked-after.txt"
comm -13 "$WORK/root-untracked-before.txt" "$WORK/root-untracked-after.txt" \
  > "$WORK/root-litter.txt" 2>/dev/null

STASH_BEFORE_N=0; [ -s "$WORK/stash-before.txt" ] && STASH_BEFORE_N=$(wc -l < "$WORK/stash-before.txt" | tr -d '[:space:]')
STASH_AFTER_N=0;  [ -s "$WORK/stash-after.txt"  ] && STASH_AFTER_N=$(wc -l < "$WORK/stash-after.txt"  | tr -d '[:space:]')
NEW_STASH_N=$((STASH_AFTER_N - STASH_BEFORE_N))
[ "$NEW_STASH_N" -lt 0 ] && NEW_STASH_N=0

TREEVIOL_PATH_COUNT=0
: > "$WORK/tree-violation-paths.txt"
if [ -s "$WORK/tree-violations.txt" ]; then
  cut -c6- "$WORK/tree-violations.txt" | sort -u > "$WORK/tree-violation-paths.txt"
  TREEVIOL_PATH_COUNT=$(wc -l < "$WORK/tree-violation-paths.txt" | tr -d '[:space:]')
fi
ROOT_LITTER_COUNT=0
[ -s "$WORK/root-litter.txt" ] && ROOT_LITTER_COUNT=$(wc -l < "$WORK/root-litter.txt" | tr -d '[:space:]')

n_treeviol=$((TREEVIOL_PATH_COUNT + ROOT_LITTER_COUNT + NEW_STASH_N))

# _mtime_of PATH — epoch mtime of a repo-relative path. Plain `stat` (no -L) reports on a
# symlink itself rather than erroring on a dangling target — exactly the shape that hid for
# hours once already: a tracked file replaced on disk by a dangling symlink.
_mtime_of() {
  local target="$REPO/$1"
  if [ -e "$target" ] || [ -L "$target" ]; then
    stat -f %m "$target" 2>/dev/null || true
  fi
}
# _attribute MTIME — best-effort candidate suite list; see the long rationale above.
_attribute() {
  local target="$1" i s0 s1 hit="" sfx
  for i in $(_seq_to "$TO_RUN"); do
    for sfx in "" ".parallel"; do
      [ -f "$WORK/$i.t0$sfx" ] || continue
      s0="$(cat "$WORK/$i.t0$sfx" 2>/dev/null || echo 0)"
      s1="$(cat "$WORK/$i.t1$sfx" 2>/dev/null || echo 0)"
      if [ "$target" -ge $((s0 - 1)) ] && [ "$target" -le $((s1 + 1)) ]; then
        hit="$hit $(basename "${RUN[$i]}")"
        break
      fi
    done
  done
  printf '%s' "$hit" | tr -s ' ' '\n' | sort -u | tr '\n' ' '
}
# _report_path PATH MISSING_MSG — append one report line: mtime + candidate suites, or a
# clear reason no mtime could be read.
_report_path() {
  local p="$1" missing_msg="$2" mtime cands
  mtime="$(_mtime_of "$p")"
  if [ -z "$mtime" ]; then
    printf '    %-40s (%s)\n' "$p" "$missing_msg" >> "$WORK/tree-report.txt"
    return
  fi
  cands="$(_attribute "$mtime")"
  if [ -n "$(printf '%s' "$cands" | tr -d '[:space:]')" ]; then
    printf '    %-40s (mtime %s -- running then: %s)\n' "$p" "$mtime" "$cands" >> "$WORK/tree-report.txt"
  else
    printf '    %-40s (mtime %s -- no recorded suite window covers it)\n' "$p" "$mtime" >> "$WORK/tree-report.txt"
  fi
}

: > "$WORK/tree-report.txt"
if [ "$TREEVIOL_PATH_COUNT" -gt 0 ]; then
  echo "  tracked file(s) changed during the run:" >> "$WORK/tree-report.txt"
  while IFS= read -r p; do
    [ -n "$p" ] && _report_path "$p" "gone -- deleted; no mtime left to narrow candidates"
  done < "$WORK/tree-violation-paths.txt"
fi
if [ "$ROOT_LITTER_COUNT" -gt 0 ]; then
  echo "  untracked entry(ies) appeared loose in the repo ROOT (not nested, not .planning/):" >> "$WORK/tree-report.txt"
  while IFS= read -r p; do
    [ -n "$p" ] && _report_path "$p" "already gone by the time this check ran"
  done < "$WORK/root-litter.txt"
fi
if [ "$NEW_STASH_N" -gt 0 ]; then
  printf '  %d new git-stash entry(ies) left behind (a tracked file WAS mutated mid-run):\n' "$NEW_STASH_N" >> "$WORK/tree-report.txt"
  head -n "$NEW_STASH_N" "$WORK/stash-after.txt" | sed 's/^/    /' >> "$WORK/tree-report.txt"
fi

# ── THE ACCOUNT'S OWN HOME, AFTER SIDE (guarantee #10) ──────────────────────────────────────
# The snapshot taken before suite #0 against the one taken now, after the very last suite (solo re-runs included): an entry that is new, changed or gone is a finding -- one line each, with the
# suites whose [t0,t1] window covers the entry's mtime named as candidates (_attribute, the tree guard's own, honestly a hint: windows overlap under --jobs). Nothing is removed or restored: the
# entries stay as they were left, for whoever has to look.
_account_home_snapshot > "$WORK/real-home-after.txt"
n_account_entries=$(wc -l < "$WORK/real-home-after.txt" | tr -d ' ')
: > "$WORK/real-home-changes.txt"; : > "$WORK/real-home-report.txt"
if [ -n "$ACCOUNT_HOME" ]; then
  awk -F'\t' -v before="$WORK/real-home-before.txt" '
    BEGIN { while ((getline l < before) > 0) { split(l, f, "\t"); b[f[1]] = l } close(before) }
    { a[$1] = $0 }
    END {
      for (p in a) { if (!(p in b)) print "new\t" p; else if (a[p] != b[p]) print "changed\t" p }
      for (p in b) if (!(p in a)) print "removed\t" p
    }' "$WORK/real-home-after.txt" | LC_ALL=C sort > "$WORK/real-home-changes.txt"
  n_realhome=$(wc -l < "$WORK/real-home-changes.txt" | tr -d ' ')
  while IFS="$TAB" read -r rh_kind rh_path; do
    [ -n "$rh_path" ] || continue
    rh_mtime="$(awk -F'\t' -v p="$rh_path" '$1 == p { split($4, m, "."); print m[1]; exit }' "$WORK/real-home-after.txt")"
    rh_cands=""; [ -z "$rh_mtime" ] || rh_cands="$(_attribute "$rh_mtime")"
    if [ -z "$rh_mtime" ]; then
      printf '    %-8s %s\n' "$rh_kind" "$rh_path" >> "$WORK/real-home-report.txt"
    elif [ -n "$(printf '%s' "$rh_cands" | tr -d '[:space:]')" ]; then
      printf '    %-8s %s   (mtime %s -- running then: %s)\n' "$rh_kind" "$rh_path" "$rh_mtime" "$rh_cands" >> "$WORK/real-home-report.txt"
    else
      printf '    %-8s %s   (mtime %s -- no recorded suite window covers it)\n' "$rh_kind" "$rh_path" "$rh_mtime" >> "$WORK/real-home-report.txt"
    fi
  done < "$WORK/real-home-changes.txt"
fi

# ── CLASSIFY RESULTS ──────────────────────────────────────────────────────────────────────
n_pass=0; n_fail=0; n_timeout=0; n_unparsed=0; n_discrep=0; n_refused=0; n_notrun=0
tot_p=0; tot_f=0
FAILED=(); TIMEDOUT=(); UNPARSED=(); DISCREP=(); REFUSED=(); NOTRUN=()
NONGREEN=()   # "idx|name|status" for every suite that did not come back green
ROWS=()
: > "$WORK/durations.tsv"   # "name<TAB>seconds" for every suite that ran: the receipt's suite_durations is built from it

for i in $(_seq_to "$TO_RUN"); do
  suite="${RUN[$i]}"; name="$(basename "$suite")"
  # a suite the disk floor kept from starting (see "DISK FLOOR BETWEEN SUITES"): no result exists for it, and "no result" is not green. It is NOT in NONGREEN: that list drives the
  # evidence directory, and a refused suite has no output to keep (a real sweep can refuse hundreds). The receipt's non_green_suites takes REFUSED by name, below.
  if [ "$i" -ge "$REFUSED_FROM" ]; then
    n_refused=$((n_refused + 1)); REFUSED+=("$name")
    ROWS+=("REFUSED|$name|-|-|-|-")
    continue
  fi
  # a suite --fail-fast kept from starting: no result, and no verdict either -- it is not a red. They share ONE table row (below the loop), and the receipt names them (not_run_suites).
  if [ "$i" -ge "$ABORT_FROM" ]; then n_notrun=$((n_notrun + 1)); NOTRUN+=("$name"); continue; fi
  rc="$(cat "$WORK/$i.rc" 2>/dev/null || echo 99)"
  dur="$(cat "$WORK/$i.dur" 2>/dev/null || echo 0)"
  printf '%s\t%s\n' "$name" "$dur" >> "$WORK/durations.tsv"
  counts="$(parse_counts "$WORK/$i.out")"
  if [ -n "$counts" ]; then
    p="${counts% *}"; f="${counts#* }"
    tot_p=$((tot_p + p)); tot_f=$((tot_f + f))
  else
    p="?"; f="?"
  fi

  if [ "$rc" = "124" ]; then
    status="TIMEOUT"; n_timeout=$((n_timeout + 1))
    TIMEDOUT+=("$name|$(cat "$WORK/$i.budget" 2>/dev/null || echo "$TIMEOUT")")
  elif [ "$rc" != "0" ]; then
    status="FAIL"; n_fail=$((n_fail + 1)); FAILED+=("$name")
  elif [ "$p" = "?" ]; then
    status="UNPARSED"; n_unparsed=$((n_unparsed + 1)); UNPARSED+=("$name")
  elif [ "$f" != "0" ]; then
    # Exit 0 while printing failures: a red that hides. This is the exact bug class the
    # runner exists to surface, so it counts against the run.
    status="DISCREP"; n_discrep=$((n_discrep + 1)); DISCREP+=("$name ($f failed, exit 0)")
  else
    status="PASS"; n_pass=$((n_pass + 1))
  fi
  ROWS+=("$status|$name|$p|$f|$rc|${dur}s")
  [ "$CACHE_ON" -eq 0 ] || _cache_note_result "$i" "$name" "$status"
  [ "$status" = "PASS" ] || NONGREEN+=("$i|$name|$status")
done
[ "$n_notrun" -eq 0 ] || ROWS+=("NOTRUN|(${n_notrun} suites never started)|-|-|-|-")
if [ "$CACHE_ON" -eq 1 ]; then _cache_epilogue; fi
n_unsound=${#UNSOUND[@]}

# ── PRESERVE THE EVIDENCE FOR EVERY NON-GREEN SUITE ───────────────────────────────────────
# $WORK is deleted on exit, so without this every red's output self-destructs and the only
# way to see WHY a suite failed inside the run is to reproduce the whole 40-minute run. A
# red that cannot be read is a red that cannot be fixed. Copy out before cleanup fires.
# Solo-green-but-red-in-run (state contamination) is exactly the case this exists for: the
# .parallel.out / .out pair is the diagnosis.
EVIDENCE=""
if [ "${#NONGREEN[@]}" -gt 0 ] || [ "$n_treeviol" -gt 0 ]; then
  # Explicit template, not `-t`: on macOS `-t` treats the argument as a PREFIX and appends
  # its own suffix, leaving a literal "XXXXXX" in the printed path.
  EVIDENCE="$(mktemp -d "${TMPDIR:-/tmp}/heimdall-run-all-evidence.XXXXXX")"
  for e in ${NONGREEN[@]+"${NONGREEN[@]}"}; do
    ei="${e%%|*}"; erest="${e#*|}"; ename="${erest%%|*}"; estatus="${erest#*|}"
    cp "$WORK/$ei.out" "$EVIDENCE/${ename%.test.sh}.$estatus.out" 2>/dev/null || true
    [ -f "$WORK/$ei.out.parallel" ] && \
      cp "$WORK/$ei.out.parallel" "$EVIDENCE/${ename%.test.sh}.$estatus.parallel.out" 2>/dev/null || true
    # Cheap (already-captured, small file): pull the first few actionable lines out of the
    # suite's own output so the summary can name WHICH assertion failed instead of just
    # "N passed, M failed". Matches the ok()/bad() harness convention nearly every suite in
    # this repo uses (bad() prints "  <red>FAIL<reset> <msg>"), stripping colour codes the
    # same way parse_counts() already does above (identical sed expression, line ~215),
    # plus a literal "bad " match for any suite that prints that literally instead.
    LC_ALL=C sed $'s/\033\\[[0-9;]*[a-zA-Z]//g' "$WORK/$ei.out" 2>/dev/null \
      | grep -E '^[[:space:]]*(FAIL|bad)[[:space:]]' \
      | head -n 3 \
      > "$EVIDENCE/${ename%.test.sh}.$estatus.badlines.txt" 2>/dev/null || true
  done
  if [ "$n_treeviol" -gt 0 ]; then
    cp "$WORK/tree-report.txt" "$EVIDENCE/TREE-INTEGRITY-VIOLATION.txt" 2>/dev/null || true
    for tf in status-before.txt status-after.txt stash-before.txt stash-after.txt tree-violations.txt root-litter.txt; do
      [ -f "$WORK/$tf" ] && cp "$WORK/$tf" "$EVIDENCE/$tf" 2>/dev/null || true
    done
  fi
  {
    printf 'run-all evidence  %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
    printf 'jobs=%s  suites_ran=%s  retry_reds=%s\n\n' "$JOBS" "$TO_RUN" "$RETRY_REDS"
    printf '%-9s %s\n' STATUS SUITE
    for e in ${NONGREEN[@]+"${NONGREEN[@]}"}; do
      erest="${e#*|}"
      printf '%-9s %s\n' "${erest#*|}" "${erest%%|*}"
    done
    [ "$n_treeviol" -gt 0 ] && printf '%-9s %s\n' TREEVIOL "see TREE-INTEGRITY-VIOLATION.txt ($n_treeviol finding(s))"
    printf '\n*.out          = the run that produced the verdict (solo re-run when --retry-reds)\n'
    printf '*.parallel.out = the same suite'"'"'s output during the parallel phase, when present\n'
  } > "$EVIDENCE/INDEX.txt"
fi

# ── TABLE ─────────────────────────────────────────────────────────────────────────────────
printf '%-9s %-52s %6s %6s %5s %7s\n' STATUS SUITE PASSED FAILED EXIT TIME
printf '%s\n' "--------------------------------------------------------------------------------------"
for row in ${ROWS[@]+"${ROWS[@]}"}; do
  st="${row%%|*}"; rest="${row#*|}"
  nm="${rest%%|*}"; rest="${rest#*|}"
  pp="${rest%%|*}"; rest="${rest#*|}"
  ff="${rest%%|*}"; rest="${rest#*|}"
  ee="${rest%%|*}"; tt="${rest#*|}"
  case "$st" in
    PASS)     c="$GRN" ;;
    FAIL)     c="$RED" ;;
    TIMEOUT)  c="$RED" ;;
    DISCREP)  c="$RED" ;;
    REFUSED)  c="$RED" ;;
    NOTRUN)   c="$YEL" ;;
    CACHED)   c="$GRN" ;;
    UNPARSED) c="$YEL" ;;
    *)        c="" ;;
  esac
  printf '%b%-9s%b %-52s %6s %6s %5s %7s\n' "$c" "$st" "$OFF" "$nm" "$pp" "$ff" "$ee" "$tt"
done
for j in $(seq 0 $((${#SKIP[@]} - 1))); do
  [ "${#SKIP[@]}" -eq 0 ] && break
  printf '%b%-9s%b %-52s %6s %6s %5s %7s\n' "$DIM" SKIPPED "$OFF" "$(basename "${SKIP[$j]}")" "-" "-" "-" "-"
done

# ── LOUD SECTIONS ─────────────────────────────────────────────────────────────────────────
echo ""
# a red whose solo re-run the disk floor refused was NOT reproduced alone: say so, instead of repeating the usual claim
FAILED_NOTE="reproduced running alone"
[ "$DISK_RETRIES_SKIPPED" -eq 0 ] || FAILED_NOTE="some NOT re-run alone: the disk floor stopped the re-runs"
if [ "$n_fail" -gt 0 ]; then
  echo "${RED}${BLD}FAILED (${n_fail})${OFF} — ${FAILED_NOTE}:"
  for x in ${FAILED[@]+"${FAILED[@]}"}; do echo "  bash test/$x"; done
  echo ""
fi
if [ "$n_timeout" -gt 0 ]; then
  echo "${RED}${BLD}TIMEOUT (${n_timeout})${OFF} — killed at the suite's budget, process group reaped:"
  for x in ${TIMEDOUT[@]+"${TIMEDOUT[@]}"}; do
    printf '  %-56s %s\n' "bash test/${x%%|*}" "(budget ${x#*|}s)"
  done
  echo ""
fi
if [ "$n_discrep" -gt 0 ]; then
  echo "${RED}${BLD}DISCREPANCY (${n_discrep})${OFF} — printed failures but exited 0 (a SILENT red):"
  for x in ${DISCREP[@]+"${DISCREP[@]}"}; do echo "  $x"; done
  echo ""
fi
if [ "$DISK_HIT" -eq 1 ]; then
  echo "${RED}${BLD}DISK FLOOR${OFF} — free disk fell under the floor during the sweep (${DISK_HIT_PHASE} before ${DISK_HIT_BEFORE}), so it stopped starting suites:"
  echo "  ${DISK_HIT_MSG}"
  if [ "$n_refused" -gt 0 ]; then
    echo "  ${n_refused} suite(s) were never started (REFUSED, non-green); the next incremental sweep carries them forward:"
    for x in "${REFUSED[@]:0:15}"; do echo "    bash test/$x"; done
    [ "$n_refused" -le 15 ] || echo "    ... and $((n_refused - 15)) more (all of them are in the receipt: non_green_suites)"
  fi
  [ "$DISK_RETRIES_SKIPPED" -eq 0 ] || echo "  ${DISK_RETRIES_SKIPPED} red suite(s) were NOT re-run alone: their result above is the parallel run's."
  echo "  Free space first (hmd system-health, or the mac-deep-clean skill), or lower HMD_MIN_FREE_PCT / HMD_TEST_MIN_FREE_GB on purpose, then run the sweep again."
  echo ""
fi
if [ "$n_unsound" -gt 0 ]; then
  echo "${RED}${BLD}CLOSURE UNSOUND (${n_unsound})${OFF} — an audited suite FAILED although its closure hash had not changed: the cache served a green the suite no longer earns, so its closure misses something it reads."
  echo "  The whole suite cache was PURGED (the next sweep is cold). Pin each suite so it always re-runs -- add {\"<suite>\": {\"always_run\": true}} to test/closure-hints.json and commit it -- or fix the closure (bin/lib/suite_closure.py):"
  for x in ${UNSOUND[@]+"${UNSOUND[@]}"}; do echo "  bash test/$x"; done
  echo ""
fi
if [ "$n_notrun" -gt 0 ]; then
  echo "${RED}${BLD}FAIL-FAST${OFF} — stopped after ${FF_TRIP_NAME} was red; ${n_notrun} suite(s) were never started (NOTRUN). This run is ABORTED, not a sweep: the push gate and release/ship.sh refuse its receipt."
  for x in "${NOTRUN[@]:0:15}"; do echo "    bash test/$x"; done
  [ "$n_notrun" -le 15 ] || echo "    ... and $((n_notrun - 15)) more (all of them are in the receipt: not_run_suites)"
  echo ""
fi
if [ "$n_unparsed" -gt 0 ]; then
  echo "${YEL}${BLD}UNPARSED (${n_unparsed})${OFF} — exit 0 but no 'N passed, M failed' line; counts UNKNOWN, not assumed pass:"
  for x in ${UNPARSED[@]+"${UNPARSED[@]}"}; do echo "  bash test/$x"; done
  echo ""
fi
if [ "${#FLAKY[@]}" -gt 0 ]; then
  echo "${YEL}${BLD}FLAKY-UNDER-LOAD (${#FLAKY[@]})${OFF} — red under --jobs $JOBS, green alone (shared-state contention); counted GREEN, recorded in the receipt (flaky_under_load) with the parallel run's failing lines$([ "$CACHE_ON" -eq 0 ] || echo ", and its solo green goes into the suite cache marked flaky_under_load (the next sweep re-runs it)"):"
  for x in ${FLAKY[@]+"${FLAKY[@]}"}; do echo "  bash test/$(basename "$x")"; done
  echo ""
fi
if [ "${#SKIP[@]}" -gt 0 ]; then
  echo "${BLD}SKIPPED — live/credentialed (${#SKIP[@]})${OFF}  re-run with --include-live:"
  for j in $(seq 0 $((${#SKIP[@]} - 1))); do
    printf '  %-46s %s\n' "$(basename "${SKIP[$j]}")" "${SKIP_WHY[$j]}"
  done
  echo ""
fi
if [ "$n_treeviol" -gt 0 ]; then
  echo "${RED}${BLD}TREE INTEGRITY VIOLATION (${n_treeviol})${OFF} — the working tree was NOT the same after the run as before it:"
  cat "$WORK/tree-report.txt"
  echo "  this is a REAL CORRUPTION SIGNAL, not advisory — a suite wrote where only a human or git should."
  echo ""
fi
if [ "$n_realhome" -gt 0 ]; then
  echo "${RED}${BLD}REAL HOME WRITTEN (${n_realhome})${OFF} — the account's own heimdall home (${ACCOUNT_HOME}/.heimdall: app/pair-optin, app/relay-approved, or a sandbox's record in app/account, continue/ or handoff/) was NOT the same after the run as before it. Every suite is handed a stand-in for it (HMD_TEST_CANONICAL_HOME), so a write here went around that (a child started with env -i, a suite that unset it, a HOME it did not sandbox) or came from something beside the sweep. Nothing was removed or restored:"
  cat "$WORK/real-home-report.txt"
  echo ""
fi
# TMP LEAK (fails the run) / TMP LEFTOVERS and TMP OUTSIDE TMPDIR (loud warnings): the text comes from hmd_test_tmp_guard.
if [ -s "$WORK/tmp-section.txt" ]; then cat "$WORK/tmp-section.txt"; echo ""; fi

# ── SUMMARY ───────────────────────────────────────────────────────────────────────────────
echo "--------------------------------------------------------------------------------------"
echo "suites: $((TO_RUN - n_refused - n_notrun)) ran, ${#SKIP[@]} skipped (live), ${DISCOVERED} discovered of ${GLOB_COUNT} globbed"
echo "        ${GRN}${n_pass} pass${OFF}  ${RED}${n_fail} fail${OFF}  ${RED}${n_timeout} timeout${OFF}  ${RED}${n_discrep} discrepancy${OFF}  ${YEL}${n_unparsed} unparsed${OFF}"
echo "assertions: ${tot_p} passed, ${tot_f} failed  (parsed detail; exit codes above are authoritative)"
echo "wall clock: ${ELAPSED}s"
if [ "$CACHE_ON" -eq 1 ]; then
  _oldest="$(printf '%s' "${CACHE_JSON:-null}" | jq -r '.oldest_entry_age_days // "-"' 2>/dev/null || echo -)"
  echo "cache: ${N_FRESH} fresh, ${n_cached} cached (audited ${N_AUDITED_RAN}), oldest ${_oldest}d"
  [ "$N_FLAKYLAST" -eq 0 ] || echo "cache: re-running ${N_FLAKYLAST} suite$([ "$N_FLAKYLAST" -eq 1 ] || echo s) flaky last time: $(_flakylast_list)"
  [ "$CACHE_STORE_FAIL" -eq 0 ] || echo "${YEL}cache: ${CACHE_STORE_FAIL} green result(s) could not be stored (reasons: ${CACHE_TMP}/store.err)${OFF}"
fi
echo "load avg:   start ${LOAD_START_DISP} (1m/5m/15m) -> end ${LOAD_END_DISP} (1m/5m/15m)   cpu_count=${NCPU:-n/a}"
if [ "$n_notrun" -gt 0 ]; then
  echo "${RED}sweep kind: ABORTED by --fail-fast after ${FF_TRIP_NAME} (${n_notrun} suite(s) never started; it was meant to be ${SWEEP_KIND}) -- recorded as kind=aborted, which the push gate and release/ship.sh refuse${OFF}"
elif [ "$SWEEP_KIND" = incremental ]; then
  echo "sweep kind: incremental (chained to the full green at ${INC_BASE_SHA:0:12}; ${INC_SELECTED} of ${GLOB_COUNT} suites selected; the push gate accepts this receipt, release/ship.sh does not)"
elif [ -n "$ESC_REASON" ]; then
  echo "sweep kind: full (escalated from --since-green: ${ESC_REASON})"
elif [ "$SWEEP_KIND" = filtered ]; then
  echo "sweep kind: filtered (/${FILTER}/ -- a subset: recorded in receipts/last-filtered.json, never read by the push gate)"
else
  echo "sweep kind: full"
fi
if [ "$n_treeviol" -eq 0 ]; then
  echo "tree-integrity: clean (before/after git status match; no tracked file touched, no root litter, no new stash)"
else
  echo "${RED}tree-integrity: VIOLATED (${n_treeviol} finding(s) -- see TREE INTEGRITY VIOLATION above)${OFF}"
fi
if [ -z "$ACCOUNT_HOME" ]; then
  echo "real-home: not checked (no absolute account home: the account database names none, or HMD_TEST_ACCOUNT_HOME is not an absolute path)"
elif [ "$n_realhome" -eq 0 ]; then
  echo "real-home: untouched (${ACCOUNT_HOME}/.heimdall/app/{pair-optin,relay-approved} and sandbox records in app/account, continue/, handoff/: ${n_account_entries} entr$([ "$n_account_entries" = 1 ] && echo y || echo ies), none new, changed or gone)"
else
  echo "${RED}real-home: WRITTEN (${n_realhome} change(s) under ${ACCOUNT_HOME}/.heimdall -- see REAL HOME WRITTEN above)${OFF}"
fi
if [ "$DISK_HIT" -eq 1 ]; then
  echo "${RED}disk floor: TRIPPED before ${DISK_HIT_BEFORE} (${DISK_HIT_PHASE}) -- ${n_refused} suite(s) REFUSED, ${DISK_RETRIES_SKIPPED} re-run(s) skipped (see DISK FLOOR above)${OFF}"
fi
if [ -s "$WORK/tmp-summary.txt" ]; then cat "$WORK/tmp-summary.txt"; fi
if [ -n "$EVIDENCE" ]; then
  echo "evidence:   ${EVIDENCE}   (${#NONGREEN[@]} non-green suite output(s) + INDEX.txt — kept, not deleted)"
  for e in ${NONGREEN[@]+"${NONGREEN[@]}"}; do
    ei="${e%%|*}"; erest="${e#*|}"; ename="${erest%%|*}"; estatus="${erest#*|}"
    printf '  %-9s %-52s %s\n' "$estatus" "$ename" "${EVIDENCE}/${ename%.test.sh}.${estatus}.out"
    if [ -s "${EVIDENCE}/${ename%.test.sh}.${estatus}.badlines.txt" ]; then
      sed 's/^/        /' "${EVIDENCE}/${ename%.test.sh}.${estatus}.badlines.txt"
    fi
  done
fi

BAD=$((n_fail + n_timeout + n_discrep + n_treeviol + ${ORPHAN_SURVIVORS:-0} + ${TMP_FINDINGS:-0} + n_refused + n_unsound + n_realhome))

# archive_full_green -- keep an atomic copy of the green FULL receipt just written as receipts/full-green/<head_sha>.json, and prune that directory to the newest FULL_GREEN_KEEP.
# WHY: last-full-green.json is the chain anchor and every later green sweep replaces it, but release/ship.sh --npm-only and --release-only grade the commit a TAG names, after the fact: a release that was
# swept green could no longer be published once main had been swept again, because the one receipt on file graded a commit past the tag. ship.sh tries these copies next, under the checks the anchor gets.
# The head sha becomes a file name, so only what git prints for a commit (40 or 64 hex digits) is accepted. Newest = latest modification time: each copy is moved into place when its sweep ends.
# Prints the path on success, returns 1 on anything it cannot do; the caller says so. The archive is a record, never a reason to fail the sweep.
FULL_GREEN_KEEP=20
archive_full_green() {
  local dir="$RECEIPT_DIR/full-green" tmp old
  [[ "$RECEIPT_HEAD_SHA" =~ ^([0-9a-f]{40}|[0-9a-f]{64})$ ]] || return 1
  mkdir -p "$dir" 2>/dev/null || return 1
  tmp="$dir/.$RECEIPT_HEAD_SHA.$$"
  if ! { cp "$RECEIPT_FILE" "$tmp" 2>/dev/null && mv "$tmp" "$dir/$RECEIPT_HEAD_SHA.json" 2>/dev/null; }; then
    rm -f "$tmp" 2>/dev/null
    return 1
  fi
  echo "full-green archive: $dir/$RECEIPT_HEAD_SHA.json (the newest $FULL_GREEN_KEEP are kept; release/ship.sh reads them when a later sweep has replaced the anchor)"
  # shellcheck disable=SC2012  # the names are <hex>.json, so ls -t (newest first) cannot be misled, and find has no portable newest-first order
  ls -t "$dir"/*.json 2>/dev/null | tail -n +"$((FULL_GREEN_KEEP + 1))" | while IFS= read -r old; do rm -f "$old" 2>/dev/null; done
  return 0
}

# ── SWEEP RECEIPT ─────────────────────────────────────────────────────────────────────────
# Turns "the sweep is green" into a checkable FACT instead of a claim. Three real
# overclaims shipped this session from reporting LAST-KNOWN state as CURRENT state: work
# called "queued" with no queue behind it, a tool called "landed" that was dead code with
# no live entry point, a sweep called "running now" that had actually exited three hours
# earlier. bin/heimdall-state check-quality-gates reads this file and BLOCKS `git push`
# when it is missing, stale (HEAD moved since), recorded a dirty tree, or recorded a
# nonzero exit code — see cmd_check_quality_gates there. Written UNCONDITIONALLY, pass or
# fail, so a red run can never leave a stale green receipt sitting in place.
# SWEEP RECEIPT PATH — kept in sync across test/run-all.sh (here, the writer),
# bin/heimdall-state cmd_check_quality_gates (the gate), bin/heimdall-delivery-audit
# print_section_b (the reporter). grep 'receipts/last-sweep.json' to find all three.
RECEIPT_RC=0; [ "$BAD" -gt 0 ] && RECEIPT_RC=1
# RECEIPT_HOME / RECEIPT_DIR / RECEIPT_FILE / RECEIPT_REPO_CANON are set near the top (the sweep lock lives in the same dir).
# A FILTERED run grades a subset of the suites. It must NOT replace the receipt the push gate reads -- a subset's green is not a
# sweep's green, and overwriting a green full receipt of this very HEAD would only buy one more full sweep -- and it can never
# anchor an incremental chain, so its receipt goes to a file of its own.
[ "$SWEEP_KIND" = filtered ] && RECEIPT_FILE="$RECEIPT_DIR/last-filtered.json"
if command -v jq >/dev/null 2>&1; then
  # head_sha is the commit the sweep STARTED on (SWEEP_HEAD_START), never the HEAD read now. When the two differ a commit landed mid-sweep: the receipt keeps naming the start commit, records where HEAD
  # went (head_moved_to), and is neither anchored nor archived below.
  RECEIPT_HEAD_NOW="$(git -C "$REPO" rev-parse HEAD 2>/dev/null || echo "")"
  RECEIPT_HEAD_SHA="$SWEEP_HEAD_START"
  # A HEAD that is somewhere else is a move (head_moved_to, not release-grade) unless every commit in between touched only the hooks' own paths (_sweep_head_moved): then the tree the suites ran
  # against is the one the receipt names, the receipt stays as it is, and the run says so below (HEAD_HOOK_ONLY).
  HEAD_MOVED=false; HEAD_HOOK_ONLY=false
  if _sweep_head_moved "$SWEEP_HEAD_START" "$RECEIPT_HEAD_NOW"; then HEAD_MOVED=true
  elif [ "$RECEIPT_HEAD_NOW" != "$SWEEP_HEAD_START" ]; then HEAD_HOOK_ONLY=true
  fi
  # Canonical (symlink-resolved) toplevel, NOT a bare `cd && pwd` value: the reader
  # (bin/heimdall-state, bin/heimdall-delivery-audit) compares against its own
  # `git rev-parse --show-toplevel`, which resolves symlinks. Under macOS $TMPDIR
  # (/var/folders/... -> /private/var/folders/...) a logical $REPO and git's
  # canonical toplevel are the same directory but different strings, which false-
  # positived the repo-mismatch check in test/sweep-receipt-gate.test.sh case C.
  # (RECEIPT_REPO_CANON itself is computed near the top: the sweep lock records it too.)
  # tree_clean means "no uncommitted CODE" -- not "zero bytes of git-status
  # output". A modified/staged/deleted TRACKED entry always counts, in ANY
  # directory, with no exemption: that is exactly "this green does not describe
  # committed code". A brand-new UNTRACKED entry normally counts too, for the
  # same reason (an uncommitted new source file that made the run pass is the
  # textbook stale green this receipt exists to catch) -- EXCEPT the TEAM MODE
  # coordination-substrate directories .gitignore itself carves out as shared,
  # git-backed runtime state (see the `!.planning/ledger/checkpoints/` etc.
  # blocks there): ledger/activity, ledger/collisions, ledger/verdicts,
  # ledger/checkpoints, and journal/. Hooks publish scrubbed, secret-free
  # snapshots there continuously and INDEPENDENTLY of any sweep, then a
  # separate "session-end checkpoint" commit lands them later -- not code any
  # suite reads as input. Without this carve-out, tree_clean can go
  # permanently false the moment any hook happens to publish mid-sweep, for a
  # repo state nothing is actually wrong with -- a gate that can never be
  # green is as useless as one that's always green. Only the UNTRACKED (`??`)
  # form of these exact paths is exempt; a MODIFIED entry (`M`, ` M`, etc.)
  # under the same directories is a real edit to already-committed state and
  # still fails, same as anywhere else.
  # REVISED 2026-09-19 -- the "only the UNTRACKED form is exempt" rule above
  # was measured to make the gate permanently red on this repo, so the
  # exemption now covers the MODIFIED form of the same paths too. Mechanism:
  # bin/heimdall-checkpoint writes .planning/ledger/checkpoints/{slug}.json
  # with the CURRENT head_sha + updated_at, and this repo's own PostToolUse
  # hooks run it after every commit. Once any commit has tracked that file
  # (the heimdall-wip checkpoints do exactly that), the sequence is: commit ->
  # hook rewrites the file for the new HEAD -> ` M` -> commit it -> hook
  # rewrites it again for THAT HEAD -> ` M`. Three consecutive full sweeps
  # (10,124/0 each) were refused as "DIRTY tree" over this one file, whose
  # only diff was head_sha/updated_at. A file whose content is a function of
  # HEAD is structurally one commit behind and can never be clean AT HEAD; the
  # argument that a modified tracked entry "is a real edit to committed state"
  # does not hold when the modification IS the publishing the carve-out was
  # written for. Deletions (` D`) under these paths still count as dirty --
  # nothing publishes by deleting a record. Everything outside these exact
  # directories is unchanged: a modified bin/, test/, or hooks/ entry still
  # fails, which is the property test/sweep-receipt-gate.test.sh pins.
  # Also exempt: this script's OWN receipt directory when it lives inside the repo
  # (`.heimdall/receipts/`, surfacing as `?? .heimdall/` when nothing else is in
  # there yet). The grader creating its output dir must never count as dirt in the
  # tree it is grading -- in the real repo .gitignore hides it, but a hermetic
  # fixture without that ignore saw tree_clean go false on every run after the
  # first, purely from the previous run's receipt (found via
  # test/sweep-receipt-gate.test.sh A14b, 2026-09-19). Untracked form only: a
  # tracked, modified file under .heimdall/ is still someone's edit.
  # This first grep's pattern now comes from the shared _hook_owned_path (defined next to
  # _status_snapshot above) instead of a separately hand-maintained copy — see that
  # function's own comment for the full 2026-09-21 incident this de-duplication fixes.
  # _receipt_dirty_lines filters the git-status snapshot it is handed on stdin. tree_clean is the AND of two readings: the tree NOW, and the tree the sweep STARTED on (the snapshot taken before the first
  # suite, status-before.txt). A sweep that began on a dirty tree graded that tree for part of its run, whatever the tree looks like once the dirt is gone (an unreadable snapshot is not clean).
  _receipt_dirty_lines() {
    grep -Ev "$(_hook_owned_path)" \
      | grep -Ev '^\?\? \.heimdall/(receipts/)?$'
  }
  RECEIPT_TREE_CLEAN=false
  if [ -r "$WORK/status-before.txt" ] && [ -z "$(_receipt_dirty_lines < "$WORK/status-before.txt")" ] && [ -z "$(_status_snapshot | _receipt_dirty_lines)" ]; then RECEIPT_TREE_CLEAN=true; fi
  # New receipt fields. non_green_suites feeds the NEXT incremental run's carry-forward; flaky_under_load keeps what the parallel
  # run printed for a suite that then passed alone, so "counted green" never means "hidden"; an incremental receipt records
  # exactly what the push gate re-checks (see bin/lib/sweep-chain.sh).
  # (the suites the disk floor refused are non-green too: named here so the next incremental sweep carries them forward)
  NONGREEN_JSON="$( { printf '%s\n' ${NONGREEN[@]+"${NONGREEN[@]}"} | awk -F'|' 'NF > 1 {print $2}'; [ "$n_refused" -eq 0 ] || printf '%s\n' "${REFUSED[@]}"; } | jq -R . | jq -s . 2>/dev/null || echo '[]')"
  FLAKY_JSON='[]'
  if [ "${#FLAKY_IDX[@]}" -gt 0 ]; then
    : > "$WORK/flaky.ndjson"
    for fx in "${FLAKY_IDX[@]}"; do
      fx_lines="$(LC_ALL=C sed $'s/\033\\[[0-9;]*[a-zA-Z]//g' "$WORK/$fx.out.parallel" 2>/dev/null | grep -E '^[[:space:]]*(FAIL|bad)[[:space:]]' | head -n 3 | sed 's/^[[:space:]]*//')" || true
      jq -nc --arg suite "$(basename "${RUN[$fx]}")" --argjson pe "$(cat "$WORK/$fx.rc.parallel" 2>/dev/null || echo 1)" \
        --argjson se "$(cat "$WORK/$fx.rc" 2>/dev/null || echo 0)" --arg lines "$fx_lines" \
        '{suite:$suite, parallel_exit:$pe, solo_exit:$se, parallel_fail_lines:($lines | split("\n") | map(select(length > 0)))}' \
        >> "$WORK/flaky.ndjson" 2>/dev/null || true
    done
    FLAKY_JSON="$(jq -s '.' "$WORK/flaky.ndjson" 2>/dev/null || echo '[]')"
  fi
  # Temp-dir accounting: [{suite, bytes, entries, sample}] and [{path, bytes, mtime, suites}] built from the guard's TSV files.
  TMP_LEAKS_JSON='[]'; TMP_OUTSIDE_JSON='[]'; TMP_ON_JSON=false; TMP_DIRS_JSON='{}'; TMP_SOCK_JSON=null
  if [ "${TMP_GUARD_RAN:-0}" = 1 ]; then
    TMP_ON_JSON=true
    TMP_DIRS_JSON="$(jq -R -s 'split("\n") | map(select(length > 0) | split("\t") | {(.[0]): .[1]}) | add // {}' "$WORK/tmp-dirs.tsv" 2>/dev/null || echo '{}')"
    TMP_SOCK_JSON="$(jq -n --arg dir "${SOCK_DIR:-}" --argjson headroom "${SOCK_HEADROOM:-null}" --argjson need "${SOCK_NEED:-null}" --argjson target "${SOCK_TARGET:-null}" '{dir: $dir, headroom: $headroom, need: $need, target: $target}' 2>/dev/null || echo null)"
    TMP_LEAKS_JSON="$(jq -R -s 'split("\n") | map(select(length > 0) | split("\t") | {suite: .[0], bytes: (.[1] | tonumber), entries: (.[2] | tonumber), sample: (.[3] // "")})' "$WORK/tmp-leaks.tsv" 2>/dev/null || echo '[]')"
    TMP_OUTSIDE_JSON="$(jq -R -s 'split("\n") | map(select(length > 0) | split("\t") | {path: .[0], bytes: (.[1] | tonumber), mtime: (.[2] | tonumber), suites: (.[3] | split(" "))})' "$WORK/tmp-outside.tsv" 2>/dev/null || echo '[]')"
  fi
  # The disk floor, only when it tripped (see "DISK FLOOR BETWEEN SUITES"): a receipt of a sweep the floor never touched keeps exactly the keys it always had.
  DISK_FLOOR_JSON=null
  if [ "$DISK_HIT" -eq 1 ]; then
    DISK_FLOOR_JSON="$(jq -n --arg reason "$DISK_HIT_MSG" --arg before "$DISK_HIT_BEFORE" --arg phase "$DISK_HIT_PHASE" --argjson skipped "$DISK_RETRIES_SKIPPED" \
      '{reason:$reason, before:$before, phase:$phase, retries_skipped:$skipped}' 2>/dev/null || echo null)"
  fi
  SUITES_RUN_JSON=null; SELECTION_JSON=null
  if [ "$SWEEP_KIND" = incremental ]; then
    SUITES_RUN_JSON="$(printf '%s\n' ${RUN[@]+"${RUN[@]}"} | awk 'NF {n = split($0, a, "/"); print a[n]}' | jq -R . | jq -s . 2>/dev/null || echo '[]')"
    SELECTION_JSON="$(jq -n --arg reason "$INC_REASON" --arg head "$INC_HEAD_SHA" --argjson files "$INC_FILES" \
      --argjson sel "$INC_SELECTED" --argjson disc "$GLOB_COUNT" --argjson epoch "$INC_NOW" --argjson mf "$INC_MAX_FILES" \
      --argjson mp "$INC_MAX_PCT" --argjson md "$INC_MAX_DAYS" --argjson mc "$INC_MAX_COMMITS" \
      '{reason:$reason, analyzed_head_sha:$head, files_changed:$files, suites_selected:$sel, suites_discovered:$disc,
        finished_epoch:$epoch, limits:{max_files:$mf, max_selected_pct:$mp, max_base_days:$md, max_base_commits:$mc}}' 2>/dev/null || echo null)"
  fi
  # A run --fail-fast stopped before every suite ran is kind=aborted: exit_code 1, never the anchor, refused by name by the push gate and release/ship.sh. aborted{} says who stopped it and what the
  # run was meant to be; not_run_suites names every suite that never started (these, and the disk floor's REFUSED ones), which the failed-first order must not mistake for failed ones.
  # The suite cache's part of the receipt (see "Suite cache" at the top). full_equivalent: every non-live suite is green AND has its record, so verify-receipt can re-derive the claim.
  # The totals count the cached suites too: a cache-composed sweep is a full sweep, the cache block says how it was composed.
  FULL_EQ=false; CACHE_RECEIPT_JSON=null; FULL_EQ_JSON=null; AMENDED_JSON='[]'
  SUITES_TOTAL=$((TO_RUN + n_cached)); SUITES_PASSED=$((n_pass + n_cached)); ASSERT_PASSED=$((tot_p + CACHED_ASSERT))
  if [ "$CACHE_ON" -eq 1 ]; then
    { printf '%s\n' ${CACHED[@]+"${CACHED[@]}"}; for s in ${RUN[@]+"${RUN[@]}"}; do [ -n "$(live_reason "$s")" ] || printf '%s\n' "${s##*/}"; done; } | grep . | LC_ALL=C sort -u > "$CACHE_TMP/scope.txt"
    if [ -n "$CACHE_JSON" ]; then
      CACHE_RECEIPT_JSON="$CACHE_JSON"
      if [ "$RECEIPT_RC" = 0 ] && [ "$n_notrun" -eq 0 ] && [ "$n_refused" -eq 0 ] && cmp -s "$CACHE_TMP/scope.txt" "$CACHE_TMP/green.txt"; then FULL_EQ=true; fi
    else
      # never a receipt that looks like a legacy full sweep: a cache-composed run always writes a cache object, and this one fails verify-receipt by name
      CACHE_RECEIPT_JSON="$(jq -nc --arg e "${CACHE_COMPOSE_ERR:-the cache block could not be built}" '{mode:"closure", error:$e}')"
    fi
    FULL_EQ_JSON="$FULL_EQ"
    if [ "$FAILED_ONLY" -eq 1 ] && [ -n "$AMEND_FROM" ]; then
      # what the amend re-ran because it was red or had no valid entry; the audit sample is counted in cache.audited
      AMENDED_JSON="$(printf '%s\n' ${RUN[@]+"${RUN[@]}"} | awk -v aud="$CACHE_TMP/audit.txt" 'BEGIN { while ((getline l < aud) > 0) A[l] = 1 } NF { n = split($0, a, "/"); if (!(a[n] in A)) print a[n] }' | LC_ALL=C sort | jq -R . | jq -sc . 2>/dev/null || echo '[]')"
    fi
  fi
  RECEIPT_KIND="$SWEEP_KIND"; ABORTED_JSON=null
  if [ "$n_notrun" -gt 0 ]; then
    RECEIPT_KIND=aborted
    ABORTED_JSON="$(jq -n --arg of "$SWEEP_KIND" --arg after "$FF_TRIP_NAME" --argjson n "$n_notrun" '{reason:"fail-fast", of_kind:$of, after_suite:$after, suites_not_run:$n}' 2>/dev/null || echo null)"
  fi
  NOT_RUN_JSON="$( { [ "$n_refused" -eq 0 ] || printf '%s\n' "${REFUSED[@]}"; [ "$n_notrun" -eq 0 ] || printf '%s\n' "${NOTRUN[@]}"; } | jq -R . | jq -s -c . 2>/dev/null || echo '[]')"
  # Last known duration per suite, whole seconds (it orders the next run): this run's, merged over the previous receipt's -- a suite this run did not start keeps its last figure -- and pruned to
  # the suites that still exist in test/.
  PREV_DURS="$(printf '%s' "${PREV_RECEIPT:-null}" | jq -c '(.suite_durations // {}) | if type == "object" then . else {} end' 2>/dev/null || true)"
  [ -n "$PREV_DURS" ] || PREV_DURS='{}'
  LIVE_NAMES="$(for s in "$REPO"/test/*.test.sh; do printf '%s\n' "${s##*/}"; done | jq -R . | jq -s -c . 2>/dev/null || echo '[]')"
  SUITE_DUR_JSON="$(jq -R -s -c --argjson prev "$PREV_DURS" --argjson live "$LIVE_NAMES" \
    '$prev + (split("\n") | map(select(length > 0) | split("\t") | {(.[0]): (.[1] | tonumber)}) | add // {}) | with_entries(select(.key as $k | $live | index($k) != null))' \
    "$WORK/durations.tsv" 2>/dev/null || true)"
  [ -n "$SUITE_DUR_JSON" ] || SUITE_DUR_JSON="$PREV_DURS"
  if mkdir -p "$RECEIPT_DIR" 2>/dev/null; then
    RECEIPT_TMP="$(mktemp "$RECEIPT_DIR/.last-sweep.XXXXXX" 2>/dev/null || true)"
    if [ -n "$RECEIPT_TMP" ] && jq -n \
      --arg finished_at "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" \
      --arg repo "$RECEIPT_REPO_CANON" \
      --arg head_sha "$RECEIPT_HEAD_SHA" \
      --arg head_end "$RECEIPT_HEAD_NOW" --argjson head_moved "$HEAD_MOVED" \
      --argjson tree_clean "$RECEIPT_TREE_CLEAN" \
      --argjson exit_code "$RECEIPT_RC" \
      --argjson suites_total "$SUITES_TOTAL" \
      --argjson suites_passed "$SUITES_PASSED" \
      --argjson suites_failed "$n_fail" \
      --argjson suites_timeout "$n_timeout" \
      --argjson suites_discrepancy "$n_discrep" \
      --argjson suites_unparsed "$n_unparsed" \
      --argjson assertions_passed "$ASSERT_PASSED" \
      --argjson assertions_failed "$tot_f" \
      --argjson duration_s "$ELAPSED" \
      --argjson load_start_1m "$(_load_field "$LOAD_START" 1)" \
      --argjson load_start_5m "$(_load_field "$LOAD_START" 2)" \
      --argjson load_start_15m "$(_load_field "$LOAD_START" 3)" \
      --argjson load_end_1m "$(_load_field "$LOAD_END" 1)" \
      --argjson load_end_5m "$(_load_field "$LOAD_END" 2)" \
      --argjson load_end_15m "$(_load_field "$LOAD_END" 3)" \
      --argjson cpu_count "${NCPU:-null}" \
      --arg kind "$RECEIPT_KIND" \
      --argjson durs "$SUITE_DUR_JSON" --argjson not_run "$NOT_RUN_JSON" --argjson aborted "$ABORTED_JSON" \
      --arg esc_reason "$ESC_REASON" \
      --arg base_full_sha "$INC_BASE_SHA" \
      --argjson suites_run "$SUITES_RUN_JSON" \
      --argjson selection "$SELECTION_JSON" \
      --argjson flaky "$FLAKY_JSON" \
      --argjson nongreen "$NONGREEN_JSON" \
      --argjson tmp_leaks "$TMP_LEAKS_JSON" --argjson tmp_outside "$TMP_OUTSIDE_JSON" --argjson tmp_on "$TMP_ON_JSON" --argjson tmp_dirs "$TMP_DIRS_JSON" --argjson tmp_sock "$TMP_SOCK_JSON" --arg tmp_root "${TMP_ROOT:-}" \
      --argjson suites_refused "$n_refused" --argjson disk_floor "$DISK_FLOOR_JSON" \
      --argjson cache "$CACHE_RECEIPT_JSON" --argjson fulleq "$FULL_EQ_JSON" --arg amend_from "$AMEND_FROM" --argjson amended "$AMENDED_JSON" \
      '{finished_at:$finished_at, repo:$repo, head_sha:$head_sha, tree_clean:$tree_clean,
        exit_code:$exit_code, suites_total:$suites_total, suites_passed:$suites_passed,
        suites_failed:$suites_failed, suites_timeout:$suites_timeout,
        suites_discrepancy:$suites_discrepancy, suites_unparsed:$suites_unparsed,
        assertions_passed:$assertions_passed, assertions_failed:$assertions_failed,
        duration_s:$duration_s,
        load_start_1m:$load_start_1m, load_start_5m:$load_start_5m, load_start_15m:$load_start_15m,
        load_end_1m:$load_end_1m, load_end_5m:$load_end_5m, load_end_15m:$load_end_15m,
        cpu_count:$cpu_count, kind:$kind, flaky_under_load:$flaky, non_green_suites:$nongreen}
       + (if $tmp_on then {tmp_leaks:$tmp_leaks, tmp_outside:$tmp_outside, tmp_root:$tmp_root, tmp_dirs:$tmp_dirs, tmp_sock:$tmp_sock} else {} end)
       + (if $disk_floor != null then {suites_refused:$suites_refused, disk_floor:$disk_floor} else {} end)
       + (if $kind == "incremental" then {base_full_sha:$base_full_sha, suites_run:$suites_run, selection:$selection} else {} end)
       + (if $esc_reason != "" then {escalated_from:"since-green", escalation_reason:$esc_reason} else {} end)
       + (if ($not_run | length) > 0 then {not_run_suites:$not_run} else {} end)
       + (if $kind == "aborted" then {aborted:$aborted} else {} end)
       + (if $cache != null then {cache:$cache, full_equivalent:$fulleq} else {} end)
       + (if $amend_from != "" then {amended_from:$amend_from, amended:$amended} else {} end)
       + (if $head_moved then {head_moved_to:$head_end} else {} end)
       + {suite_durations:$durs}' > "$RECEIPT_TMP" 2>/dev/null; then
      if mv "$RECEIPT_TMP" "$RECEIPT_FILE" 2>/dev/null; then
        echo "sweep receipt: ${RECEIPT_FILE} (exit_code=${RECEIPT_RC}, head=${RECEIPT_HEAD_SHA:0:12}, tree_clean=${RECEIPT_TREE_CLEAN})"
        # Commits landed during the sweep and every one touched only the hooks' own journal and ledger records (_sweep_head_moved): not a move, and said so in one line -- never silently, as the push gate
        # does not read such a receipt silently either.
        if [ "$HEAD_HOOK_ONLY" = true ]; then
          echo "${DIM}run-all: HEAD advanced during the sweep (${RECEIPT_HEAD_SHA:0:12} -> ${RECEIPT_HEAD_NOW:0:12}, $(git -C "$REPO" rev-list --count "${RECEIPT_HEAD_SHA}..${RECEIPT_HEAD_NOW}" 2>/dev/null || echo '?') commit(s)): every one touches only the hooks' own journal and ledger records, which no suite reads -- not a move of the tree, so the receipt names ${RECEIPT_HEAD_SHA:0:12}, the commit the sweep started on, and stays release-grade${OFF}"
        fi
        # HEAD moved under the run (see SWEEP_HEAD_START): the receipt above names the commit the sweep STARTED on and stays a plain record. What makes a receipt release-grade is the anchor and the archive, and a
        # sweep that did not see one tree from its first suite to its last gets neither, green or not -- in every mode (suite cache, --cold, --failed, --no-cache): the cache path's own FULL_EQ only noticed it
        # through the entries its epilogue drops, and the receipt still named the new HEAD.
        if [ "$HEAD_MOVED" = true ]; then
          echo "${YEL}run-all: HEAD moved during the sweep (${RECEIPT_HEAD_SHA:0:12} -> ${RECEIPT_HEAD_NOW:0:12}): the receipt names ${RECEIPT_HEAD_SHA:0:12}, the commit the sweep started on, and is not release-grade -- it is not anchored or archived; sweep again on the final tree${OFF}"
        # The chain anchor: ONLY a green, clean, genuinely FULL sweep. Reds, incrementals and filtered runs never touch it.
        elif [ "$SWEEP_KIND" = full ] && [ "$RECEIPT_RC" = 0 ] && [ "$RECEIPT_TREE_CLEAN" = true ] && { [ "$CACHE_ON" -eq 0 ] || [ "$FULL_EQ" = true ]; }; then
          if cp "$RECEIPT_FILE" "$RECEIPT_DIR/.last-full-green.$$" 2>/dev/null && mv "$RECEIPT_DIR/.last-full-green.$$" "$RECEIPT_DIR/last-full-green.json" 2>/dev/null; then
            echo "full-green anchor: ${RECEIPT_DIR}/last-full-green.json (incremental sweeps chain to this; a release needs it)"
          else
            echo "${YEL}run-all: could not write last-full-green.json -- incremental sweeps will have no base to chain to${OFF}" >&2
          fi
          archive_full_green || echo "${YEL}run-all: could not archive this receipt under ${RECEIPT_DIR}/full-green -- release/ship.sh --npm-only and --release-only can then rest only on last-full-green.json, so a release of this commit has to be published before the next sweep replaces it${OFF}" >&2
        fi
      else
        echo "${YEL}run-all: could not move sweep receipt into place at ${RECEIPT_FILE}${OFF}" >&2
      fi
    else
      [ -n "$RECEIPT_TMP" ] && rm -f "$RECEIPT_TMP" 2>/dev/null
      echo "${YEL}run-all: could not write sweep receipt (jq build failed) — pre-push gate will see this as no receipt${OFF}" >&2
    fi
  else
    echo "${YEL}run-all: could not create ${RECEIPT_DIR} — sweep receipt NOT written${OFF}" >&2
  fi
else
  echo "${YEL}run-all: jq not found — sweep receipt NOT written (pre-push gate will see this as no receipt)${OFF}" >&2
fi

# ── LEGACY QUALITY-GATE FLAGS — best-effort, GREEN-only ─────────────────────────────────
# heimdall-state.json's tests_passing/dirty flags (bin/heimdall-state
# cmd_check_quality_gates reads both these AND the receipt above) predate the sweep
# receipt and are still checked alongside it. A green sweep genuinely means tests
# passed on this exact tree, so record that here too -- scoped to ONLY
# tests_passing/dirty, deliberately NOT the pre-existing `mark-clean` subcommand:
# `mark-clean` also force-sets lint_clean=true, which this sweep has no evidence
# for. bin/heimdall-stop-lint is the only honest writer of that flag (it runs a
# real linter over edited files at Stop) -- reusing `mark-clean` here would
# silently overwrite a real lint_clean=false finding with an unearned green,
# exactly the overclaim the receipt mechanism above exists to prevent. Gated on
# RECEIPT_RC (0 = BAD was 0 when that was computed), matching the receipt's own
# exit_code semantics exactly. Best-effort and silent when there is no
# heimdall-state.json in this checkout or the binary is missing -- state tracking
# is opt-in (`hmd init` owns creating it), never a reason to fail the sweep itself.
if [ "$RECEIPT_RC" = 0 ] && [ "$SWEEP_KIND" != filtered ] && [ -x "$REPO/bin/heimdall-state" ]; then
  ( cd "$REPO" && "$REPO/bin/heimdall-state" mark-tests-clean >/dev/null 2>&1 ) || true
fi

if [ "$BAD" -gt 0 ]; then
  if [ "$n_treeviol" -gt 0 ]; then
    echo "${RED}${BLD}RUN RED${OFF} — $BAD suite(s)/finding(s) not green, including $n_treeviol TREE INTEGRITY VIOLATION(s)."
  else
    echo "${RED}${BLD}RUN RED${OFF} — $BAD suite(s) not green."
  fi
  [ "$n_realhome" -gt 0 ] && echo "  real home: ${n_realhome} change(s) in the account's own heimdall home -- see REAL HOME WRITTEN above; nothing was removed or restored, and a suite must not reach it (the sweep hands each one a stand-in: HMD_TEST_CANONICAL_HOME)"
  [ "$n_refused" -gt 0 ] && echo "  disk floor: ${n_refused} suite(s) were never started (REFUSED) -- see DISK FLOOR above; free space, then run the sweep again"
  [ "$n_notrun" -gt 0 ] && echo "  --fail-fast: ${n_notrun} suite(s) were never started (NOTRUN) -- this was not a sweep, and its receipt is refused as one; fix the red, then run without --fail-fast"
  [ "$n_unsound" -gt 0 ] && echo "  CLOSURE UNSOUND: ${n_unsound} audited suite(s) failed with an unchanged closure -- see above; the suite cache was purged, so the next sweep is cold"
  [ "$CACHE_ON" -eq 1 ] && [ "$n_unsound" -eq 0 ] && echo "  every green of this run is already in the suite cache: fix the red, commit, then re-run -- only what the fix can reach runs again (bash test/run-all.sh --failed re-runs the red suites plus the audit sample, and its receipt is gate-grade)"
  [ "${TMP_FINDINGS:-0}" -gt 0 ] && echo "  temp-dir leaks: ${TMP_FINDINGS} finding(s) -- see TMP LEAK above; a suite must remove what it makes (trap 'rm -rf \"\$T\"' EXIT)"
  [ -n "$EVIDENCE" ] && echo "  read it: ${EVIDENCE}/INDEX.txt"
  exit 1
fi
if [ "$SWEEP_KIND" = incremental ]; then
  echo "${GRN}${BLD}RUN GREEN${OFF} — all ${TO_RUN} selected suites passed (incremental: ${INC_SELECTED} of ${GLOB_COUNT}, chained to the full green at ${INC_BASE_SHA:0:12}), tree untouched."
else
  if [ "$CACHE_ON" -eq 1 ]; then
    echo "${GRN}${BLD}RUN GREEN${OFF} — all ${TO_RUN} suites that ran passed, ${n_cached} served from the suite cache, tree untouched."
    [ "$FULL_EQ" = true ] || echo "  cache: the receipt is NOT full-equivalent (a suite has no cache record, e.g. a green the cache could not store, or the cache block could not be built): the gate and release/ship.sh will not take it. Run: bash test/run-all.sh --failed"
  else
    echo "${GRN}${BLD}RUN GREEN${OFF} — all ${TO_RUN} suites that ran passed, tree untouched."
  fi
fi
exit 0
