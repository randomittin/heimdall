#!/usr/bin/env bash
# test/heimdall-metric.test.sh — acceptance for the TASK-OUTCOME METRIC EMITTER
# (bin/heimdall-metric) — the missing PRODUCER for the self-improve/dream loop.
#
# Before this bin existed, .planning/metrics.jsonl carried ONLY metric:"parallelism"
# rows and ZERO metric:"task" rows, so `heimdall-dream` computed honest_empty=True
# every night forever: a correct falsifier with its fuel line unconnected. These
# cases prove the fuel line, end to end, and prove it cannot be faked.
#
# Hermetic: every case runs against a THROWAWAY repo. Nothing here touches a live
# transcript, the network, a real model, or the real .planning dir.
#
# FALSIFIABLE claims proven:
#   (1)  EMIT — a task record lands as ONE JSON line carrying every field the ask
#        names: task type, model tier, effort, wall-clock, first-try AC outcome,
#        retry count, escalation.
#   (2)  CONSUMED — heimdall-self-improve `collect` aggregates the emitted rows into
#        the comparable scalar (it is not merely well-formed, it is READ).
#   (3)  NEVER-FAILS — an unwritable target is a SILENT no-op at exit 0. A metrics
#        write failing must never surface an error to the user.
#   (4)  NEVER-FAILS (usage) — a malformed/incomplete call is also exit 0 + no row.
#        --strict is the opt-in that lets THIS test see the failure.
#   (5)  NO PROMPT CONTENT — free text offered as a task type is slugged + capped;
#        a prompt/secret cannot survive into the corpus. No body/content/prompt key.
#   (6)  INTEGRITY — an off-ladder model tier or a non pass|fail outcome is DROPPED,
#        so a bogus row can never pollute the routing evidence.
#   (7)  ATOMIC APPEND — N concurrent emitters produce N intact, parseable lines
#        (single O_APPEND write under PIPE_BUF — parallel agents cannot interleave).
#   (8)  FIRST-TRY IS THE SCALAR — `outcome` is first-try AC pass/fail (what routing
#        is graded on); `final` is the eventual verdict. A task that failed first try
#        but eventually passed reads fail/pass — the two are NOT conflated.
#   (9)  ESCALATION — an escalated task records the tier it escalated to, and the
#        two-hop haiku->sonnet->opus case yields clean per-tier observations.
#   (10) DREAM CONSUMES REAL DATA — a corpus emitted ONLY by this bin drives
#        heimdall-dream to a real recommendation (honest_empty=false).
#   (11) HONEST EMPTY SURVIVES — an empty corpus still yields honest_empty=true.
#   (12) SAMPLE-SIZE FLOOR — dream REFUSES to act below the floor: a thin corpus
#        (below the floor) yields NO routing suggestion, and the floor cannot be
#        argued down with --min-samples.
#   (13) FALSIFIABILITY — a corpus where a tier is obviously WORSE yields a
#        recommendation AGAINST that tier (escalate away from it), never toward it.
#   (14) TRUNCATION WARNS — a --type/--effort/--source value wider than its cap is
#        still written (truncated), but ONLY after a stderr warning names the
#        before/after value and the cap — silent truncation of provenance fields
#        is exactly how "hook-subagentstop" became "hook-subagentsto" with no trace.
#   (15) HONEST OMISSION — --type/--outcome are OPTIONAL. Omitting either records
#        it (and --final, when --outcome is omitted) as JSON null rather than
#        inventing a value — a hook that cannot truthfully know a field must be
#        able to say so instead of guessing.
#   (16) HONEST "UNKNOWN" MODEL — --model stays REQUIRED (a bare omission is
#        still rejected, unweakened), but the literal value "unknown" is an
#        explicit, deliberate carve-out that records model as JSON null, never
#        as the string "unknown" — for a caller (e.g. a git hook) that must
#        supply something but genuinely has no live model signal to report.
#        Any OTHER off-ladder value is still dropped exactly as before.
#   (17) TOKENS — --tokens N records the real spend as an integer (the seam
#        bin/heimdall-metric-hook's _sum_tokens feeds from a transcript's own
#        message.usage totals); omitting it records JSON null, matching (15)'s
#        honest-omission contract (never a fabricated 0); a MEASURED zero stays
#        a real 0, distinguishable from "unmeasured"; a negative value is
#        Rejected exactly like any other malformed field (4).
#   (18) LOCAL SESSIONS — in a session on local models the row is never a Claude
#        tier, whatever --model says (the model itself, the SubagentStop hook, a
#        phone switch to local); a switch back to Claude records Claude again;
#        self-improve counts no local row for a tier; the local model is named
#        only where the setup says which one answered.

set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
CLI="$ROOT/bin/heimdall-metric"
SI="$ROOT/bin/heimdall-self-improve"
DREAM="$ROOT/bin/heimdall-dream"

PASS=0
FAIL=0
ok()  { PASS=$((PASS+1)); printf "  \033[32mPASS\033[0m %s\n" "$1"; }
bad() { FAIL=$((FAIL+1)); printf "  \033[31mFAIL\033[0m %s\n" "$1"; }

command -v jq >/dev/null 2>&1 || { echo "FATAL: jq required" >&2; exit 2; }
PY="$(command -v python3 || command -v python)"
[ -x "$CLI" ] || { echo "FATAL: $CLI not executable" >&2; exit 2; }

WORK="$(mktemp -d -t hmd-metric-test)"
FAKE_LLAMA_PID=""
trap '[ -z "$FAKE_LLAMA_PID" ] || kill "$FAKE_LLAMA_PID" 2>/dev/null || true; chmod -R u+w "$WORK" 2>/dev/null || true; rm -rf "$WORK"' EXIT

# A suite started from inside `hmd local` inherits its markers, and every row below would then read as local. Cases that are about
# a local session set them themselves (18).
unset HMD_LOCAL_SESSION_URL HMD_LOCAL_SESSION_SETTINGS HMD_BACKEND HMD_EXEC_BACKEND HMD_LOCAL_STRATEGY_FILE 2>/dev/null || true
export HOME="$WORK/home"
mkdir -p "$HOME"

# HERMETIC: the emitter writes BOTH the repo's .planning and dream's relocated state dir
# under $HEIMDALL_HOME (bin/lib/dream_data.py), so that the nightly LaunchAgent — which
# cannot read a TCC-protected repo at all — still sees new evidence. Unredirected, every
# throwaway record below would land in the OPERATOR'S real ~/.heimdall/data. Point it at
# the throwaway tree the trap already reclaims.
export HEIMDALL_HOME="$WORK/heimdall-home"
mkdir -p "$HEIMDALL_HOME"

mk_repo() { local d="$WORK/$1"; mkdir -p "$d/.planning"; printf '%s' "$d"; }
rows()    { [ -f "$1/.planning/metrics.jsonl" ] || return 0
            wc -l < "$1/.planning/metrics.jsonl" | tr -d ' '; }
last()    { tail -n 1 "$1/.planning/metrics.jsonl"; }

echo "heimdall-metric acceptance"
echo "=========================="

# ── (1) EMIT ───────────────────────────────────────────────────────────────────
R="$(mk_repo emit)"
"$CLI" --repo "$R" task --type lint --model haiku --effort default \
       --outcome pass --retries 0 --wall-secs 42 >/dev/null

L="$(last "$R")"
printf '%s' "$L" | jq -e '.metric=="task"' >/dev/null \
  && ok "(1) emits metric=\"task\"" || bad "(1) wrong metric key: $L"
printf '%s' "$L" | jq -e '.task_type=="lint" and .model=="haiku" and .effort=="default"' >/dev/null \
  && ok "(1) carries task_type + model tier + effort" || bad "(1) missing routing fields: $L"
printf '%s' "$L" | jq -e '.outcome=="pass" and .retries==0 and .wall_secs==42' >/dev/null \
  && ok "(1) carries first-try outcome + retry count + wall-clock" || bad "(1) missing outcome fields: $L"
printf '%s' "$L" | jq -e 'has("escalated_to") and has("ts") and has("schema")' >/dev/null \
  && ok "(1) carries escalation slot + timestamp + schema version" || bad "(1) missing envelope: $L"
[ "$(rows "$R")" = "1" ] && ok "(1) exactly ONE line appended" || bad "(1) wrong row count: $(rows "$R")"

# ── (2) CONSUMED by the real aggregator ────────────────────────────────────────
for i in 1 2 3; do
  "$CLI" --repo "$R" task --type lint --model haiku --outcome fail --retries 2 >/dev/null
done
C="$("$PY" "$SI" --repo "$R" collect)"
[ "$(printf '%s' "$C" | jq -r '.total_task_records')" = "4" ] \
  && ok "(2) self-improve collect READS the emitted rows (4 records)" \
  || bad "(2) collect saw $(printf '%s' "$C" | jq -r '.total_task_records') records"
[ "$(printf '%s' "$C" | jq -r '.cells[] | select(.task_type=="lint") | .pass_rate')" = "0.25" ] \
  && ok "(2) emitted rows aggregate to the comparable scalar (pass_rate 0.25)" \
  || bad "(2) wrong aggregated pass_rate"

# ── (3) NEVER-FAILS: unwritable target is a silent no-op at exit 0 ─────────────
R2="$(mk_repo unwritable)"
chmod a-w "$R2/.planning"
set +e
OUT="$("$CLI" --repo "$R2" task --type lint --model haiku --outcome pass 2>&1)"; RC=$?
set -e
chmod u+w "$R2/.planning"
[ "$RC" = "0" ] && ok "(3) unwritable metrics dir exits 0 (never fails a task)" \
  || bad "(3) unwritable dir exited $RC (would surface an error to the user)"
[ -z "$OUT" ] && ok "(3) unwritable metrics dir is SILENT (no stderr noise)" \
  || bad "(3) unwritable dir printed: $OUT"
[ ! -f "$R2/.planning/metrics.jsonl" ] && ok "(3) no partial row written" \
  || bad "(3) wrote a row into an unwritable dir"

# ── (4) NEVER-FAILS on a malformed call; --strict opts in to seeing it ────────
R3="$(mk_repo malformed)"
set +e
"$CLI" --repo "$R3" task --type lint --outcome pass >/dev/null 2>&1; RC=$?
set -e
[ "$RC" = "0" ] && ok "(4) missing required field exits 0 (never fails a task)" \
  || bad "(4) malformed call exited $RC"
[ "$(rows "$R3")" = "" ] && ok "(4) malformed call writes NO row" \
  || bad "(4) malformed call wrote $(rows "$R3") rows"
set +e
"$CLI" --repo "$R3" --strict task --type lint --outcome pass >/dev/null 2>&1; RC=$?
set -e
[ "$RC" != "0" ] && ok "(4) --strict surfaces the failure (exit $RC) for callers that want it" \
  || bad "(4) --strict swallowed a malformed call"

# ── (5) NO PROMPT CONTENT — free text is slugged + capped ─────────────────────
R4="$(mk_repo noleak)"
"$CLI" --repo "$R4" task \
  --type 'Fix the AWS key AKIA1234567890ABCDEF in src/config.ts and redeploy prod' \
  --model opus --outcome pass >/dev/null
L="$(last "$R4")"
grep -q 'AKIA1234567890ABCDEF' <<<"$L" \
  && bad "(5) LEAKED a secret-shaped token into the corpus: $L" \
  || ok "(5) free text cannot carry a secret into the corpus"
TT="$(printf '%s' "$L" | jq -r '.task_type')"
[ "${#TT}" -le 32 ] && ok "(5) task_type capped at 32 chars (got ${#TT})" \
  || bad "(5) task_type not capped: ${#TT} chars"
grep -Eq '^[a-z0-9][a-z0-9_-]*$' <<<"$TT" \
  && ok "(5) task_type is a strict slug ($TT)" || bad "(5) task_type not slugged: $TT"
printf '%s' "$L" | jq -e 'has("prompt") or has("body") or has("content") or has("files")' >/dev/null \
  && bad "(5) record carries a prompt/body/content/files key" \
  || ok "(5) no prompt/body/content/files key exists in the record"

# ── (6) INTEGRITY — off-ladder tier / bad outcome are DROPPED ─────────────────
R5="$(mk_repo integrity)"
"$CLI" --repo "$R5" task --type lint --model gpt-4 --outcome pass >/dev/null 2>&1 || true
[ "$(rows "$R5")" = "" ] && ok "(6) off-ladder model tier is DROPPED (corpus stays routable)" \
  || bad "(6) accepted an off-ladder model tier"
"$CLI" --repo "$R5" task --type lint --model haiku --outcome maybe >/dev/null 2>&1 || true
[ "$(rows "$R5")" = "" ] && ok "(6) non pass|fail outcome is DROPPED" \
  || bad "(6) accepted a non pass|fail outcome"

# ── (7) ATOMIC APPEND under concurrency ───────────────────────────────────────
R6="$(mk_repo concurrent)"
i=0
while [ "$i" -lt 24 ]; do
  "$CLI" --repo "$R6" task --type test --model sonnet --outcome pass --wall-secs "$i" &
  i=$((i+1))
done
wait
[ "$(rows "$R6")" = "24" ] && ok "(7) 24 concurrent emits -> 24 lines (no lost writes)" \
  || bad "(7) concurrent emits produced $(rows "$R6") lines"
BADLINES="$("$PY" -c '
import json,sys
n=0
for line in open(sys.argv[1]):
    line=line.strip()
    if not line: continue
    try: json.loads(line)
    except Exception: n+=1
print(n)' "$R6/.planning/metrics.jsonl")"
[ "$BADLINES" = "0" ] && ok "(7) every concurrent line parses (no interleaving)" \
  || bad "(7) $BADLINES interleaved/corrupt lines"

# ── (8) FIRST-TRY IS THE SCALAR, `final` is separate ──────────────────────────
R7="$(mk_repo firsttry)"
"$CLI" --repo "$R7" task --type code --model sonnet --outcome fail --final pass \
       --retries 2 --wall-secs 300 >/dev/null
L="$(last "$R7")"
printf '%s' "$L" | jq -e '.outcome=="fail" and .final=="pass"' >/dev/null \
  && ok "(8) first-try FAIL + eventual PASS are recorded distinctly" \
  || bad "(8) conflated first-try with final: $L"
C="$("$PY" "$SI" --repo "$R7" collect)"
[ "$(printf '%s' "$C" | jq -r '.cells[0].pass_rate')" = "0.0" ] \
  && ok "(8) the routing scalar grades FIRST TRY (pass_rate 0.0, not 1.0)" \
  || bad "(8) scalar credited an eventual pass to the routing tier"
"$CLI" --repo "$R7" task --type code --model sonnet --outcome pass >/dev/null
L="$(last "$R7")"
printf '%s' "$L" | jq -e '.final=="pass"' >/dev/null \
  && ok "(8) --final defaults to --outcome when unstated" || bad "(8) final default wrong: $L"

# ── (9) ESCALATION ────────────────────────────────────────────────────────────
R8="$(mk_repo escalate)"
"$CLI" --repo "$R8" task --type code --model haiku --outcome fail --escalated-to sonnet >/dev/null
"$CLI" --repo "$R8" task --type code --model sonnet --outcome fail --escalated-to opus >/dev/null
"$CLI" --repo "$R8" task --type code --model opus --outcome pass >/dev/null
printf '%s' "$(last "$R8")" | jq -e '.escalated_to==null' >/dev/null \
  && ok "(9) a non-escalated task records escalated_to=null" || bad "(9) escalated_to not null"
E="$("$PY" -c '
import json,sys
rows=[json.loads(l) for l in open(sys.argv[1]) if l.strip()]
print(",".join("%s->%s" % (r["model"], r["escalated_to"]) for r in rows if r.get("escalated_to")))
' "$R8/.planning/metrics.jsonl")"
[ "$E" = "haiku->sonnet,sonnet->opus" ] \
  && ok "(9) two-hop escalation reads haiku->sonnet->opus" || bad "(9) escalation chain wrong: $E"
C="$("$PY" "$SI" --repo "$R8" collect)"
[ "$(printf '%s' "$C" | jq -r '.cells | length')" = "3" ] \
  && ok "(9) escalation yields one clean observation PER TIER (3 cells)" \
  || bad "(9) escalation did not produce per-tier observations"

# ── (10) DREAM CONSUMES A CORPUS THIS BIN EMITTED ─────────────────────────────
# 24 lint-on-haiku tasks, 5 pass -> pass_rate 0.21, far below healthy, above floor.
R9="$(mk_repo dreamreal)"
i=0
while [ "$i" -lt 24 ]; do
  if [ "$i" -lt 5 ]; then O=pass; else O=fail; fi
  "$CLI" --repo "$R9" task --type lint --model haiku --outcome "$O" --retries 1 --wall-secs 30 >/dev/null
  i=$((i+1))
done
D="$("$PY" "$DREAM" --repo "$R9" run --json)"
[ "$(printf '%s' "$D" | jq -r '.honest_empty')" = "false" ] \
  && ok "(10) dream on a REAL emitted corpus is NOT honest_empty" \
  || bad "(10) dream still honest_empty on 24 real records"
[ "$(printf '%s' "$D" | jq -r '.counts.suggested_changes')" -ge 1 ] \
  && ok "(10) dream produces a real suggestion (not \"nothing to suggest\")" \
  || bad "(10) dream suggested nothing on real evidence"
grep -q 'hyp-esc-lint-haiku' "$(printf '%s' "$D" | jq -r '.report_path')" \
  && ok "(10) the morning report names the escalate hypothesis" \
  || bad "(10) report missing the hypothesis"

# ── (11) HONEST EMPTY SURVIVES ────────────────────────────────────────────────
R10="$(mk_repo emptycorpus)"
D="$("$PY" "$DREAM" --repo "$R10" run --json)"
[ "$(printf '%s' "$D" | jq -r '.honest_empty')" = "true" ] \
  && ok "(11) empty corpus -> honest_empty=true (guard intact)" \
  || bad "(11) honest_empty did not fire on an empty corpus"
grep -q 'Nothing to suggest' "$(printf '%s' "$D" | jq -r '.report_path')" \
  && ok "(11) report says \"Nothing to suggest\" rather than fabricating" \
  || bad "(11) empty report fabricated content"
R11="$(mk_repo parallelismonly)"
printf '%s\n' '{"ts":"2026-08-01T00:00:00Z","metric":"parallelism","total_turns":9,"parallel_ratio":0.2}' \
  > "$R11/.planning/metrics.jsonl"
D="$("$PY" "$DREAM" --repo "$R11" run --json)"
[ "$(printf '%s' "$D" | jq -r '.honest_empty')" = "true" ] \
  && ok "(11) a parallelism-only corpus is still honestly empty" \
  || bad "(11) non-task rows were mistaken for evidence"

# ── (12) SAMPLE-SIZE FLOOR — dream refuses to act below it ────────────────────
R12="$(mk_repo thin)"
i=0
while [ "$i" -lt 6 ]; do
  "$CLI" --repo "$R12" task --type lint --model haiku --outcome fail >/dev/null
  i=$((i+1))
done
D="$("$PY" "$DREAM" --repo "$R12" run --json)"
[ "$(printf '%s' "$D" | jq -r '.counts.suggested_changes')" = "0" ] \
  && ok "(12) 6 samples (below floor) -> ZERO routing suggestions" \
  || bad "(12) dream acted on 6 samples"
[ "$(printf '%s' "$D" | jq -r '.min_samples')" -ge 20 ] \
  && ok "(12) dream reports the enforced floor (>= 20)" \
  || bad "(12) dream did not report an enforced floor"
D="$("$PY" "$DREAM" --repo "$R12" run --min-samples 3 --json)"
[ "$(printf '%s' "$D" | jq -r '.counts.suggested_changes')" = "0" ] \
  && ok "(12) --min-samples 3 CANNOT argue the floor down" \
  || bad "(12) floor was overridden by --min-samples 3"
[ "$(printf '%s' "$D" | jq -r '.min_samples_floor_enforced')" = "true" ] \
  && ok "(12) dream flags that it clamped the caller's request up to the floor" \
  || bad "(12) floor clamp not reported"
grep -q 'sample-size floor' "$(printf '%s' "$D" | jq -r '.report_path')" \
  && ok "(12) the report explains the floor rather than silently doing nothing" \
  || bad "(12) report does not explain the floor"

# ── (13) FALSIFIABILITY — recommend AGAINST an obviously worse tier ───────────
# haiku is obviously worse at `code` (2/22) while opus is flawless (22/22).
R13="$(mk_repo falsify)"
i=0
while [ "$i" -lt 22 ]; do
  if [ "$i" -lt 2 ]; then O=pass; else O=fail; fi
  "$CLI" --repo "$R13" task --type code --model haiku --outcome "$O" --retries 3 >/dev/null
  "$CLI" --repo "$R13" task --type docs --model opus --outcome pass --retries 0 >/dev/null
  i=$((i+1))
done
H="$("$PY" "$SI" --repo "$R13" hypotheses --min-samples 20)"
printf '%s' "$H" | jq -e '.hypotheses[] | select(.id=="hyp-esc-code-haiku" and .proposal.from_model=="haiku" and .proposal.to_model=="sonnet")' >/dev/null \
  && ok "(13) obviously-worse tier -> recommends escalating AWAY from haiku" \
  || bad "(13) did not recommend against the worse tier"
printf '%s' "$H" | jq -e '[.hypotheses[] | select(.proposal.to_model=="haiku")] | length == 0' >/dev/null \
  && ok "(13) never recommends routing INTO the tier that is failing" \
  || bad "(13) recommended routing into the failing tier"
printf '%s' "$H" | jq -e '.hypotheses[] | select(.id=="hyp-cheap-docs-opus")' >/dev/null \
  && ok "(13) flawless expensive tier -> proposes the cheaper tier (cost win)" \
  || bad "(13) missed the cheapen hypothesis"

# ── (14) TRUNCATION WARNS — never silent ──────────────────────────────────────
R14="$(mk_repo truncwarn)"
ERR="$("$CLI" --repo "$R14" task --type lint --model sonnet --source hook-subagentstop 2>&1 >/dev/null)"
printf '%s' "$ERR" | grep -q -- '--source' && printf '%s' "$ERR" | grep -q 'hook-subagentstop' \
  && ok "(14) an over-cap --source WARNS on stderr, naming the field and the untruncated value" \
  || bad "(14) truncation was silent: stderr was: $ERR"
L="$(last "$R14")"
[ "$(printf '%s' "$L" | jq -r '.source')" = "hook-subagentsto" ] \
  && ok "(14) the record still gets WRITTEN with the truncated value (warn, never drop)" \
  || bad "(14) truncated record wrong: $L"
ERR2="$("$CLI" --repo "$R14" task --type lint --model sonnet --source cli 2>&1 >/dev/null)"
[ -z "$ERR2" ] && ok "(14) a --source within the cap warns about NOTHING" \
  || bad "(14) an untruncated value still warned: $ERR2"

# ── (15) HONEST OMISSION — --type/--outcome are optional, never guessed ───────
R15="$(mk_repo honestomit)"
"$CLI" --repo "$R15" task --model haiku >/dev/null
L="$(last "$R15")"
printf '%s' "$L" | jq -e '.task_type==null and .outcome==null and .final==null and .model=="haiku"' >/dev/null \
  && ok "(15) omitting --type/--outcome records both (and --final) as null, model still lands" \
  || bad "(15) honest omission produced a fabricated field: $L"
[ "$(rows "$R15")" = "1" ] && ok "(15) exactly one row written despite two omitted fields" \
  || bad "(15) omission wrote $(rows "$R15") rows"
"$CLI" --repo "$R15" task --model sonnet --type security >/dev/null
L="$(last "$R15")"
printf '%s' "$L" | jq -e '.task_type=="security" and .outcome==null' >/dev/null \
  && ok "(15) --type alone is honored independently of --outcome staying null" \
  || bad "(15) partial omission wrong: $L"

# ── (16) HONEST "UNKNOWN" MODEL — an explicit, deliberate non-guess ──────────
# A caller that genuinely cannot observe which tier ran (e.g. a plain git hook,
# per bin/heimdall-gate-run) must still supply --model (it stays required —
# forgetting the flag is still a caller bug, exactly as (4) already proves),
# but gets an HONEST way to say so: the literal value "unknown" records JSON
# null, exactly like an omitted --type/--outcome, never the fabricated string
# "unknown" itself.
R16="$(mk_repo unknownmodel)"
"$CLI" --repo "$R16" task --model unknown --outcome pass >/dev/null
if [ "$(rows "$R16")" = "1" ]; then
  ok "(16) --model unknown writes exactly one row"
  L="$(last "$R16")"
  printf '%s' "$L" | jq -e '.model==null and .outcome=="pass"' >/dev/null \
    && ok "(16) --model unknown records model=null (never the string \"unknown\")" \
    || bad "(16) --model unknown mishandled: $L"
else
  bad "(16) --model unknown wrote $(rows "$R16") rows, expected 1 (no record to inspect)"
fi

# (16) does not weaken (4): --model is STILL required — omitting the flag
# entirely (never passing "unknown") is still a malformed call, exit 0, no NEW row.
BEFORE16="$(rows "$R16")"
set +e
"$CLI" --repo "$R16" task --type lint --outcome pass >/dev/null 2>&1; RC=$?
set -e
[ "$RC" = "0" ] && [ "$(rows "$R16")" = "$BEFORE16" ] \
  && ok "(16) omitting --model ENTIRELY is still rejected (required flag unweakened)" \
  || bad "(16) omitting --model was silently accepted — (4)'s required-flag guarantee broke"

# a non-"unknown" off-ladder value is still DROPPED exactly like (6) — "unknown"
# is the ONE deliberate carve-out, not a loosening of validation in general.
BEFORE16B="$(rows "$R16")"
"$CLI" --repo "$R16" task --model gpt-4 --outcome pass >/dev/null 2>&1 || true
[ "$(rows "$R16")" = "$BEFORE16B" ] && ok "(16) a non-\"unknown\" off-ladder tier is still DROPPED" \
  || bad "(16) validation loosened beyond the \"unknown\" carve-out"

# ── (17) TOKENS — real spend recorded; honest null on omission; 0 != unmeasured ─
# bin/heimdall-metric-hook's _sum_tokens measures real message.usage totals off a
# dying subagent's own transcript; this proves the CLI seam that spend flows
# through: --tokens N records the real integer, omitting the flag records JSON
# null (never a fabricated 0, matching (15)'s honest-omission contract), and a
# MEASURED zero-token attempt stays a real 0 — distinguishable from "unmeasured".
R17="$(mk_repo tokens)"
"$CLI" --repo "$R17" task --type code --model sonnet --outcome pass --tokens 15234 >/dev/null
L="$(last "$R17")"
printf '%s' "$L" | jq -e '.tokens==15234' >/dev/null \
  && ok "(17) --tokens N records the real integer" \
  || bad "(17) tokens not recorded: $L"

"$CLI" --repo "$R17" task --type code --model sonnet --outcome pass >/dev/null
L="$(last "$R17")"
printf '%s' "$L" | jq -e '.tokens==null' >/dev/null \
  && ok "(17) omitting --tokens records null, never a fabricated 0" \
  || bad "(17) omission fabricated a value: $L"

"$CLI" --repo "$R17" task --type code --model sonnet --outcome pass --tokens 0 >/dev/null
L="$(last "$R17")"
printf '%s' "$L" | jq -e '.tokens==0' >/dev/null \
  && ok "(17) a MEASURED zero is recorded as 0, not null (0 != unmeasured)" \
  || bad "(17) measured zero corrupted: $L"

set +e
OUT="$("$CLI" --repo "$R17" --strict task --model sonnet --outcome pass --tokens -5 2>&1 >/dev/null)"; RC=$?
set -e
[ "$RC" = "2" ] && printf '%s' "$OUT" | grep -q -- '--tokens' \
  && ok "(17) a negative --tokens is REJECTED under --strict (exit 2, names the flag)" \
  || bad "(17) negative tokens not rejected: rc=$RC out=$OUT"

BEFORE17="$(rows "$R17")"
"$CLI" --repo "$R17" task --model sonnet --outcome pass --tokens -5 >/dev/null 2>&1 || true
[ "$(rows "$R17")" = "$BEFORE17" ] \
  && ok "(17) without --strict, the same bad --tokens is a silent no-op (no row, no crash)" \
  || bad "(17) bad tokens wrote a row anyway"

# ── (18) LOCAL SESSIONS — work done on local models is never a Claude tier ────
# Reproduced: in `hmd via local` the model (qwen) logged its own work with --model opus and self-improve then credited opus with it.
# What a session runs on is read from how hmd marks the process at hand, never from what --model says or how the session began.
# The model server is the only fake here: `hmd local`'s gateway, the SubagentStop hook and the phone switch's own functions are real.
cat > "$WORK/llama.py" <<'PY'
import json, os, sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

LOADED = {"value": "loaded", "args": ["llama-server", "--ctx-size", "262144"]}
MODELS = [{"id": name, "status": LOADED} for name in ("qwen", "muse", "decide")]


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        """The test reads the rows, not a server log."""
        return None

    def do_GET(self):
        data = json.dumps({"data": MODELS}).encode()
        self.send_response(200)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)


server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
server.daemon_threads = True
with open(sys.argv[1] + ".tmp", "w") as handle:
    handle.write(str(server.server_address[1]))
os.rename(sys.argv[1] + ".tmp", sys.argv[1])
server.serve_forever()
PY
"$PY" "$WORK/llama.py" "$WORK/llama-port" & FAKE_LLAMA_PID=$!
for _ in $(seq 1 100); do [ -s "$WORK/llama-port" ] && break; sleep 0.05; done
[ -s "$WORK/llama-port" ] || { echo "FATAL: the fake model server did not start" >&2; exit 2; }
local_config() { printf '{"base_url": "http://127.0.0.1:%s"%s}\n' "$(cat "$WORK/llama-port")" "${1:+, $1}" > "$HEIMDALL_HOME/local.json"; }
local_config

# Stands for claude: it logs its own work as opus (the bug), then one of its coder subagents stops.
cat > "$WORK/fake-claude" <<EOF
#!/usr/bin/env bash
"$CLI" --repo "\$SESSION_REPO" task --type code --model opus --outcome pass --source orchestrator
printf '{"agent_type":"coder"}' | "$ROOT/bin/heimdall-metric-hook" stop --repo "\$SESSION_REPO"
EOF
chmod +x "$WORK/fake-claude"
models() { jq -r '.model' "$1/.planning/metrics.jsonl" 2>/dev/null | tr '\n' ' '; }

R18="$(mk_repo localsession)"
SESSION_REPO="$R18" "$ROOT/bin/heimdall-local" run -- "$WORK/fake-claude" </dev/null >"$WORK/local.log" 2>&1 \
  || bad "(18) the local session did not run: $(cat "$WORK/local.log")"
[ "$(models "$R18")" = "local local " ] \
  && ok "(18) in a local session neither the model's own '--model opus' row nor the SubagentStop hook's row is a Claude tier" \
  || bad "(18) local work was recorded as: $(models "$R18")"
[ "$(jq -r '.source' "$R18/.planning/metrics.jsonl" 2>/dev/null | tr '\n' ' ')" = "orchestrator subagentstop " ] \
  && ok "(18) both rows are still written, by their own lanes" || bad "(18) a row went missing: $(cat "$R18/.planning/metrics.jsonl" 2>/dev/null)"

# A claude session, as bin/heimdall marks it: unchanged.
R19="$(mk_repo cloudsession)"
HMD_BACKEND=claude-code "$CLI" --repo "$R19" task --type code --model sonnet --outcome fail --escalated-to opus >/dev/null
printf '%s' "$(last "$R19")" | jq -e '.model=="sonnet" and .escalated_to=="opus"' >/dev/null \
  && ok "(18) a claude session records the tier and escalation the caller gave" || bad "(18) a claude row changed: $(last "$R19")"

# The phone switches a running session. The real switch functions compose the next child's command and environment.
switched() {  # $1 repo, $2 the launcher's HMD_BACKEND, $3 the plan the switch was given
  (
    export SESSION_REPO="$1" HMD_BACKEND="$2" HMD_EXEC_BACKEND=claude-code
    if [ "$2" = local ]; then export HMD_LOCAL_STRATEGY_FILE="$WORK/sw/local-strategy"; fi
    # shellcheck source=/dev/null
    . "$ROOT/bin/lib/hmd_supervise_switch.sh"
    _HMD_SW_CLOUD=claude _HMD_SW_EXEC="" _HMD_SW_DIR="$WORK/sw" _HMD_SW_CLAUDE="$WORK/fake-claude"
    _HMD_SW_LOCAL="$ROOT/bin/heimdall-local" _HMD_SW_BASE=() _HMD_SW_NEW="$3"
    _hmd_sw_use new
    "$_HMD_SV_BIN" ${_HMD_SV_ARGS[@]+"${_HMD_SV_ARGS[@]}"} </dev/null >"$WORK/switch.log" 2>&1
  )
}
R20="$(mk_repo switchback)"
switched "$R20" local $'ai=claude\nchoice=claude:opus\narg=--model\narg=claude-opus-5' || bad "(18) the switch to claude failed: $(cat "$WORK/switch.log")"
[ "$(models "$R20")" = "opus sonnet " ] \
  && ok "(18) a session switched from local back to Claude records Claude" || bad "(18) after the switch to Claude: $(models "$R20")"
R21="$(mk_repo switchlocal)"
switched "$R21" claude-code $'ai=local\nchoice=local:auto\nstrategy=ensemble' || bad "(18) the switch to local failed: $(cat "$WORK/switch.log")"
[ "$(models "$R21")" = "local local " ] \
  && ok "(18) a session switched from Claude to local records local" || bad "(18) after the switch to local: $(models "$R21")"

# self-improve judges routing from these rows: local ones are in no Claude tier's pass rate.
R22="$(mk_repo localevidence)"
for i in 1 2 3; do
  HMD_BACKEND=local "$CLI" --repo "$R22" task --type code --model haiku --outcome fail >/dev/null
done
HMD_LOCAL_SESSION_URL=http://127.0.0.1:1 "$CLI" --repo "$R22" task --type code --model opus --outcome fail >/dev/null
"$CLI" --repo "$R22" task --type code --model haiku --outcome pass >/dev/null
C="$("$PY" "$SI" --repo "$R22" collect)"
[ "$(printf '%s' "$C" | jq -r '[.cells[] | select(.model=="haiku" or .model=="sonnet" or .model=="opus") | "\(.model):\(.passes)/\(.samples)"] | join(",")')" = "haiku:1/1" ] \
  && ok "(18) self-improve counts only the cloud row for a Claude tier" \
  || bad "(18) local rows reached a Claude tier: $(printf '%s' "$C" | jq -c '.cells')"
[ "$("$PY" "$SI" --repo "$R22" hypotheses --min-samples 3 | jq -r '.count')" = "0" ] \
  && ok "(18) failures on local models propose no tier escalation" || bad "(18) self-improve proposed a change from local rows"

# The local model is named only where the setup says which one answered, never from what the caller typed.
R23="$(mk_repo localnames)"
named() { HMD_BACKEND=local "$CLI" --repo "$R23" "$@" >/dev/null 2>&1; }
printf 'fast\n' > "$WORK/strategy"
HMD_LOCAL_STRATEGY_FILE="$WORK/strategy" named task --model opus
[ "$(last "$R23" | jq -r '.model')" = "qwen" ] \
  && ok "(18) with the fast strategy the phone chose, the row names the fast model" || bad "(18) fast strategy: $(last "$R23")"
local_config '"roles": {"fast": "qwen2.5-coder", "strong": "qwen2.5-coder"}'
named task --model sonnet
[ "$(last "$R23" | jq -r '.model')" = "qwen2.5-coder" ] \
  && ok "(18) a setup with one model names it, dots and all" || bad "(18) one-model setup: $(last "$R23")"
named task --model unknown
last "$R23" | jq -e '.model==null' >/dev/null \
  && ok "(18) --model unknown claims no model and stays null (the gate runner's rows)" || bad "(18) unknown: $(last "$R23")"
local_config '"roles": {"fast": "claude-opus-5", "strong": "claude-opus-5"}'
named task --model opus
[ "$(last "$R23" | jq -r '.model')" = "local" ] \
  && ok "(18) a local model that carries a Claude name is recorded as local" || bad "(18) Claude-named alias: $(last "$R23")"
local_config
named task --model qwen --outcome fail --escalated-to opus
printf '%s' "$(last "$R23")" | jq -e '.model=="local" and .escalated_to=="local" and .outcome=="fail"' >/dev/null \
  && ok "(18) an off-ladder --model is not dropped in a local session, and an escalation there stayed local" \
  || bad "(18) escalation / typed name: $(last "$R23")"
printf 'not json\n' > "$HEIMDALL_HOME/local.json"
BEFORE18="$(rows "$R23")"
set +e
OUT="$(HMD_BACKEND=local "$CLI" --repo "$R23" task --model opus 2>&1)"; RC=$?
set -e
[ "$RC" = "0" ] && [ -z "$OUT" ] && [ "$(rows "$R23")" = "$((BEFORE18 + 1))" ] && [ "$(last "$R23" | jq -r '.model')" = "local" ] \
  && ok "(18) an unreadable local.json still records local, silently and at exit 0" \
  || bad "(18) broken local.json: rc=$RC out=$OUT row=$(last "$R23")"

echo
echo "-----------------------------------"
# ROLL-UP FORMAT IS LOAD-BEARING, not cosmetic. test/run-all.sh:196 parses the board with
# `grep -oE '[0-9]+ passed, [0-9]+ failed'` and, per its rule 5, reports a suite whose counts
# it cannot parse as UNPARSED — "counts UNKNOWN, not assumed pass". This suite used to print
# "PASS: 41  FAIL: 0", which that regex never matches, so 41 green assertions scored as a
# question mark on every board run: indistinguishable from a suite that asserted NOTHING and
# exited 0. Emit the canonical "<suite>: N passed, M failed" the other 268 suites emit.
printf "heimdall-metric: %d passed, %d failed\n" "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ] || exit 1
