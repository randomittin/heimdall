#!/usr/bin/env bash
#
# selfscan.test.sh — scope + allowlist proofs for bin/heimdall-selfscan.
#
# heimdall-selfscan is the SHARED pre-push gate. It must police HEIMDALL's own
# history (secrets + identity allowlist + landmine lint) — and ONLY heimdall's.
# Two coupled defects this harness fences against:
#
#   BUG 1 — SCOPING. The gate is wired via core.hooksPath = a RELATIVE path, so
#   the native pre-push hook fires in EVERY repo that inherits that config. When
#   it fires while pushing an UNRELATED repo, the gate must NOT apply heimdall's
#   identity allowlist / secret rules to that foreign repo. It must detect that
#   it is not in the heimdall repo and stand down (exit 0) — the foreign repo's
#   own gates police the foreign repo.
#
#   BUG 2 — ALLOWLIST PARITY. heimdall ships its OWN secret-shaped detection
#   fixtures (the secret-scan corpus, the demo's runtime sk_live_, landmine test
#   strings). Bare `gitleaks detect` honors the repo's .gitleaks.toml allowlist
#   and reports those as 0 leaks. selfscan must scan the SAME way — honoring the
#   repo-top .gitleaks.toml — so the two AGREE. A config-blind selfscan reports
#   the fixtures as false-positive leaks and blocks every push.
#
#   BUG 3 — TREE BLINDNESS. The gate scanned HISTORY only. History mode and tree
#   mode see different surfaces, so a credential in a working-tree file could be
#   invisible to a gate that reported clean. Proof E fences that (full rationale
#   at the E block below).
#
#   BUG 4 — TREE OVER-REACH, the failure mode the fix for BUG 3 walked straight
#   into. `gitleaks --no-git` walks the FILESYSTEM, not the repo, so it also
#   reads untracked and .gitignored paths — none of which a push can carry. On a
#   real working copy that blocks every push on the developer's own local
#   credential, which gets the gate disabled and reopens BUG 3. The tree pass must
#   scan the PUSHABLE set. Proof F fences that (full rationale at the F block).
#
#   BUG 5 — MISATTRIBUTION. selfscan bundles FOUR independent verdicts (history
#   secrets, tree secrets, identities, landmines) into ONE exit code, and every
#   proof here used to read that bundled code as a stand-in for the one gate it
#   was actually about. So each proof silently asserted "all four gates are
#   clean". On 2026-08-04 three genuine strict-mode landmines in
#   bin/heimdall-modules turned SIX assertions in this file red, four of them
#   reporting "false positive in the new tree pass" for a tree pass that had
#   scanned ~12 MB and found nothing. The suite pointed at the wrong file, in the
#   wrong subsystem, owned by someone else. Worse, the anti-vacuous byte count
#   was read off selfscan's FINAL success line, so a block in any later gate
#   erased the proof that the tree had been scanned at all — the exact vacuity
#   ("clean" indistinguishable from "never ran") the floor exists to prevent,
#   reintroduced one level up. Fixed on both sides: selfscan now emits a
#   per-sub-gate verdict the moment each gate concludes, and every assertion below
#   reads THAT instead of the bundled exit code. The landmine gate — owned by
#   test/landmine-lint.test.sh — is reported here as a non-scoring NOTE.
#
#   BUG 6 — TREE FINGERPRINT BLINDNESS. The tree pass scanned its scratch copy by
#   ABSOLUTE path, so gitleaks fingerprinted every finding with the random scratch
#   directory baked in — a string no committed .gitleaksignore `file:rule:line`
#   entry can ever equal. A benign finding silenced for the history pass and for a
#   human's bare `gitleaks detect --no-git` stayed a finding in the one gate that
#   blocks a push. It surfaced 2026-10-02, when the relay import shipped the repo's
#   first global entries: history and the bare scan went clean, the tree pass kept
#   reporting both findings, and every pre-push went red. Proof G fences that.
#
# Eight proofs, all runnable, none skippable:
#
#   A. PARITY — bare `gitleaks detect --log-opts=--all` over heimdall's history
#      and heimdall-selfscan's history-SECRET verdict AGREE: both clean. selfscan
#      must not invent findings bare gitleaks does not see. Asserted against the
#      secret verdict specifically, because that is what BUG 2 is a claim about —
#      the bundled exit code also answers for identities and landmines, which
#      bare gitleaks never evaluates.
#
#   B. SCOPING — run the gate from an UNRELATED throwaway repo (foreign author,
#      benign content). The gate must NOT block on heimdall's internals: it must
#      recognize it is not the heimdall repo and exit 0.
#
#   C. STILL-DETECTS — under the SHIPPED .gitleaks.toml (the exact config the
#      gate honors), prove BOTH halves of "the allowlist is a scalpel, not a
#      blanket": (i) the SAME secret committed to a NON-fixture path (src/) IS
#      flagged (detection intact, allowlist narrow), AND (ii) a committed COPY of
#      that secret in an allowlisted fixture path is NOT flagged (the allowlist
#      works). The secret must be one gitleaks' DEFAULT ruleset actually fires on:
#      note AWS's canonical doc key AKIA…EXAMPLE is excluded by gitleaks' OWN
#      built-in example filter regardless of config, so committing it proves
#      nothing about our allowlist. We use a live Stripe-shaped token (rule
#      stripe-access-token), assembled at runtime so this file carries no
#      contiguous literal.
#
#   D. ALLOWLIST-IS-NARROW — the shipped .gitleaks.toml must NOT globally disable
#      any rule; it may only allowlist by PATH/regex. A real secret in a
#      non-fixture path must still fire.
#
#   E./F. TREE-MODE and TREE SCOPE — see their blocks below.
#
#   G. TREE FINGERPRINT PARITY — a `file:rule:line` .gitleaksignore entry silences
#      the tree pass exactly as it silences the history pass and a bare
#      `gitleaks detect --no-git`, and stays as narrow as the fingerprint it is
#      (move the line, or use another file, and the finding blocks again).
#
#   H. IDENTITY ALLOWLIST — rj@superpe.in (author+committer of the history imported
#      with the hmdapp relay, merge eb5360e4, operator decision A, 2026-10-03) and the
#      four addresses of the published history approved on 2027-01-01 are admitted by
#      the identities gate, the admission is attributable to those entries, and
#      lookalikes of them and strangers still block.
#
# COST — why E(ii-iv) and F run over minimal repos, not clones of the real one.
#   Measured 2026-10-06 over the real repo (4346 commits, 2059 tracked files, 35 MB
#   tree), CPU-seconds so the figure survives a loaded box: one gitleaks HISTORY
#   pass ~43, one TREE pass (materialise + scan) ~36, one landmine-lint pass ~23
#   (fork-bound: 117 s wall at load 38). Every selfscan run pays history first and
#   only reaches tree/identities/lint if that was clean.
#   The old layout cloned the real repo for E AND F and ran the full gate ten times
#   over real-repo-sized input: 10 history + 7 tree + 4 lint passes ~ 770 CPU-s, a
#   number that grows with every commit. It TIMEOUT'd (killed at the 600 s override,
#   in section F, still passing) in `run-all.sh --jobs 3 --timeout 400` and again in
#   its solo retry.
#   Now only proofs that are claims about the REAL repo touch it: A (bare gitleaks +
#   the gate over the repo) and E(i) (the gate over a pristine clone) = 3 history +
#   2 tree + 2 lint ~ 250 CPU-s, and those three chains (A's bare scan, A's gate run,
#   E(i)'s clone + gate run) are independent read-only walks, so they run OVERLAPPED as
#   background jobs: wall time is the longest chain, not the sum. Proofs about the
#   GATE'S BEHAVIOUR on a planted file —
#   E(ii-iv), F, and already G and H — run the real gate over mk_mini repos, whose
#   cost does not depend on history size. No assertion was dropped or weakened; each
#   still runs the real gate script (the on-disk copy, uncommitted edits included).
#
# Exit 0 = every proof holds. Nonzero = a proof failed (prints which).

set -uo pipefail

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$SELF_DIR/.." && pwd)"
SELFSCAN="$REPO/bin/heimdall-selfscan"

PASS=0; FAIL=0
ok()  { printf '  \033[32mPASS\033[0m %s\n' "$1"; PASS=$((PASS + 1)); }
bad() { printf '  \033[31mFAIL\033[0m %s\n' "$1"; FAIL=$((FAIL + 1)); }
# A NON-SCORING diagnostic, used for exactly one thing: reporting the state of a
# sub-gate that a DIFFERENT suite owns (see "attribution" below). It never
# substitutes for an assertion about anything this file is responsible for.
note() { printf '  \033[33mNOTE\033[0m %s\n' "$1"; }

# ── reading selfscan's per-sub-gate evidence ────────────────────────────────
# heimdall-selfscan emits `guard: gate=<name> verdict=<clean|blocked> [k=v ...]`
# the MOMENT each sub-gate concludes. Every assertion below reads that runtime
# signal instead of the bundled exit code.
#
# ATTRIBUTION — why this replaced `rc == 0`:
# selfscan bundles FOUR independent verdicts (history secrets, tree secrets,
# identities, landmines) into ONE exit status. An assertion that reads the
# bundled rc as a stand-in for "the tree pass is clean" is really asserting "all
# four gates are clean", so it fails for reasons that have nothing to do with the
# property under test. That is not hypothetical: on 2026-08-04 three genuine
# strict-mode landmines in bin/heimdall-modules turned SIX assertions in this
# file red, four of them printing "false positive in the new tree pass" while the
# tree pass had in fact scanned ~12 MB and found nothing. The misattribution cost
# more than the bug. Reading the per-gate verdict makes each proof attributable
# to the gate it is actually about.
#
# ANTI-VACUOUS: an ABSENT verdict reads as empty, never as "clean". Every call
# site below must therefore compare against the literal `clean` — a gate that
# never reported can never satisfy one of these assertions.
gate_verdict() {
  sed -n "s/^guard: gate=$2 verdict=\([a-z][a-z-]*\).*/\1/p" "$1" | tail -1
}
# gate_field <errfile> <gate> <field> — a numeric k=v field off that gate's line.
gate_field() {
  sed -n "s/^guard: gate=$2 .*[[:space:]]$3=\([0-9][0-9]*\).*/\1/p" "$1" | tail -1
}

[ -x "$SELFSCAN" ] || { echo "FATAL: selfscan not executable at $SELFSCAN"; exit 2; }
command -v gitleaks >/dev/null 2>&1 || { echo "FATAL: gitleaks not installed — cannot prove parity"; exit 2; }

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# ── proof E(i)'s clone + gate run starts NOW and overlaps section A ──────────────
# E(i) is one full gate run over a pristine clone of the real repo: ~100 CPU-s, and
# minutes of wall clock on a loaded box (213 s measured at load 38). It shares no
# state with A — its own clone, read-only against the repo — so it runs as a
# background job and section E collects it. A's own two scans overlap the same way.
# Wall time under contention scales with CPU SHARE, which a few extra runnable
# chains barely change, so overlapping independent chains is a near-linear win even
# on a saturated machine. The clone must be FULL, never shallow, and uncommitted
# tracked changes are applied on top: the reasons are in E's header.
E_STATUS="$WORK/e-clone.status"
(
  CLONE="$WORK/treeclone"
  if ! git clone -q "$REPO" "$CLONE" 2>/dev/null; then
    echo clone-failed > "$E_STATUS"
    exit 0
  fi
  WT_DIFF="$WORK/worktree.patch"
  ( cd "$REPO" && git diff HEAD --binary ) > "$WT_DIFF" 2>/dev/null || : > "$WT_DIFF"
  if [ -s "$WT_DIFF" ] && ! ( cd "$CLONE" && git apply "$WT_DIFF" ) 2>/dev/null; then
    echo apply-failed > "$E_STATUS"
  else
    echo ok > "$E_STATUS"
  fi
  chmod +x "$CLONE/bin/heimdall-selfscan"
  e_rc=0
  ( cd "$CLONE" && ./bin/heimdall-selfscan ) >"$WORK/e-clean.err" 2>&1 || e_rc=$?
  echo "$e_rc" > "$WORK/e-clean.rc"
) &
E_PID=$!

# ─────────────────────────────────────────────────────────────────────────────
# A. PARITY — bare gitleaks history scan == selfscan, both clean.
# ─────────────────────────────────────────────────────────────────────────────
echo "A. PARITY (bare gitleaks history == selfscan's SECRET verdict):"
# The bare scan and the gate are independent read-only walks of the same history, so
# they overlap (see the prelaunch note above); the verdicts are read after both end.
( cd "$REPO" && gitleaks detect --source . --log-opts="--all" --no-banner ) >/dev/null 2>&1 &
bare_pid=$!
A_ERR="$WORK/a-selfscan.err"
self_rc=0
( cd "$REPO" && "$SELFSCAN" ) >"$A_ERR" 2>&1 || self_rc=$?
bare_rc=0
wait "$bare_pid" || bare_rc=$?
if [ "$bare_rc" -eq 0 ]; then
  ok "bare gitleaks over heimdall history is clean (rc=0)"
else
  bad "bare gitleaks over heimdall history is NOT clean (rc=$bare_rc) — history regression, fix that first"
fi
# BUG 2 is a claim about the SECRET scan: a config-blind selfscan flags heimdall's
# own fixtures that bare gitleaks (which auto-discovers .gitleaks.toml) does not.
# So parity is asserted against selfscan's history-SECRET verdict. The old form
# compared bare_rc to the bundled exit code — a category error, since the bundled
# code also carries identity and landmine outcomes that bare gitleaks never
# evaluates, and a landmine therefore read as "the allowlist is broken".
a_hist="$(gate_verdict "$A_ERR" history-secrets)"
if [ "$a_hist" = "clean" ]; then
  ok "selfscan's history-secret gate is clean (verdict=clean)"
else
  bad "selfscan's history-secret gate reports '${a_hist:-no verdict emitted}' — findings bare gitleaks does not see"
fi
if { [ "$bare_rc" -eq 0 ] && [ "$a_hist" = "clean" ]; } \
   || { [ "$bare_rc" -ne 0 ] && [ "$a_hist" = "blocked" ]; }; then
  ok "bare gitleaks and selfscan's secret scan AGREE (bare rc=$bare_rc, selfscan verdict=$a_hist)"
else
  bad "DISAGREEMENT — bare rc=$bare_rc vs selfscan secret verdict='${a_hist:-none}' (the 14-false-positive class)"
fi
# The other two gates this suite owns must also be clean over the real repo.
a_tree="$(gate_verdict "$A_ERR" tree-secrets)"
a_ident="$(gate_verdict "$A_ERR" identities)"
if [ "$a_tree" = "clean" ]; then
  ok "selfscan's tree-secret gate is clean over the real repo (verdict=clean)"
else
  bad "selfscan's tree-secret gate reports '${a_tree:-no verdict emitted}' over the real repo"
fi
if [ "$a_ident" = "clean" ]; then
  ok "selfscan's identity gate is clean over the real repo (verdict=clean)"
else
  bad "selfscan's identity gate reports '${a_ident:-no verdict emitted}' over the real repo"
fi
# The landmine gate is the FOURTH bundled verdict and is owned by
# test/landmine-lint.test.sh, which drives the native pre-push hook over a clean
# clone and fails there when a landmine lands. Reporting it here as a
# non-scoring NOTE keeps the information visible without this suite failing for a
# defect in some unrelated script — while the suite that owns it still goes red.
a_lint="$(gate_verdict "$A_ERR" landmines)"
if [ "$a_lint" != "clean" ]; then
  note "landmine gate reports '${a_lint:-no verdict emitted}' (selfscan overall rc=$self_rc)."
  note "  That gate is owned by test/landmine-lint.test.sh — it is RED there, not here."
  grep -E '^/.*:[0-9]+ ' "$A_ERR" | sed 's/^/        /' | head -5
fi

# ─────────────────────────────────────────────────────────────────────────────
# B. SCOPING — gate run from an UNRELATED repo must stand down (exit 0).
# ─────────────────────────────────────────────────────────────────────────────
echo "B. SCOPING (foreign repo not blocked on heimdall internals):"
FOREIGN="$WORK/foreign"
mkdir -p "$FOREIGN"
(
  cd "$FOREIGN" || exit 1
  git init -q
  git config user.email "someone@example.com"
  git config user.name "Some One"
  echo "hello world" > readme.txt
  git add readme.txt
  git commit -q -m "init unrelated repo"
)
foreign_rc=0
( cd "$FOREIGN" && "$SELFSCAN" ) >/dev/null 2>&1 || foreign_rc=$?
if [ "$foreign_rc" -eq 0 ]; then
  ok "gate stands down in an unrelated repo (rc=0) — does not apply heimdall's allowlist"
else
  bad "gate BLOCKED an unrelated repo (rc=$foreign_rc) — it scanned the wrong repo / applied heimdall rules"
fi

# ─────────────────────────────────────────────────────────────────────────────
# C. STILL-DETECTS — a real-shaped committed secret in the heimdall repo's scope
#    is still caught by the config-honoring history scan. We assemble the secret
#    at runtime (so this test file is not itself a literal) and commit it into a
#    clone of the repo top's scan, then prove gitleaks-with-config still fires.
# ─────────────────────────────────────────────────────────────────────────────
echo "C. STILL-DETECTS (allowlist does not weaken real detection):"
DETECT="$WORK/detect"
mkdir -p "$DETECT"
# Use the repo's own .gitleaks.toml so we test the EXACT config selfscan honors.
CFG="$REPO/.gitleaks.toml"
[ -f "$CFG" ] || { bad "C — .gitleaks.toml missing at repo top; selfscan has no allowlist to honor"; CFG=""; }
# A real-shaped Stripe live token (rule: stripe-access-token) — one gitleaks'
# DEFAULT ruleset actually fires on. Assembled from parts so this script carries
# no contiguous literal. (AWS's AKIA…EXAMPLE doc key is gitleaks-allowlisted by
# its own built-in example filter, so it can never prove our allowlist's narrowness.)
sk="sk_live_""4eC39HqLyjWDarjtT1zdp7dc"
# The non-fixture path the secret must STILL be caught in.
LEAK_PATH="src/leak.js"
# An allowlisted fixture path from the shipped .gitleaks.toml — a COPY of the
# same secret here must NOT be flagged (proves the allowlist actually allowlists).
FIXTURE_PATH="bin/heimdall-demo"
(
  cd "$DETECT" || exit 1
  git init -q
  git config user.email "rj@runheimdall.dev"
  git config user.name "RJ"
  mkdir -p "$(dirname "$LEAK_PATH")" "$(dirname "$FIXTURE_PATH")"
  printf 'const key = "%s";\n' "$sk" > "$LEAK_PATH"
  printf 'demo_runtime_key="%s"\n' "$sk" > "$FIXTURE_PATH"
  git add -A
  git commit -q -m "real Stripe secret: one in src/ (must fire), one in an allowlisted fixture path (must not)"
)
if [ -n "$CFG" ]; then
  # Capture which files the SHIPPED config flags over committed history. Write the
  # JSON report to a real file (gitleaks' /dev/stdout report path is unreliable —
  # the findings can be swallowed), then read back the flagged File paths.
  RPT="$WORK/detect-report.json"
  ( cd "$DETECT" && gitleaks detect --source . --config "$CFG" --log-opts="--all" --no-banner --report-format json --report-path "$RPT" ) >/dev/null 2>&1
  FOUND_FILES="$( [ -f "$RPT" ] && cat "$RPT" || echo '[]' )"
  # (i) detection intact: the non-fixture src/ path MUST be flagged.
  if grep -Fq "$LEAK_PATH" <<<"$FOUND_FILES"; then
    ok "real Stripe secret in $LEAK_PATH still CAUGHT under heimdall's shipped config"
  else
    bad "real secret in $LEAK_PATH NOT caught — detection weakened / config too broad"
  fi
  # (ii) allowlist narrow + actually works: the SAME secret in the allowlisted
  # fixture path must NOT be flagged.
  if grep -Fq "$FIXTURE_PATH" <<<"$FOUND_FILES"; then
    bad "allowlisted fixture path $FIXTURE_PATH was FLAGGED — the path allowlist is not taking effect"
  else
    ok "identical secret in allowlisted $FIXTURE_PATH NOT flagged (allowlist works, scoped to the fixture)"
  fi
fi

# ─────────────────────────────────────────────────────────────────────────────
# D. ALLOWLIST-IS-NARROW — the shipped config must not nuke whole rules.
# ─────────────────────────────────────────────────────────────────────────────
echo "D. ALLOWLIST-IS-NARROW (no global rule disable):"
if [ -n "$CFG" ]; then
  # useDefault=true (or extend of default) keeps the full ruleset on. A config
  # that sets useDefault=false or strips rules to silence fixtures is a FAILURE.
  if grep -Eq 'useDefault[[:space:]]*=[[:space:]]*true' "$CFG"; then
    ok "config extends the DEFAULT ruleset (useDefault = true)"
  else
    bad "config does not extend the default ruleset — real detection may be disabled"
  fi
  if grep -Eq 'useDefault[[:space:]]*=[[:space:]]*false' "$CFG"; then
    bad "config sets useDefault = false — the full ruleset is OFF, real secrets slip"
  else
    ok "config does not turn the default ruleset off"
  fi
fi

# mk_mini <dir> — a MINIMAL heimdall for the proofs whose property is the GATE'S
# BEHAVIOUR rather than the real repo's contents (see COST in the header): the real
# gate as it stands on disk (uncommitted edits included), the real linter, the real
# .gitleaks.toml and .gitignore, a tracked README.md, ONE commit, and ~200 KB of
# benign padding so a clean tree verdict clears the tree gate's 100 KB anti-vacuous
# floor. The same construction proofs G and H use.
mk_mini() {
  local d="$1"
  mkdir -p "$d/bin"
  cp "$SELFSCAN" "$d/bin/heimdall-selfscan"
  cp "$REPO/bin/heimdall-landmine-lint" "$d/bin/heimdall-landmine-lint"
  cp "$CFG" "$d/.gitleaks.toml"
  cp "$REPO/.gitignore" "$d/.gitignore"
  chmod +x "$d/bin/heimdall-selfscan" "$d/bin/heimdall-landmine-lint"
  printf '# minimal heimdall\n' > "$d/README.md"
  seq 1 40000 > "$d/pad.txt"
  git -C "$d" init -q
  git -C "$d" config user.email "rj@runheimdall.dev"
  git -C "$d" config user.name "RJ"
  git -C "$d" config commit.gpgsign false
  git -C "$d" add -A
  git -C "$d" commit -q --no-verify -m "minimal heimdall"
}

# ─────────────────────────────────────────────────────────────────────────────
# E. TREE-MODE — the gate must also scan the files as they are ON DISK.
#
#    The blind spot this fences: gitleaks history mode and tree mode do not see
#    the same surface, and .gitleaksignore entries are COMMIT-scoped
#    (commit:file:rule:line). A benign fixture silenced there is silenced in the
#    history walk permanently — the walk only re-reports a line against the
#    commit that introduced it — while the live on-disk copy has fingerprint
#    (file:rule:line), a different namespace entirely. Two real findings in this
#    repo were visible to `--no-git` and invisible to `--log-opts=--all` for
#    exactly that reason. A credential in a working-tree file could therefore
#    sail past a pre-push gate that reported clean.
#
#    Four coupled proofs, split by what each one is a claim ABOUT (see COST in the
#    header: one gate run over the real repo is ~100 CPU-seconds before its linter):
#      (i)   is a claim about the REAL tree, so it alone runs over a throwaway
#            clone of the real repo (the real repo itself is never touched). The
#            clone must be FULL, never shallow: `--depth 1` re-materializes the
#            entire tree as one fresh commit whose SHA matches none of the
#            .gitleaksignore fingerprints (they are commit-scoped), so every benign
#            historical fixture resurfaces and the history pass blocks for the
#            wrong reason — proof E would then "fail" without the tree pass ever
#            being at fault. Uncommitted tracked changes are applied on top, so the
#            gate under test is the one about to be pushed rather than the
#            last-committed one.
#      (ii)-(iv) are claims about the GATE'S BEHAVIOUR on a planted working-tree
#            file — a blind history walk, a block, a removable step. None depends
#            on how large the repo around the file is, so they run over a MINIMAL
#            throwaway heimdall (mk_mini) as proofs G and H do. They used to clone
#            the real repo three more times and walk its full history and tree on
#            every run, to learn the same thing.
#      (i)   TRUE NEGATIVE + ANTI-VACUOUS — a pristine clone scans clean, AND the
#            gate reports a plausible scanned volume. "0 findings" is meaningless
#            without "over this much"; a clean verdict over ~0 bytes is refused.
#      (ii)  BLINDNESS — the planted secret is invisible to the history-only scan.
#            This is what earns the new step its place.
#      (iii) TRUE POSITIVE — the full gate BLOCKS on it.
#      (iv)  FALSIFIABILITY — strip the tree pass and the SAME secret sails
#            through (RED); restore it and the block returns (GREEN).
# ─────────────────────────────────────────────────────────────────────────────
echo "E. TREE-MODE (on-disk secret blocks; history-only cannot see it):"
# The clone, the working-tree diff and the gate run for (i) were started before
# section A (see the prelaunch note at the top) and overlapped it; collect them here.
wait "$E_PID" 2>/dev/null
E_CLONE_STATUS="$(cat "$E_STATUS" 2>/dev/null || true)"
if [ -z "$E_CLONE_STATUS" ] || [ "$E_CLONE_STATUS" = "clone-failed" ]; then
  bad "E — could not clone $REPO into a throwaway; proof E(i) did NOT run"
else
  if [ "$E_CLONE_STATUS" = "apply-failed" ]; then
    bad "E — could not apply the working-tree diff to the clone; proof E(i) tests the COMMITTED gate, not the pending one"
  fi

  # (i) TRUE NEGATIVE + ANTI-VACUOUS — asserted on the TREE gate's own verdict,
  # not on the bundled exit code, so a block in an unrelated sub-gate can neither
  # fail this proof nor erase the measurement it depends on.
  clean_rc="$(cat "$WORK/e-clean.rc" 2>/dev/null || echo unknown)"
  e_tree="$(gate_verdict "$WORK/e-clean.err" tree-secrets)"
  if [ "$e_tree" = "clean" ]; then
    ok "pristine clone: tree pass returns verdict=clean — no false positive"
  else
    bad "pristine clone: tree pass returned '${e_tree:-no verdict emitted}' — false positive in the tree pass (selfscan overall rc=$clean_rc)"
    grep -E 'BLOCKED|File:|Secret:' "$WORK/e-clean.err" | sed 's/^/      /' | head -10
  fi
  # A clean verdict over a trivial volume means the scan never reached the tree
  # (wrong --source, empty checkout). The volume is read off the tree gate's OWN
  # line, which selfscan emits the moment that gate concludes — previously this
  # came off the final success line, so ANY later gate blocking destroyed the
  # evidence and this assertion reported "(none)" for a scan that had read 12 MB.
  TREE_B="$(gate_field "$WORK/e-clean.err" tree-secrets bytes)"
  if [ -n "$TREE_B" ] && [ "$TREE_B" -gt 100000 ]; then
    ok "tree pass examined a plausible volume (${TREE_B} bytes) — the clean verdict is non-vacuous"
  else
    bad "tree pass reported no/implausible scanned volume (${TREE_B:-none}) — a clean verdict here proves nothing"
  fi
fi

if [ -z "$CFG" ]; then
  bad "E — .gitleaks.toml missing at repo top; proofs E(ii)-(iv) need the shipped config"
else
  EMINI="$WORK/emini"
  mk_mini "$EMINI"

  # Plant a real-shaped credential in a WORKING-TREE file. Never committed: that
  # is precisely the surface the history walk cannot reach. Reuses the runtime-
  # assembled Stripe token from proof C, so this file still carries no literal.
  mkdir -p "$EMINI/src"
  printf 'const stripeKey = "%s";\n' "$sk" > "$EMINI/src/tree-leak.js"

  # (ii) BLINDNESS — history-only must NOT see it. A property of history mode
  # itself, so a one-commit repo shows it as well as 4346 commits would; the
  # positive control is proof C (the same secret COMMITTED is flagged by this same
  # scan under this same config).
  hist_only_rc=0
  ( cd "$EMINI" && gitleaks detect --source . --config .gitleaks.toml --log-opts="--all" --no-banner --no-color ) >/dev/null 2>&1 || hist_only_rc=$?
  if [ "$hist_only_rc" -eq 0 ]; then
    ok "history-only scan is BLIND to the working-tree secret (rc=0) — blind spot reproduced"
  else
    bad "history scan flagged an uncommitted file (rc=$hist_only_rc) — proof E's premise is wrong, re-derive it"
  fi

  # (iii) TRUE POSITIVE — the full gate must block, and say why.
  planted_rc=0
  ( cd "$EMINI" && ./bin/heimdall-selfscan ) >"$WORK/e-planted.err" 2>&1 || planted_rc=$?
  if [ "$planted_rc" -ne 0 ] && grep -q "WORKING TREE" "$WORK/e-planted.err"; then
    ok "gate BLOCKS the working-tree secret (rc=$planted_rc) and names the working tree"
  else
    bad "gate did NOT block a planted working-tree secret (rc=$planted_rc) — the blind spot is still open"
  fi

  # (iv) FALSIFIABILITY — remove the tree pass; the same secret must sail through.
  MUT="$EMINI/bin/heimdall-selfscan"
  cp "$MUT" "$WORK/selfscan.orig"
  sed '/# --- scan the WORKING TREE for secrets/,/# --- identity allowlist over the FULL history/{
         /# --- identity allowlist over the FULL history/!d
       }' "$WORK/selfscan.orig" > "$MUT"
  chmod +x "$MUT"
  mut_rc=0
  ( cd "$EMINI" && ./bin/heimdall-selfscan ) >"$WORK/e-mut.err" 2>&1 || mut_rc=$?

  # The mutation must be REAL — otherwise the RED below is meaningless theatre.
  #
  # ANCHORED TO THE EXECUTING CODE PATH, not to the file's text. The earlier form
  # of this check grepped the SOURCE for the tree-scan invocation, and an even
  # earlier one grepped for `--no-git` ANYWHERE in the file — which the header
  # comment documents in prose and which therefore survives the excision intact.
  # That assertion was satisfiable BY A COMMENT IN THE FILE IT CHECKED: it could
  # report "mutation is real" for a mutant that still ran the tree scan, and
  # "mutation failed" for one that did not. A text grep cannot distinguish code
  # from commentary, so it proves nothing about what RAN.
  #
  # The A/B below is over observed behaviour instead: the same planted secret,
  # the same repo, the original vs the mutant. The original's tree gate REPORTS
  # (blocked, having found the secret); the mutant's tree gate never reports at
  # all, because it no longer exists. No comment can emit a runtime verdict.
  orig_tree="$(gate_verdict "$WORK/e-planted.err" tree-secrets)"
  mut_tree="$(gate_verdict "$WORK/e-mut.err" tree-secrets)"
  if [ -n "$orig_tree" ] && [ -z "$mut_tree" ]; then
    ok "mutation is real AT RUNTIME (original's tree gate reported '$orig_tree'; mutant emits no tree verdict)"
  else
    bad "mutation not proven by runtime signal (original='${orig_tree:-none}', mutant='${mut_tree:-none}', mutant selfscan rc=$mut_rc) — the RED below would prove nothing"
  fi
  # "Sails through" = the working-tree secret is no longer detected. Asserted on
  # the absence of the WORKING TREE block rather than on rc==0: the bundled exit
  # code also carries identity and landmine outcomes, so a landmine elsewhere in
  # the repo would otherwise masquerade as "the tree pass was never load-bearing".
  if ! grep -q "WORKING TREE" "$WORK/e-mut.err"; then
    ok "WITHOUT the tree pass the same secret sails through undetected — the step earns its place"
  else
    bad "mutant still reported a WORKING TREE block — proof (iii) is not attributable to the tree pass"
  fi
  # Restore -> the block must come back (RED -> GREEN round trip closed).
  cp "$WORK/selfscan.orig" "$MUT"
  chmod +x "$MUT"
  restored_rc=0
  ( cd "$EMINI" && ./bin/heimdall-selfscan ) >"$WORK/e-restored.err" 2>&1 || restored_rc=$?
  # Must block for the RIGHT reason. A nonzero exit alone would also be produced by
  # a history/identity/landmine failure, which would make this a vacuous green.
  if [ "$restored_rc" -ne 0 ] && grep -q "WORKING TREE" "$WORK/e-restored.err"; then
    ok "restoring the tree pass blocks again on the WORKING TREE (rc=$restored_rc) — RED->GREEN round trip closed"
  else
    bad "restored gate did not block on the working tree (rc=$restored_rc) — restore did not take, or it blocked for an unrelated reason"
  fi
fi

# ─────────────────────────────────────────────────────────────────────────────
# F. TREE SCOPE — the tree pass must scan what a PUSH CAN CARRY, and only that.
#
#    `gitleaks --no-git` walks the FILESYSTEM, which is strictly wider than the
#    repo: it also reads untracked and .gitignored paths. Pointed at a real
#    working copy that is not a stricter gate, it is a BROKEN one. It reports
#    findings that are unpushable by construction — stale agent worktrees under
#    .claude/, the developer's own .heimdall/team.json bearer credential, ignored
#    scratch docs. A pre-push gate that blocks every push on a local credential
#    the push cannot carry gets disabled within a day, and the blind spot proof E
#    just closed reopens behind it.
#
#    Why this needs its OWN proof: the defect is INVISIBLE to a clean checkout. A
#    fresh clone — and a fresh CI runner — has no ignored files at all, so proofs
#    A–E pass identically whether the scope is right or wrong. That is exactly
#    how a gate that blocked every real push still produced "15 passed, 0
#    failed". So this proof MANUFACTURES the pollution rather than hoping to
#    encounter it.
#
#    It runs over a MINIMAL throwaway heimdall (mk_mini), not a clone of the real
#    repo: the property is which paths the tree pass walks, which is decided by
#    git's own pushable-set rule applied to the repo's .gitignore — and mk_mini
#    carries the REAL .gitignore, with the premise below asserting the three
#    planted paths are ignored under it. A clone added nothing but a full-history
#    walk and a 35 MB tree walk per gate run (see COST in the header).
#
#    Three coupled assertions, a complete truth table over the pushable set:
#      (i)   IGNORED IS OUT — secrets in .gitignored paths must NOT block.
#      (ii)  FALSIFIABILITY — repoint the scan at the raw filesystem (the pre-fix
#            behaviour) and the SAME pollution MUST block. Without this, the
#            green in (i) is indistinguishable from "the planted secrets were
#            never detectable in the first place".
#      (iii) TRACKED IS IN — with the pollution still present, an uncommitted
#            edit to a TRACKED file must still block. This is the case
#            `--cached` + working-tree content exists to cover, and it proves the
#            scoping did not blind the gate.
#    The third pushable class, untracked-but-not-ignored, is covered by E(iii),
#    which plants exactly that and requires a block — so all three classes hold.
# ─────────────────────────────────────────────────────────────────────────────
echo "F. TREE SCOPE (pushable set only — ignored paths must not block a push):"
if [ -z "$CFG" ]; then
  bad "F — .gitleaks.toml missing at repo top; the scope proofs did NOT run"
else
  SCOPE="$WORK/scopemini"
  mk_mini "$SCOPE"

  # Manufacture the exact pollution that made the gate unshippable: a real-shaped
  # credential in three .gitignored locations, mirroring the three real classes
  # (agent worktree copy / local team credential / ignored analysis doc).
  # $sk is the runtime-assembled Stripe token from proof C — never a real
  # credential. The developer's actual .heimdall/team.json is never read, copied,
  # or referenced by this suite; only a throwaway is written to.
  POLLUTED=".claude/worktrees/stale-agent/fixture.js .heimdall/team.json docs/analysis/scratch-triage.md"
  for p in $POLLUTED; do
    mkdir -p "$SCOPE/$(dirname "$p")"
    printf 'const k = "%s";\n' "$sk" > "$SCOPE/$p"
  done
  # The proof only means anything if git genuinely treats these as unpushable.
  # Assert the premise explicitly, so a .gitignore change surfaces as "the premise
  # moved" rather than as a confusing detection regression further down.
  ignored_all=1
  for p in $POLLUTED; do
    if ! ( cd "$SCOPE" && git check-ignore -q "$p" ); then
      ignored_all=0
      bad "F — $p is NOT gitignored in the throwaway; this proof's premise no longer holds"
    fi
  done
  if [ "$ignored_all" -eq 1 ]; then
    ok "premise: all 3 planted paths are .gitignored (no push can carry them)"
  fi

  # (i) IGNORED IS OUT — the TREE gate must stay clean with the pollution present.
  # Attributed to the tree gate: this proof is about what the tree pass reads, and
  # the bundled exit code would also answer for identities and landmines.
  scoped_rc=0
  ( cd "$SCOPE" && ./bin/heimdall-selfscan ) >"$WORK/f-ignored.err" 2>&1 || scoped_rc=$?
  f_tree="$(gate_verdict "$WORK/f-ignored.err" tree-secrets)"
  if [ "$f_tree" = "clean" ]; then
    ok "secrets in .gitignored paths do NOT block (tree verdict=clean) — no wolf-crying on unpushable files"
  else
    bad "tree gate returned '${f_tree:-no verdict emitted}' on .gitignored, unpushable files (selfscan overall rc=$scoped_rc) — the every-push-is-blocked failure"
    grep -iE 'BLOCKED|File:' "$WORK/f-ignored.err" | sed 's/^/      /' | head -8
  fi

  # (ii) FALSIFIABILITY — repoint the tree scan at the raw filesystem (pre-fix).
  SMUT="$SCOPE/bin/heimdall-selfscan"
  cp "$SMUT" "$WORK/selfscan.scoped"
  # The scan root is `--source .` (run from inside the materialised copy — see proof
  # G); the mutant swaps that one token for the raw repo top, so only WHAT is walked
  # changes, never how the rest of the gate behaves.
  # shellcheck disable=SC2016  # $HEIMDALL_TOP is source text for the mutant gate (expanded when that script runs), not for this shell
  sed 's|gitleaks detect --source \. |gitleaks detect --source "$HEIMDALL_TOP" |g' "$WORK/selfscan.scoped" > "$SMUT"
  chmod +x "$SMUT"
  unscoped_rc=0
  ( cd "$SCOPE" && ./bin/heimdall-selfscan ) >"$WORK/f-unscoped.err" 2>&1 || unscoped_rc=$?
  # Mutation proven by the VOLUME the tree gate reports it read, not by grepping
  # the source. Repointing --source from the materialised pushable set to the raw
  # repo top strictly widens the walk (it picks up the ignored pollution and every
  # untracked scratch file), so the mutant MUST report more bytes than the scoped
  # run did. That is the scoping change observable in the executing path.
  f_scoped_b="$(gate_field "$WORK/f-ignored.err" tree-secrets bytes)"
  f_unscoped_b="$(gate_field "$WORK/f-unscoped.err" tree-secrets bytes)"
  if [ -n "$f_scoped_b" ] && [ -n "$f_unscoped_b" ] && [ "$f_unscoped_b" -gt "$f_scoped_b" ]; then
    ok "mutation is real AT RUNTIME (tree scan widened ${f_scoped_b} -> ${f_unscoped_b} bytes)"
  else
    bad "tree scan volume did not widen (scoped=${f_scoped_b:-none}, unscoped=${f_unscoped_b:-none}) — the RED below would prove nothing"
    grep -E '^guard|BLOCKED' "$WORK/f-unscoped.err" | sed 's/^/      /' | head -8
  fi
  if [ "$unscoped_rc" -ne 0 ] && grep -q "WORKING TREE" "$WORK/f-unscoped.err"; then
    ok "WITHOUT the scoping the same ignored files DO block (rc=$unscoped_rc) — the scoping earns its place"
  else
    bad "unscoped gate did not block on the ignored pollution (rc=$unscoped_rc) — (i) is vacuous; the planted secrets may not be detectable at all"
    tail -8 "$WORK/f-unscoped.err" | sed 's/^/      /'
  fi

  # (iii) TRACKED IS IN — restore the scoped gate, keep the pollution, and make an
  # UNCOMMITTED edit to a tracked, non-allowlisted file. It must block.
  cp "$WORK/selfscan.scoped" "$SMUT"
  chmod +x "$SMUT"
  TRACKED_VICTIM="README.md"
  if [ ! -f "$SCOPE/$TRACKED_VICTIM" ]; then
    bad "F — $TRACKED_VICTIM missing from the throwaway; cannot prove tracked files stay in scope"
  else
    printf 'const stripeKey = "%s";\n' "$sk" >> "$SCOPE/$TRACKED_VICTIM"
    tracked_rc=0
    ( cd "$SCOPE" && ./bin/heimdall-selfscan ) >"$WORK/f-tracked.err" 2>&1 || tracked_rc=$?
    if [ "$tracked_rc" -ne 0 ] && grep -q "WORKING TREE" "$WORK/f-tracked.err"; then
      ok "an UNCOMMITTED edit to tracked $TRACKED_VICTIM still BLOCKS (rc=$tracked_rc) — scoping did not blind the gate"
    else
      bad "tracked-file secret did NOT block (rc=$tracked_rc) — the scope is too narrow, real secrets now slip"
    fi
  fi
fi

# ─────────────────────────────────────────────────────────────────────────────
# G. TREE FINGERPRINT PARITY — a `file:rule:line` .gitleaksignore entry must reach
#    the TREE pass, exactly as it reaches the history pass and a human's bare
#    `gitleaks detect --no-git` run from the repo top.
#
#    The defect this fences: the tree pass materialises the pushable set under a
#    random scratch directory and used to scan it by that ABSOLUTE path, so
#    gitleaks stamped each finding with a fingerprint like
#      /var/folders/.../tmp.AbC123/relay/contract/vectors.json:generic-api-key:7
#    — a string no committed entry can equal, because the directory name is random
#    per run. A benign finding silenced for the history pass and for bare gitleaks
#    therefore stayed a finding in the one gate that blocks a push. It surfaced on
#    2026-10-02, when the relay import shipped the repo's first global entries:
#    history and the bare scan went clean, the tree pass kept reporting both
#    findings, and every pre-push (and the suites that drive it) went red.
#
#    Why proofs A-F could not see it: none of them puts a `file:rule:line` entry in
#    play — E and F plant a secret and expect a BLOCK, the rest scan a tree with no
#    entries to honour. So this proof manufactures the entry the way a human does:
#    scan bare, copy the fingerprints gitleaks prints, put them in .gitleaksignore.
#
#    It runs against a MINIMAL throwaway heimdall (the real selfscan, the real
#    .gitleaks.toml, the real linter, one commit, ~200 KB of padding to clear the
#    anti-vacuous floor) rather than a clone of the real repo, on purpose. The
#    property is fingerprint matching; a clone would also carry the real repo's own
#    tree findings and identity history, so a red here could be blamed on something
#    other than the property under test. It is also ~100x cheaper than scanning a
#    23 MB tree, which is what makes six gate runs affordable.
#
#    A complete truth table for the entry, every row read off the TREE gate's own
#    verdict (never the bundled exit code):
#      (i)   BASELINE — no entry: the planted secret IS found (blocked, reason=
#            finding). Without this, (ii) could be "clean" only because the secret
#            was never detectable in the first place.
#      (ii)  HONORED — entry present: the tree pass is clean over a plausible
#            volume. This is the regression.
#      (iii) NARROW BY LINE — same file, secret one line down: blocks. An entry is
#            a fingerprint, not a path allowlist.
#      (iv)  NARROW BY PATH — same secret, same line, another file: blocks.
#      (v)   FALSIFIABLE — put back the pre-fix absolute-path scan and the SAME
#            entry stops working. (ii) is attributable to the scan root.
#      (vi)  ROUND TRIP — restore the fix: honored again.
# ─────────────────────────────────────────────────────────────────────────────
echo "G. TREE FINGERPRINT PARITY (a file:rule:line .gitleaksignore entry must reach the tree pass):"
if [ -z "$CFG" ]; then
  bad "G — .gitleaks.toml missing at repo top; the proofs below need the shipped config"
else
  MINI="$WORK/mini"
  FP_FILE="src/fp-leak.js"
  FP_OTHER="src/fp-other.js"
  mkdir -p "$MINI/bin" "$MINI/src"
  cp "$SELFSCAN" "$MINI/bin/heimdall-selfscan"
  cp "$REPO/bin/heimdall-landmine-lint" "$MINI/bin/heimdall-landmine-lint"
  cp "$CFG" "$MINI/.gitleaks.toml"
  chmod +x "$MINI/bin/heimdall-selfscan" "$MINI/bin/heimdall-landmine-lint"
  # Benign padding: the tree gate refuses a clean verdict over < 100 KB.
  seq 1 40000 > "$MINI/pad.txt"
  git -C "$MINI" init -q
  git -C "$MINI" config user.email "rj@runheimdall.dev"
  git -C "$MINI" config user.name "RJ"
  git -C "$MINI" config commit.gpgsign false
  git -C "$MINI" add -A
  git -C "$MINI" commit -q --no-verify -m "minimal heimdall for proof G"

  # Run the gate under test inside the minimal repo; evidence goes to $1.
  g_gate() { ( cd "$MINI" && ./bin/heimdall-selfscan ) >"$1" 2>&1 || true; }
  # The reason= field off the tree gate's BLOCKED line (empty when it did not block).
  g_reason() { sed -n 's/^guard: gate=tree-secrets verdict=blocked reason=\([a-z-]*\).*/\1/p' "$1" | tail -1; }
  # The planted secret: untracked-but-not-ignored, so pushable by the same rule as E(iii).
  g_plant() { printf 'const stripeKey = "%s";\n' "$sk" > "$MINI/$1"; }

  g_plant "$FP_FILE"

  # Derive the fingerprints exactly as a human would: a bare `--no-git` scan whose
  # scan root is the directory holding the file, so paths are repo-relative. The
  # probe holds ONLY that file at the same relative path (milliseconds, not a 23 MB
  # walk); a repo-top scan reports the identical fingerprint for it.
  PROBE="$WORK/fp-probe"
  mkdir -p "$PROBE/src"
  cp "$MINI/$FP_FILE" "$PROBE/$FP_FILE"
  ( cd "$PROBE" && gitleaks detect --source . --config "$CFG" --no-git --no-banner --no-color \
      --report-format json --report-path "$WORK/fp-probe.json" ) >/dev/null 2>&1 || true
  FP_ENTRIES="$( [ -f "$WORK/fp-probe.json" ] && sed -n 's/^[[:space:]]*"Fingerprint": *"\([^"]*\)".*/\1/p' "$WORK/fp-probe.json" | sort -u )"
  FP_N="$(printf '%s\n' "$FP_ENTRIES" | sed '/^$/d' | wc -l | tr -d ' ')"
  FP_SHAPED="$(printf '%s\n' "$FP_ENTRIES" | grep -Ec "^src/fp-leak\.js:[A-Za-z0-9_-]+:1$" || true)"
  if [ "$FP_N" -ge 1 ] && [ "$FP_SHAPED" = "$FP_N" ]; then
    ok "premise: a bare --no-git scan fingerprints the planted line repo-relative ($FP_N entr$( [ "$FP_N" = 1 ] && echo y || echo ies), e.g. $(printf '%s\n' "$FP_ENTRIES" | sed -n 1p))"
  else
    bad "premise broken — bare --no-git scan gave $FP_N fingerprint(s), $FP_SHAPED repo-relative; the rows below would prove nothing"
  fi

  # (i) BASELINE — no entry: the tree pass must find the planted secret.
  g_gate "$WORK/g-base.err"
  g_base="$(gate_verdict "$WORK/g-base.err" tree-secrets)"
  if [ "$g_base" = "blocked" ] && [ "$(g_reason "$WORK/g-base.err")" = "finding" ]; then
    ok "baseline: with no entry the tree pass finds the planted secret (blocked, reason=finding)"
  else
    bad "baseline: tree pass returned '${g_base:-no verdict emitted}' (reason='$(g_reason "$WORK/g-base.err")') on a planted secret — a later 'clean' would be vacuous"
  fi

  # (ii) HONORED — the entries a human would commit.
  { printf '# proof G: the planted benign finding, as bare gitleaks fingerprints it\n'
    printf '%s\n' "$FP_ENTRIES"; } > "$MINI/.gitleaksignore"
  g_gate "$WORK/g-honored.err"
  g_hon="$(gate_verdict "$WORK/g-honored.err" tree-secrets)"
  g_hon_b="$(gate_field "$WORK/g-honored.err" tree-secrets bytes)"
  if [ "$g_hon" = "clean" ] && [ -n "$g_hon_b" ] && [ "$g_hon_b" -gt 100000 ]; then
    ok "a file:rule:line entry silences the tree pass (verdict=clean over ${g_hon_b} bytes) — parity with the history pass and bare gitleaks"
  else
    bad "tree pass returned '${g_hon:-no verdict emitted}' (reason='$(g_reason "$WORK/g-honored.err")', bytes=${g_hon_b:-none}) with the entry in place — the scan root bakes the scratch dir into the fingerprint, so no committed entry can match"
  fi

  # (iii) NARROW BY LINE — the same secret one line down is a different fingerprint.
  { printf '// moved down one line\n'; printf 'const stripeKey = "%s";\n' "$sk"; } > "$MINI/$FP_FILE"
  g_gate "$WORK/g-shift.err"
  g_shift="$(gate_verdict "$WORK/g-shift.err" tree-secrets)"
  if [ "$g_shift" = "blocked" ] && [ "$(g_reason "$WORK/g-shift.err")" = "finding" ]; then
    ok "narrow by line: the same secret one line down still blocks — an entry is a fingerprint, not a path allowlist"
  else
    bad "narrow by line: tree pass returned '${g_shift:-no verdict emitted}' for a moved secret — the entry silenced more than its own line"
  fi

  # (iv) NARROW BY PATH — same secret, same line number, a file the entry does not name.
  g_plant "$FP_FILE"
  g_plant "$FP_OTHER"
  g_gate "$WORK/g-other.err"
  g_other="$(gate_verdict "$WORK/g-other.err" tree-secrets)"
  if [ "$g_other" = "blocked" ] && [ "$(g_reason "$WORK/g-other.err")" = "finding" ]; then
    ok "narrow by path: the same secret at line 1 of another file still blocks"
  else
    bad "narrow by path: tree pass returned '${g_other:-no verdict emitted}' for an un-named file — the entry silenced more than its own file"
  fi
  rm -f "$MINI/$FP_OTHER"

  # (v) FALSIFIABLE — restore the pre-fix absolute-path scan; the SAME entry must stop working.
  cp "$MINI/bin/heimdall-selfscan" "$WORK/selfscan.fp-fixed"
  # shellcheck disable=SC2016  # $TREE_TMP is source text for the mutant gate (expanded when that script runs), not for this shell
  sed 's|cd "$TREE_TMP" && gitleaks detect --source \. |gitleaks detect --source "$TREE_TMP" |g' \
    "$WORK/selfscan.fp-fixed" > "$MINI/bin/heimdall-selfscan"
  chmod +x "$MINI/bin/heimdall-selfscan"
  if cmp -s "$WORK/selfscan.fp-fixed" "$MINI/bin/heimdall-selfscan"; then
    bad "falsifier: the pre-fix mutation did not change the gate (the scan-root line moved?) — the RED below would prove nothing"
  else
    ok "falsifier: the pre-fix mutation really changed the gate (absolute scratch path restored)"
  fi
  g_gate "$WORK/g-mut.err"
  g_mut="$(gate_verdict "$WORK/g-mut.err" tree-secrets)"
  if [ "$g_mut" = "blocked" ] && [ "$(g_reason "$WORK/g-mut.err")" = "finding" ]; then
    ok "WITHOUT the relative scan root the same entry no longer matches (blocked, reason=finding) — the fix earns its place"
  else
    bad "falsifier: pre-fix absolute-path gate returned '${g_mut:-no verdict emitted}' — (ii) is not attributable to the scan root"
  fi

  # (vi) ROUND TRIP — put the fix back; honored again.
  cp "$WORK/selfscan.fp-fixed" "$MINI/bin/heimdall-selfscan"
  chmod +x "$MINI/bin/heimdall-selfscan"
  g_gate "$WORK/g-restored.err"
  g_rest="$(gate_verdict "$WORK/g-restored.err" tree-secrets)"
  if [ "$g_rest" = "clean" ]; then
    ok "restoring the relative scan root honors the entry again (verdict=clean) — RED->GREEN round trip closed"
  else
    bad "restored gate returned '${g_rest:-no verdict emitted}' — the restore did not take, or the entry stopped matching"
  fi
fi

# ─────────────────────────────────────────────────────────────────────────────
# H. IDENTITY ALLOWLIST — the identities gate admits rj@superpe.in and the four
#    addresses approved on 2027-01-01, exactly, and nothing that merely resembles them.
#
#    The history imported with the hmdapp relay (merge eb5360e4) is authored AND
#    committed as rj@superpe.in, an address the hard-coded allowlist did not carry,
#    so the identities gate blocked every push of this repo until operator decision
#    A (2026-10-03) put it on the list — here and in bin/heimdall-check-identities
#    (test/heimdall-id-guard.test.sh proof 9 holds the two lists identical). The same
#    happened with the commits published since 2026-12-28: the owner's GitHub noreply,
#    the author and the committer of the merges GitHub makes, and a placeholder.
#
#    Proof A reads the gate over the REAL history, which is where this broke, but a
#    real-history verdict cannot tell "the entry admits it" from "the gate stopped
#    checking", and it cannot show the entry stayed exact. So this proof drives the
#    real selfscan over a MINIMAL throwaway heimdall (same construction as proof G):
#      (i)   ADMITTED — the owner's history and that of the five: identities
#            verdict=clean and allowlisted=6/6.
#      (ii)  FALSIFIABLE — the same history under a copy of the gate with those
#            entries made unequal to the addresses: verdict=blocked, naming each. (i)
#            is attributable to the entries, not to a gate that never looked.
#      (iii) EXACT — lookalikes (a longer or another domain, a prefixed local part,
#            what the noreply entry would match if it were read as a pattern) and a
#            stranger, as author on one commit or committer on another:
#            verdict=blocked, allowlisted=6/13, all seven named, and none of the five
#            among the offenders.
#    Every row is read off the IDENTITIES gate's own verdict, never the bundled exit
#    code, which also answers for the landmine gate.
# ─────────────────────────────────────────────────────────────────────────────
echo "H. IDENTITY ALLOWLIST (the approved addresses admitted — exactly, and nothing like them):"
H_APPROVED="rj@superpe.in 13771400+randomittin@users.noreply.github.com therishabh16@gmail.com noreply@github.com dev@example.com"
H_CFG="$REPO/.gitleaks.toml"
if [ ! -f "$H_CFG" ]; then
  bad "H — .gitleaks.toml missing at repo top; the proofs below need the shipped config"
else
  IDM="$WORK/idmini"
  mkdir -p "$IDM/bin"
  cp "$SELFSCAN" "$IDM/bin/heimdall-selfscan"
  cp "$REPO/bin/heimdall-landmine-lint" "$IDM/bin/heimdall-landmine-lint"
  cp "$H_CFG" "$IDM/.gitleaks.toml"
  chmod +x "$IDM/bin/heimdall-selfscan" "$IDM/bin/heimdall-landmine-lint"
  # Benign padding: the tree gate refuses a clean verdict over < 100 KB, and the
  # identities gate only runs once the tree gate has passed.
  seq 1 40000 > "$IDM/pad.txt"
  git -C "$IDM" init -q
  git -C "$IDM" config commit.gpgsign false

  # h_commit <author-email> <committer-email> — one commit, both identities pinned.
  h_commit() {
    printf '%s %s\n' "$1" "$2" >> "$IDM/log.txt"
    git -C "$IDM" add -A
    GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL="$1" GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL="$2" \
      git -C "$IDM" commit -q --no-verify -m "identity proof H"
  }
  # Run a gate script from the minimal repo's bin/; evidence goes to $1.
  h_gate() { ( cd "$IDM" && "./bin/${2:-heimdall-selfscan}" ) >"$1" 2>&1 || true; }
  # The N/M off the identities gate's line (empty when the gate never reported).
  h_count() { sed -n 's/^guard: gate=identities verdict=[a-z-]* allowlisted=\([0-9]*\/[0-9]*\).*/\1/p' "$1" | tail -1; }
  # Of the addresses given, those the gate did not name as offenders.
  h_unnamed() { local f="$1" a; shift; for a in "$@"; do grep -Fxq "  ✗ $a" "$f" || printf ' %s' "$a"; done; }

  # (i) ADMITTED — the imported and the published history's exact shapes, next to the owner's own.
  h_commit "rj@runheimdall.dev" "rj@runheimdall.dev"
  h_commit "rj@superpe.in" "rj@superpe.in"
  h_commit "13771400+randomittin@users.noreply.github.com" "13771400+randomittin@users.noreply.github.com"
  h_commit "therishabh16@gmail.com" "noreply@github.com"
  h_commit "dev@example.com" "dev@example.com"
  h_gate "$WORK/h-admit.err"
  h_adm="$(gate_verdict "$WORK/h-admit.err" identities)"
  if [ "$h_adm" = "clean" ] && [ "$(h_count "$WORK/h-admit.err")" = "6/6" ]; then
    ok "history by the owner + the approved addresses: identities verdict=clean, allowlisted=6/6"
  else
    bad "identities gate returned '${h_adm:-no verdict emitted}' (allowlisted=$(h_count "$WORK/h-admit.err"), want 6/6) over history by the approved addresses — the imported or the published history blocks every push"
    grep -E 'BLOCKED|✗' "$WORK/h-admit.err" | sed 's/^/      /' | head -6
  fi

  # (ii) FALSIFIABLE — a SIBLING copy of the gate (not an edit-and-restore: the gate
  # resolves its repo top from its own directory, so the copy polices this same
  # minimal repo) in which every spelling of the addresses is made a different string.
  h_sed=""
  for a in $H_APPROVED; do h_sed="$h_sed;s/$(sed 's/\./\\./g' <<<"$a")/&.removed-by-falsifier/g"; done
  sed "${h_sed#;}" "$IDM/bin/heimdall-selfscan" > "$IDM/bin/heimdall-selfscan.noentry"
  chmod +x "$IDM/bin/heimdall-selfscan.noentry"
  h_still=""
  for a in $H_APPROVED; do
    if ! grep -Fq "$a" "$IDM/bin/heimdall-selfscan" || ! grep -Fq "$a.removed-by-falsifier" "$IDM/bin/heimdall-selfscan.noentry"; then h_still="$h_still $a"; fi
  done
  if [ -n "$h_still" ]; then
    bad "falsifier: the mutation did not change the gate (no entry to remove for:$h_still) — the RED below would prove nothing"
  else
    ok "falsifier: the mutant really differs from the gate (the five entries are gone)"
  fi
  h_gate "$WORK/h-noentry.err" heimdall-selfscan.noentry
  h_mut="$(gate_verdict "$WORK/h-noentry.err" identities)"
  # shellcheck disable=SC2086 # one word per address
  h_miss="$(h_unnamed "$WORK/h-noentry.err" $H_APPROVED)"
  if [ "$h_mut" = "blocked" ] && [ -z "$h_miss" ]; then
    ok "WITHOUT the entries the same history blocks, naming all five — each entry earns its place"
  else
    bad "falsifier: the entry-less gate returned '${h_mut:-no verdict emitted}', not named:${h_miss:- none} — (i) is not attributable to the entries"
  fi

  # (iii) EXACT — unlisted addresses in both roles. Thirteen distinct identities in
  # history, six of them allowlisted.
  H_NOPE="rj@superpe.in.evil.test xrj@superpe.in stranger@example.com 1377140000randomittin@users.noreply.github.com therishabh16@gmail.com.evil.test xnoreply@github.com dev@example.org"
  h_commit "rj@superpe.in.evil.test" "xrj@superpe.in"
  h_commit "stranger@example.com" "rj@superpe.in"
  h_commit "1377140000randomittin@users.noreply.github.com" "xnoreply@github.com"
  h_commit "therishabh16@gmail.com.evil.test" "dev@example.org"
  h_gate "$WORK/h-exact.err"
  h_exact="$(gate_verdict "$WORK/h-exact.err" identities)"
  # shellcheck disable=SC2086
  h_miss="$(h_unnamed "$WORK/h-exact.err" $H_NOPE)"
  # shellcheck disable=SC2086
  h_clear="$(h_unnamed "$WORK/h-exact.err" $H_APPROVED)"
  if [ "$h_exact" = "blocked" ] && [ "$(h_count "$WORK/h-exact.err")" = "6/13" ] \
     && [ -z "$h_miss" ] && [ "$h_clear" = " $H_APPROVED" ]; then
    ok "lookalikes and a stranger still block (allowlisted=6/13), each named; none of the approved addresses is an offender"
  else
    bad "exact-match proof failed: verdict='${h_exact:-none}', allowlisted=$(h_count "$WORK/h-exact.err") (want 6/13), unnamed offenders:${h_miss:- none}, approved addresses not reported as offenders:$h_clear (want all five)"
  fi
fi

echo ""
echo "selfscan.test.sh: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] || exit 1
exit 0
