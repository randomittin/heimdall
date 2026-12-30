# Pasted-secret filter — what is actually possible, and what this buys you

Owner's requirement, verbatim:

> "a filtering system to always use the keys pasted in chat as variable and never
> send them to target models just the variables that can be saved locally"

The desired shape is *substitution*: you paste `sk-ant-…`, the model receives
`{{HMD_SECRET_1}}`, and the real value stays on your disk. **That exact design is
not implementable in Claude Code.** What IS implementable is a strictly weaker but
genuinely protective control. This document records the evidence for that claim
first, because everything downstream depends on it.

## STEP 0 — what a `UserPromptSubmit` hook can do

Measured against the installed binary, **Claude Code 2.1.251**
(`/Users/rj/.local/share/claude/versions/2.1.251`, `claude --version` → `2.1.251`).

| Capability | Verdict |
|---|---|
| (a) BLOCK the prompt before it is transmitted | **YES** |
| (b) REWRITE / substitute the prompt text that reaches the model | **NO — impossible** |
| (c) ADD context alongside the untouched original text | **YES** |

### (b) is impossible — the field does not exist

Searching the binary for every plausible rewrite field name:

```
$ strings -a /Users/rj/.local/share/claude/versions/2.1.251 \
    | grep -oE '(updatedPrompt|modifiedPrompt|replacePrompt|rewritePrompt|updatedInput|promptOverride)' \
    | sort | uniq -c
  10 replacePrompt
 345 updatedInput
```

`updatedPrompt`, `modifiedPrompt`, `rewritePrompt`, `promptOverride`: **zero hits.**
The two that do appear are both false leads:

- All 10 `replacePrompt` hits are unrelated internal state setters —
  `replacePromptId`, `replacePromptIndex`, `replacePromptCache1hAllowlist`.
- `updatedInput` is the **PreToolUse** tool-input mutation field. It rewrites tool
  *arguments*, never prompt text.

The prompt-submit path itself confirms it. From the same binary:

```js
var JX=(e)=>e.origin?.kind==="plugin"?Rhe(e.text,e.origin.name,{midTurn:!1}):e.text;
var E9=(e,t,r)=>({proceeds:{text:e,sessionTitle:t,...r!==void 0&&r.length>0&&{context:r}}});
var W6e=(e,t,r)=>!e?{ended:XX()}:e.blocked?{...}:{...E9(JX(t),r,t.context),...};
```

On the proceed path the transmitted text is `JX(t)` → `t.text`, the **original**
prompt. Anything a hook returns arrives as a *separate* `context` field. There is
no code path in which hook output replaces `text`.

**Empirical falsification.** A throwaway hook returned every plausible rewrite field
at once (`updatedPrompt`, `modifiedPrompt`, `replacePrompt`, `updatedInput.prompt`,
top-level `prompt`), each set to `REPLACEDMARKERBBB`, plus an `additionalContext` of
`INJECTEDMARKERCCC`. The prompt contained `ORIGINALMARKERAAA`, and asked the model to
list every marker it could see. The model replied:

```
ORIGINALMARKERAAA
INJECTEDMARKERCCC
```

`REPLACEDMARKERBBB` never appeared. The original text was transmitted verbatim and
the hook's output was merely appended. **(b) is falsified, not merely undocumented.**

### (a) works, and the block is genuinely pre-transmission

A hook exiting 2 blocks the prompt:

```
UserPromptSubmit operation blocked by hook:
[…/blockhook.sh]: HOOK SAYS: canary found, blocking this prompt

Original prompt: Reply with the single word OK. ZZCANARYZZ
```

The decisive part is the machine-readable receipt from the same run
(`--output-format json`):

```json
"duration_api_ms": 0,  "num_turns": 0,  "total_cost_usd": 0,
"usage": { "input_tokens": 0, "output_tokens": 0, ... },  "modelUsage": {}
```

**Zero input tokens, zero API milliseconds, zero cost.** No request was made. This is
not an inference from source reading — it is the harness's own accounting, and it is
the strongest evidence in this document. The binary agrees: the blocked branch returns
`shouldQuery:!1`.

Claude Code's *own* fail-closed message for the case where the hooks did not run
confirms the gate sits before transmission:

```
Prompt blocked: the UserPromptSubmit hooks did not run over the submitted text.
```

### The echoed `Original prompt:` is local-only — verified, not assumed

The block message prints your original text back to your terminal so you can recover
it. That echo is **local**. Resuming the blocked session and asking the model what it
could see:

```
$ claude -p "List verbatim every message that exists in this conversation before
             this one. If there are none, reply exactly NOTHING_BEFORE." \
         --resume c2b28e73-8fb2-43bc-98d7-7452727b0d46
NOTHING_BEFORE
```

The blocked turn left no trace in the transmitted conversation. A secret caught by
the filter is not leaked on the blocking turn *or* on any later turn of that session.

### What stays on this machine, measured on Claude Code 2.1.358

The real client, a scratch config, a fake model server on loopback, and a key-shaped value built at run time:

| Hook answer | "Original prompt:" on screen | Files holding the text |
|---|---|---|
| stderr and exit 2 | yes | the session transcript |
| JSON block, `suppressOriginalPrompt` at the top level only | yes | the session transcript |
| JSON block, `suppressOriginalPrompt` inside `hookSpecificOutput` | no | interactive: none, prompt history included, whether typed when idle or during a reply |

`claude -p` records the text in the transcript (a `queue-operation` entry) whatever the hook answers. A resumed session sent the model none
of it. The interactive client puts the refused text back into its input box, so the value is still on the screen until it is edited out.
Heimdall never edits a transcript. Older clients may ignore the field, so the refusal says: if the original prompt shows, or this was
`claude -p`, the text is in `~/.claude/projects`; rotate the key.

## The design this forces: BLOCK-AND-COACH

Because (b) is impossible, seamless substitution cannot be built. The honest design is:

1. Detect keys and passwords in the submitted prompt (`bin/lib/secret_shapes.py`, `bin/lib/secret_values.py`).
2. **Refuse the whole prompt.** Nothing is sent, and heimdall saves nothing. Claude Code's own hook (`heimdall-secret-filter claude-hook` in
   `hooks/hooks.json`) answers with a JSON block that suppresses the prompt's echo; every other caller, and a block that cannot be built,
   gets stderr and exit 2.
3. Say what to do instead: save the value in `.env` (`hmd secret set NAME`, or by hand) and send again with `$NAME`.

Less seamless than substitution, but it genuinely prevents transmission — which
substitution-by-hook cannot do at all, because it does not exist.

Earlier versions also kept the value in `.heimdall/secret-vault.ndjson` and handed out `{{HMD_SECRET_N}}` references. Nothing adds to that
file any more. `heimdall-secret-filter list`, `get` and `exec` still serve one that exists; delete it once its values are in `.env`.

## What is refused

- Known key shapes (Anthropic, OpenAI, OpenRouter, Stripe, Razorpay, Hugging Face, npm, GitLab, SendGrid, Twilio, Slack, Discord, Telegram,
  DigitalOcean, Vercel, GitHub, AWS, Google, JWT and more), also glued to other words, written over several lines or with spaces, as joined
  strings, with invisible characters inside, or base64-encoded.
- Passwords inside connection URLs (`scheme://user:password@host`), private-key blocks (also cut off), Bearer and Basic headers,
  `curl -u`, `user:password` pairs after "creds" or "login", URL-escaped keys.
- Passwords given to a command, quoted or not: `mysql -p`, `sshpass -p`, `redis-cli -a`, `docker login -p`, `unzip -P`, `-storepass`,
  `--pass`, a password piped into `--password-stdin` or `chpasswd`, and the rest of the list in `bin/lib/secret_commands.py`.
- A name in one place and its value in the next: Kubernetes env and task definitions (`name:` then `value:`), XML `<add key= value=>`,
  CloudFormation, Terraform, `define('DB_PASSWORD', '...')`, `ENV DB_PASSWORD ...`, SQL `PASSWORD '...'` and `IDENTIFIED BY`, and JSON
  escaped inside a string.
- In a sentence ("the password is ...", "use token ...", "... is the password"): a value given to a password, token, secret or key word,
  short human passwords included.
- In code and config (an assignment, a comparison, `--password X`, `<password>X</password>`, `cfg['password'] = 'X'`, `setPassword("X")`):
  only a value written out that looks like a credential. Identifiers, calls, member access, types and keywords are code, not values.
- A long random value near a cue word.

In doubt, a sentence is refused and a piece of code is not. Ordinary text passes: env lookups, `$NAME`, placeholders, hashes, UUIDs, paths,
code that handles a secret, local development defaults pointed at this machine (`postgres://postgres:postgres@localhost`, `mysql -uroot
-proot`), and prose such as "the password field is required". The same detector checks phone messages, quick-ask and dashboard questions,
`hmd "task"`, `hmd --team`, `hmd local`, `hmd send`, every argument of `hmd-exec run` and a word typed where a `hmd` command goes. A
prompt event whose prompt cannot be read is refused.

The scan is linear: 200 KB takes under a second. A scan that passes 5 seconds (`HMD_SECRET_SCAN_LIMIT_S`) refuses the prompt.

Measured on this repository's own `bin/`, `relay/` and `test/`: of 7,439 forty-line windows that mention a cue word, 0.94% are refused
(0.50% leaving out windows that hold a key of a known format), from 7.67% before. `test/fixtures/secret-code-windows.txt` keeps a fixed
sample of 150 with a ceiling of 1 in 100. A generated password using Terraform's default symbols (`!@#$%&*()-_=+[]{}<>:?`) is missed about
1 time in 100, when it happens to read as code or as a variable.

## Keeping a key out of the chat: `hmd secret`

The safe way is to never paste the value: keep it in the project's `.env` and refer to it by name.

| Command | What it does |
|---|---|
| `hmd secret set NAME` | You type or paste the value at your own terminal (hidden). Writes `.env` at the git root with mode 0600, makes git ignore it, refuses when `.env` is tracked, updates an existing NAME. Editing `.env` by hand works too. |
| `hmd secret list` | The names in `.env`, never the values. |
| `hmd secret run NAME[,NAME2] -- command` | Puts the values in that one command's environment and masks them (also base64, hex, percent and JSON forms) in what it prints. |
| `hmd secret push NAME user@host:/path/.env` | Sends the value over ssh stdin, never as an argument; the remote file is 0600 and the line is updated, not repeated. |

For a tool that reads a secret from stdin, go through `run` (`printf` is a shell builtin, so the value is in no process's arguments):

```
hmd secret run X -- sh -c 'printf %s "$X" | gh secret set X'
hmd secret run X -- sh -c 'printf %s "$X" | wrangler secret put X'
hmd secret run X -- sh -c 'printf %s "$X" | vercel env add X production'
hmd secret run X -- sh -c 'printf %s "$X" | docker login -u USER --password-stdin'
hmd secret run X -- sh -c 'printf %s "$X" | kubectl create secret generic app --from-file=X=/dev/stdin'
```

No command prints a value, and `secret-read-guard` still blocks reading `.env`, also behind `hmd secret run … -- cat .env`. Masking covers
only what the command prints. It cannot mask a file the command writes (`run X -- sh -c 'echo "$X" > out'` leaves the value in `out`), nor a
transformed value (reversed, encrypted, split, hashed, or any encoding other than the four above), nor what the command sends somewhere
itself. `run` gives the command pipes, not a terminal, for its output.

## Limitations — read this before trusting the filter

- **Nothing client-side can un-send a value already transmitted.** If a secret was
  pasted before this filter existed, or while it was disabled, or in a form the
  detector does not know, it is on the wire and must be **rotated**. Treat rotation,
  not this filter, as the remedy for an exposed key.
- **A detector never catches every secret.** Known misses:
  - a password with no cue word near it, or with a cue in another language,
  - a PIN (the word is not a cue), and digit-only values under six digits,
  - a password that is one ordinary English word ending like "-ing" or "-ed", or several unquoted words ("the password is correct horse"),
  - in code: a password that is one unquoted word and reads as a variable's name (`password = correcthorse`; an upper-case `.env` line or a
    config line with nothing else on it is still refused), a password passed as a plain function argument (`login("admin", "...")`), a
    token or secret shorter than 8 characters or made of ordinary words, and a value that calls itself fake, dummy, sample, example or mock,
  - a 40, 64 or longer hex value with no "is", ":" or "=" tying it to a name (it reads as a commit, a hash or data),
  - a few in a hundred random values that stand near a cue word with no name and no known shape,
  - a key broken up by punctuation or across two messages, or written in another encoding,
  - a value written before its name (`value:` then `name:`), and a value in a Markdown table cell,
  - a prompt piped to `hmd-exec run` on stdin (its arguments are checked).
- **Only typed text is checked.** Images, attached or `@`-mentioned files, files a tool reads, and what commands print reach the model
  without passing this filter.
- **False positives** happen, mostly right next to a cue word. The refusal holds no part of the value; reword it, or use `$NAME`.
- **An old vault is plaintext-equivalent** (`0600` and base64, not encryption). `get` prints a value: run by an agent, that output is sent to
  the model, so use `exec`.
- **`HMD_SECRET_FILTER=off` disables it,** and the block message says so. That is
  deliberate: a security control users cannot turn off gets worked around in worse
  ways. Turning it off transmits the secret.

## What it can guarantee

Exactly one thing, and it holds firmly: **for what the detector recognizes, in a
prompt you submit while the filter is enabled, the value is not transmitted** —
proven by `input_tokens: 0` on the blocked turn, and by `NOTHING_BEFORE` on the
following one.
