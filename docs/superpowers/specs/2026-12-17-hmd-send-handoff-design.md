# hmd send — cross-repo doc handoff by GitHub ID (design)

Operator request 2026-12-17: send a doc/MD file to a teammate by GitHub ID, across
repos, so FE/BE changes reach them (and their hmd) without a Slack message.
Operator: "your call, get it done" — the choices below are the orchestrator's calls.

## Intent
- RJ changes BE → `hmd send docs/api-change.md --to @madhavan` → Madhavan is
  notified on GitHub, and his hmd session surfaces it from its inbox.
- Works when the recipient does NOT run hmd (GitHub notification alone).

## Goals / non-goals / anti-goals
- Goal: one command, GitHub-native delivery, durable audit trail.
- Non-goal: direct hmd-to-hmd relay, Slack, email.
- Anti-goal: leaking a secret in a doc; auto-merge/close; untrusted issue text
  becoming an instruction in the recipient's session.

## Approaches
- (a) GitHub issue (PR for big docs) — PICKED: works without hmd on the other end,
  durable, uses existing `gh` auth.
- (b) Team relay hmd→hmd — needs both on one team; no record; later.
- (c) Both — deferred until (a) proves out.

## Design
Sender: `hmd send <file> --to @user [--repo owner/name] [--note TEXT] [--yes]`
- Target repo: `--repo`, else `.heimdall/peers.json` `{"default_repo": "owner/name"}`,
  else error (exit 2) naming both ways to set it.
- Secret scan the file before anything leaves (existing scanner); hit → exit 1, nothing sent.
- Default = dry-run preview (title, assignee, repo, body size); `--yes` sends.
- Body ≤ 60 KB → `gh issue create` in target repo, assignee @user, label `hmd-handoff`
  (create label if absent), body = note + source repo@sha + path + fenced doc.
- Body > 60 KB → PR to target repo adding `docs/handoffs/<date>-<slug>.md`,
  reviewer @user, label `hmd-handoff`.
- Prints the created URL. Never closes or merges.

Recipient: `hmd send inbox-sync` (run by a SessionStart hook, fail-open, bounded time)
- `gh search issues` open, `label:hmd-handoff assignee:@me`; each not yet seen →
  one line appended to `<repo>/.heimdall/ui/inbox.jsonl` ("handoff from <author>:
  <title> <url>"); seen ids kept in `$HEIMDALL_HOME/handoffs-seen.json`.
- Only title/author/url travel; body is NOT injected (recipient opens the link).
  Existing inbox provenance marker fences it as untrusted.

## Left to the builder
File layout (bin/heimdall-send + bin/lib/hmd_send.py), hook wiring, test fixtures
(fake `gh` on PATH; never real network, never real ~/.heimdall).
