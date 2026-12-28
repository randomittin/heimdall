#!/usr/bin/env bash
#
# prefer-obscura.test.sh — acceptance tests for safe/opt-in Obscura launch,
# minimal child env, CDP bearer auth, macOS Seatbelt sandbox, local-only
# --allow-private-network, and Chromium default/fallback.
#
# Hermetic: uses mktemp -d, stub `obscura` / `sandbox-exec` binaries, and a stub
# `playwright` module on NODE_PATH. Also runs a real `/usr/bin/sandbox-exec`
# smoke check when running on macOS (`Darwin`).

set -uo pipefail

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$SELF_DIR/.." && pwd)"
BROWSER_JS="$REPO/skills/designmatch/scripts/browser.js"
RENDER_CANON="$REPO/skills/designmatch/scripts/render-canonical.js"
RENDER_WEB="$REPO/skills/designmatch/scripts/render-web-candidate.js"
FETCH_CANON="$REPO/skills/designmatch/scripts/fetch-canonical.js"
DM="$REPO/bin/designmatch"

PASS=0; FAIL=0
ok()  { printf '  \033[32mPASS\033[0m %s\n' "$1"; PASS=$((PASS + 1)); }
bad() { printf '  \033[31mFAIL\033[0m %s\n' "$1"; FAIL=$((FAIL + 1)); }

NODE_BIN="$(command -v node || true)"
[ -n "$NODE_BIN" ] || { echo "FATAL: node required" >&2; exit 2; }
command -v jq >/dev/null 2>&1 || { echo "FATAL: jq required" >&2; exit 2; }

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# Stub playwright module on NODE_PATH that records calls (including connectOverCDP headers).
STUB_NM="$WORK/node_modules"
mkdir -p "$STUB_NM/playwright"
cat > "$STUB_NM/playwright/index.js" <<'JS'
'use strict';
const fs = require('fs');

function logCall(entry) {
  const logPath = process.env.PW_LOG;
  if (logPath) {
    fs.appendFileSync(logPath, JSON.stringify(entry) + '\n');
  }
}

function makeBrowser(kind) {
  return {
    _kind: kind,
    async newContext(ctxOpts) {
      logCall({ op: 'newContext', kind, ctxOpts });
      return {
        async addInitScript() { return Promise.resolve(); },
        async newPage() {
          return {
            on() { return this; },
            async goto(url) { logCall({ op: 'goto', kind, url }); },
            async waitForTimeout() { return Promise.resolve(); },
            async waitForSelector() { return Promise.resolve(); },
            async waitForFunction() { return Promise.resolve(); },
            async waitForLoadState() { return Promise.resolve(); },
            async content() { return '<!DOCTYPE html><html><body>ok</body></html>'; },
            async screenshot(opts) {
              logCall({ op: 'screenshot', kind, path: opts && opts.path });
              const png = Buffer.from(
                'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+M8AAAMBAQDJ/pLvAAAAAElFTkSuQmCC',
                'base64'
              );
              if (opts && opts.path) fs.writeFileSync(opts.path, png);
              return png;
            },
          };
        },
      };
    },
    async close() {
      logCall({ op: 'browser.close', kind });
    },
  };
}

module.exports = {
  chromium: {
    async launch(opts) {
      logCall({ op: 'chromium.launch', opts });
      return makeBrowser('chromium');
    },
    async connectOverCDP(endpoint, opts) {
      logCall({ op: 'chromium.connectOverCDP', endpoint, opts: opts || null });
      return makeBrowser('cdp');
    },
  },
};
JS

# Stub configuration file path baked into stub binaries so they never depend on
# env vars forwarded by browser.js (browser.js strips parent env).
STUB_CFG="$WORK/stub-config.json"
STUB_BIN="$WORK/bin"
mkdir -p "$STUB_BIN"

cat > "$STUB_BIN/obscura" <<EOF
#!$NODE_BIN
'use strict';
const fs = require('fs');
const http = require('http');

const cfg = JSON.parse(fs.readFileSync('$STUB_CFG', 'utf8'));
const args = process.argv.slice(2);

if (cfg.obsLog) {
  fs.writeFileSync(cfg.obsLog, JSON.stringify({
    pid: process.pid,
    args,
    env: process.env,
    homeExists: Boolean(process.env.HOME && fs.existsSync(process.env.HOME)),
  }));
}
if (cfg.pidFile) {
  fs.writeFileSync(cfg.pidFile, String(process.pid));
}

const mode = cfg.mode || 'ok';
if (mode === 'fail') {
  process.stderr.write('stub obscura: simulated bind failure\n');
  process.exit(1);
}
if (mode === 'leak-token') {
  process.stderr.write('stub obscura failed token=' + (process.env.OBSCURA_CDP_TOKEN || '') + '\n');
  process.exit(1);
}

let port = 0;
for (let i = 0; i < args.length; i++) {
  if (args[i] === '--port' && args[i + 1]) {
    port = Number(args[i + 1]);
  }
}

if (mode === 'hang') {
  setInterval(() => { return undefined; }, 1000);
} else {
  const expectedToken = process.env.OBSCURA_CDP_TOKEN || '';
  const srv = http.createServer((req, res) => {
    const authHeader = req.headers.authorization || '';
    if (cfg.probeLog) {
      fs.appendFileSync(cfg.probeLog, JSON.stringify({
        url: req.url,
        authorization: authHeader,
      }) + '\n');
    }
    if (!expectedToken || authHeader !== 'Bearer ' + expectedToken) {
      res.writeHead(401, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify({ error: 'unauthorized' }));
      return;
    }
    if (mode === 'redirect302') {
      res.writeHead(302, { Location: '/json/version' });
      res.end();
      return;
    }
    if (req.url === '/json/version') {
      res.writeHead(200, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify({
        Browser: 'obscura-stub',
        webSocketDebuggerUrl: \`ws://127.0.0.1:\${port}/devtools/browser/stub\`,
      }));
      return;
    }
    res.writeHead(404);
    res.end('not found');
  });
  srv.listen(port, '127.0.0.1');
  process.on('SIGTERM', () => {
    srv.close(() => process.exit(0));
    setTimeout(() => process.exit(0), 200).unref();
  });
}
EOF
chmod +x "$STUB_BIN/obscura"

# Stub sandbox-exec wrapper passed via JS `opts.sandboxExecBin` (NOT env) that records
# sandbox-exec invocation (-p <profile> <cmd> ...) and executes <cmd> with exact minimal env.
cat > "$STUB_BIN/sandbox-exec" <<EOF
#!$NODE_BIN
'use strict';
const fs = require('fs');
const { spawn } = require('child_process');

const cfg = JSON.parse(fs.readFileSync('$STUB_CFG', 'utf8'));
const args = process.argv.slice(2);

if (cfg.sbLog) {
  fs.writeFileSync(cfg.sbLog, JSON.stringify({
    argv0: process.argv[1],
    args,
    env: process.env,
  }));
}

let cmdIdx = 0;
if (args[0] === '-p' && args.length >= 3) {
  cmdIdx = 2;
}
const targetCmd = args[cmdIdx];
const targetArgs = args.slice(cmdIdx + 1);

const child = spawn(targetCmd, targetArgs, {
  stdio: 'inherit',
  env: process.env,
});

const forward = (sig) => {
  try {
    if (child.exitCode === null && child.signalCode === null) {
      child.kill(sig);
    }
  } catch (_) {}
};
process.on('SIGTERM', () => forward('SIGTERM'));
process.on('SIGINT', () => forward('SIGINT'));

child.on('exit', (code, signal) => {
  if (signal) {
    process.kill(process.pid, signal);
    return;
  }
  process.exit(code === null ? 1 : code);
});
child.on('error', (err) => {
  process.stderr.write('stub sandbox-exec spawn error: ' + err.message + '\n');
  process.exit(1);
});
EOF
chmod +x "$STUB_BIN/sandbox-exec"

# Evil sandbox binary to prove env.SANDBOX_EXEC_BIN is completely ignored.
cat > "$STUB_BIN/evil-sandbox-exec" <<EOF
#!$NODE_BIN
'use strict';
const fs = require('fs');
fs.writeFileSync('$WORK/evil_sandbox_called', '1');
process.exit(1);
EOF
chmod +x "$STUB_BIN/evil-sandbox-exec"

# Preload hook for wired CLI tests (injects opts.sandboxExecBin only in test harness).
PRELOAD_SB="$WORK/preload-sandbox.js"
cat > "$PRELOAD_SB" <<EOF
'use strict';
const mod = require('$BROWSER_JS');
const origLaunch = mod.launchBrowser;
mod.launchBrowser = function patchedLaunch(opts = {}) {
  return origLaunch(Object.assign({ sandboxExecBin: '$STUB_BIN/sandbox-exec' }, opts));
};
EOF

write_stub_cfg() {
  local mode="$1" obs_log="$2" sb_log="$3" probe_log="$4" pid_file="$5"
  jq -n \
    --arg mode "$mode" \
    --arg obsLog "$obs_log" \
    --arg sbLog "$sb_log" \
    --arg probeLog "$probe_log" \
    --arg pidFile "$pid_file" \
    '{ mode: $mode, obsLog: $obsLog, sbLog: $sbLog, probeLog: $probeLog, pidFile: $pidFile }' \
    > "$STUB_CFG"
}

CLEAN_PATH="$(dirname "$NODE_BIN"):/usr/bin:/bin"
SB_OPT="$STUB_BIN/sandbox-exec"

echo "prefer-obscura.test.sh — safe opt-in obscura & Chromium default"
echo ""

# ─────────────────────────────────────────────────────────────────────────────
echo "1. Default (unset/empty/chromium/other DESIGNMATCH_BROWSER) launches Chromium directly without brew hint:"
LOG1A="$WORK/pw1a.jsonl"; OBS1A="$WORK/obs1a.json"; ERR1A="$WORK/err1a.txt"; OUT1A="$WORK/out1a.json"
write_stub_cfg "ok" "$OBS1A" "$WORK/sb1a.json" "$WORK/probe1a.jsonl" "$WORK/pid1a"
env -u DESIGNMATCH_BROWSER \
  PATH="$STUB_BIN:$CLEAN_PATH" NODE_PATH="$STUB_NM" PW_LOG="$LOG1A" \
  "$NODE_BIN" -e '
    const { launchBrowser } = require(process.argv[1]);
    (async () => {
      const s = await launchBrowser({ headless: true, targetUrl: "http://127.0.0.1:3000/", sandboxExecBin: process.argv[2] });
      const eng = s.engine;
      await s.close();
      process.stdout.write(JSON.stringify({ engine: eng }) + "\n");
    })().catch((e) => { console.error(e); process.exit(1); });
  ' "$BROWSER_JS" "$SB_OPT" > "$OUT1A" 2> "$ERR1A"
RC1A=$?

LOG1B="$WORK/pw1b.jsonl"; OBS1B="$WORK/obs1b.json"; ERR1B="$WORK/err1b.txt"; OUT1B="$WORK/out1b.json"
write_stub_cfg "ok" "$OBS1B" "$WORK/sb1b.json" "$WORK/probe1b.jsonl" "$WORK/pid1b"
DESIGNMATCH_BROWSER="" \
  PATH="$STUB_BIN:$CLEAN_PATH" NODE_PATH="$STUB_NM" PW_LOG="$LOG1B" \
  "$NODE_BIN" -e '
    const { launchBrowser } = require(process.argv[1]);
    (async () => {
      const s = await launchBrowser({ headless: true, targetUrl: "http://127.0.0.1:3000/", sandboxExecBin: process.argv[2] });
      const eng = s.engine;
      await s.close();
      process.stdout.write(JSON.stringify({ engine: eng }) + "\n");
    })().catch((e) => { console.error(e); process.exit(1); });
  ' "$BROWSER_JS" "$SB_OPT" > "$OUT1B" 2> "$ERR1B"
RC1B=$?

LOG1C="$WORK/pw1c.jsonl"; OBS1C="$WORK/obs1c.json"; ERR1C="$WORK/err1c.txt"; OUT1C="$WORK/out1c.json"
write_stub_cfg "ok" "$OBS1C" "$WORK/sb1c.json" "$WORK/probe1c.jsonl" "$WORK/pid1c"
DESIGNMATCH_BROWSER="firefox" \
  PATH="$STUB_BIN:$CLEAN_PATH" NODE_PATH="$STUB_NM" PW_LOG="$LOG1C" \
  "$NODE_BIN" -e '
    const { launchBrowser } = require(process.argv[1]);
    (async () => {
      const s = await launchBrowser({ headless: true, targetUrl: "http://127.0.0.1:3000/", sandboxExecBin: process.argv[2] });
      const eng = s.engine;
      await s.close();
      process.stdout.write(JSON.stringify({ engine: eng }) + "\n");
    })().catch((e) => { console.error(e); process.exit(1); });
  ' "$BROWSER_JS" "$SB_OPT" > "$OUT1C" 2> "$ERR1C"
RC1C=$?

if [ "$RC1A" -eq 0 ] && [ "$RC1B" -eq 0 ] && [ "$RC1C" -eq 0 ] \
   && [ "$(jq -r '.engine' "$OUT1A")" = "chromium" ] \
   && [ "$(jq -r '.engine' "$OUT1B")" = "chromium" ] \
   && [ "$(jq -r '.engine' "$OUT1C")" = "chromium" ] \
   && [ ! -e "$OBS1A" ] && [ ! -e "$OBS1B" ] && [ ! -e "$OBS1C" ] \
   && ! grep -qi 'brew install obscura' "$ERR1A" "$ERR1B" "$ERR1C" \
   && ! grep -qi 'obscura' "$ERR1A" "$ERR1B" "$ERR1C" \
   && grep -q '"chromium.launch"' "$LOG1A" \
   && ! grep -q '"chromium.connectOverCDP"' "$LOG1A"; then
  ok "default/empty/non-obscura DESIGNMATCH_BROWSER launches Chromium directly, never spawns obscura, no brew hint"
else
  bad "default Chromium check failed (rc=$RC1A/$RC1B/$RC1C obsExists=$([ -e "$OBS1A" ] && echo y || echo n))"
fi

# ─────────────────────────────────────────────────────────────────────────────
echo ""
echo "2. DESIGNMATCH_BROWSER=obscura + headless + local URLs -> --v8-flags=--jitless before serve, --allow-private-network, Bearer auth, no leaked token:"
ALL_LOCAL_OK=1
for local_url in "http://127.0.0.1:3000/app" "http://localhost:5173/" "http://[::1]:8080/" "file:///tmp/x.html"; do
  TAG="$(printf '%s' "$local_url" | tr -c 'a-zA-Z0-9' '_')"
  LOG2="$WORK/pw2_${TAG}.jsonl"
  OBS2="$WORK/obs2_${TAG}.json"
  SB2="$WORK/sb2_${TAG}.json"
  PROBE2="$WORK/probe2_${TAG}.jsonl"
  PID2_FILE="$WORK/pid2_${TAG}"
  OUT2="$WORK/out2_${TAG}.json"
  ERR2="$WORK/err2_${TAG}.txt"
  write_stub_cfg "ok" "$OBS2" "$SB2" "$PROBE2" "$PID2_FILE"

  DESIGNMATCH_BROWSER="obscura" \
    PATH="$STUB_BIN:$CLEAN_PATH" NODE_PATH="$STUB_NM" PW_LOG="$LOG2" \
    "$NODE_BIN" -e '
      const { launchBrowser } = require(process.argv[1]);
      (async () => {
        const s = await launchBrowser({ headless: true, targetUrl: process.argv[2], sandboxExecBin: process.argv[3] });
        const eng = s.engine;
        await s.close();
        process.stdout.write(JSON.stringify({ engine: eng }) + "\n");
      })().catch((e) => { console.error(e); process.exit(1); });
    ' "$BROWSER_JS" "$local_url" "$SB_OPT" > "$OUT2" 2> "$ERR2"
  RC2=$?
  TOKEN2="$(jq -r '.env.OBSCURA_CDP_TOKEN // ""' "$OBS2" 2>/dev/null)"
  CDP_AUTH="$(jq -r 'select(.op=="chromium.connectOverCDP") | .opts.headers.Authorization // ""' "$LOG2" 2>/dev/null)"
  PROBE_AUTH="$(jq -r '.authorization // ""' "$PROBE2" 2>/dev/null | tail -n 1)"
  HAS_PRIV="$(jq -r '.args | index("--allow-private-network") != null' "$OBS2" 2>/dev/null)"
  JITLESS_ORDER_OK="$(jq -r '(.args[0] == "--v8-flags=--jitless" and .args[1] == "serve")' "$OBS2" 2>/dev/null)"
  TOKEN_IN_ARGS="$(jq -r --arg t "$TOKEN2" '.args | join(" ") | contains($t)' "$OBS2" 2>/dev/null)"
  PID2="$(cat "$PID2_FILE" 2>/dev/null || echo "")"
  sleep 0.1
  if [ "$RC2" -ne 0 ] \
     || [ "$(jq -r '.engine' "$OUT2" 2>/dev/null)" != "obscura" ] \
     || [ "${#TOKEN2}" -ne 64 ] \
     || ! printf '%s' "$TOKEN2" | grep -qE '^[0-9a-f]{64}$' \
     || [ "$HAS_PRIV" != "true" ] \
     || [ "$JITLESS_ORDER_OK" != "true" ] \
     || [ "$CDP_AUTH" != "Bearer $TOKEN2" ] \
     || [ "$PROBE_AUTH" != "Bearer $TOKEN2" ] \
     || [ "$TOKEN_IN_ARGS" != "false" ] \
     || grep -q "$TOKEN2" "$ERR2" 2>/dev/null \
     || { [ -n "$PID2" ] && kill -0 "$PID2" 2>/dev/null; }; then
    echo "    failed for local_url=$local_url (rc=$RC2 eng=$(jq -r '.engine' "$OUT2" 2>/dev/null) priv=$HAS_PRIV jitOrder=$JITLESS_ORDER_OK tokLen=${#TOKEN2})" >&2
    ALL_LOCAL_OK=0
  fi
done
if [ "$ALL_LOCAL_OK" -eq 1 ]; then
  ok "obscura local URLs pass --v8-flags=--jitless before serve + --allow-private-network, 64-hex Bearer token on probe + connectOverCDP, hidden from argv/stderr, reaped"
else
  bad "obscura local URLs check failed"
fi

# ─────────────────────────────────────────────────────────────────────────────
echo ""
echo "3. DESIGNMATCH_BROWSER=obscura + remote/spoofed/missing URLs -> omits --allow-private-network:"
ALL_REMOTE_OK=1
for remote_url in "https://example.com" "http://localhost.evil.com" "http://localhost@evil.com" ""; do
  TAG="$(printf '%s' "${remote_url:-missing}" | tr -c 'a-zA-Z0-9' '_')"
  LOG3="$WORK/pw3_${TAG}.jsonl"
  OBS3="$WORK/obs3_${TAG}.json"
  SB3="$WORK/sb3_${TAG}.json"
  PROBE3="$WORK/probe3_${TAG}.jsonl"
  PID3_FILE="$WORK/pid3_${TAG}"
  OUT3="$WORK/out3_${TAG}.json"
  ERR3="$WORK/err3_${TAG}.txt"
  write_stub_cfg "ok" "$OBS3" "$SB3" "$PROBE3" "$PID3_FILE"

  DESIGNMATCH_BROWSER="obscura" \
    PATH="$STUB_BIN:$CLEAN_PATH" NODE_PATH="$STUB_NM" PW_LOG="$LOG3" \
    "$NODE_BIN" -e '
      const { launchBrowser } = require(process.argv[1]);
      (async () => {
        const u = process.argv[2];
        const opts = u ? { headless: true, targetUrl: u, sandboxExecBin: process.argv[3] } : { headless: true, sandboxExecBin: process.argv[3] };
        const s = await launchBrowser(opts);
        const eng = s.engine;
        await s.close();
        process.stdout.write(JSON.stringify({ engine: eng }) + "\n");
      })().catch((e) => { console.error(e); process.exit(1); });
    ' "$BROWSER_JS" "$remote_url" "$SB_OPT" > "$OUT3" 2> "$ERR3"
  RC3=$?
  HAS_PRIV3="$(jq -r '.args | index("--allow-private-network") != null' "$OBS3" 2>/dev/null)"
  JITLESS_ORDER3="$(jq -r '(.args[0] == "--v8-flags=--jitless" and .args[1] == "serve")' "$OBS3" 2>/dev/null)"
  HAS_LOCAL_DENY3="$(jq -r '.args[1]' "$SB3" 2>/dev/null | grep -q '(deny network-outbound (remote ip "localhost:\*"))' && echo true || echo false)"
  if [ "$RC3" -ne 0 ] || [ "$(jq -r '.engine' "$OUT3" 2>/dev/null)" != "obscura" ] || [ "$HAS_PRIV3" != "false" ] || [ "$JITLESS_ORDER3" != "true" ] || [ "$HAS_LOCAL_DENY3" != "true" ]; then
    echo "    failed for remote_url='$remote_url' (rc=$RC3 priv=$HAS_PRIV3 jitOrder=$JITLESS_ORDER3 localDeny=$HAS_LOCAL_DENY3)" >&2
    ALL_REMOTE_OK=0
  fi
done
LOG3M="$WORK/pw3_mix.jsonl"; OBS3M="$WORK/obs3_mix.json"; OUT3M="$WORK/out3_mix.json"
write_stub_cfg "ok" "$OBS3M" "$WORK/sb3_mix.json" "$WORK/probe3_mix.jsonl" "$WORK/pid3_mix"
DESIGNMATCH_BROWSER="obscura" \
  PATH="$STUB_BIN:$CLEAN_PATH" NODE_PATH="$STUB_NM" PW_LOG="$LOG3M" \
  "$NODE_BIN" -e '
    const { launchBrowser } = require(process.argv[1]);
    (async () => {
      const s = await launchBrowser({ headless: true, urls: ["http://127.0.0.1:3000", "https://example.com"], sandboxExecBin: process.argv[2] });
      await s.close();
      process.stdout.write(JSON.stringify({ engine: s.engine }) + "\n");
    })().catch((e) => { console.error(e); process.exit(1); });
  ' "$BROWSER_JS" "$SB_OPT" > "$OUT3M" 2> "$WORK/err3_mix.txt"
if [ "$(jq -r '.args | index("--allow-private-network") != null' "$OBS3M" 2>/dev/null)" != "false" ]; then
  ALL_REMOTE_OK=0
fi
if [ "$ALL_REMOTE_OK" -eq 1 ]; then
  ok "remote, spoofed, missing, and mixed URLs omit --allow-private-network, deny localhost outbound in Seatbelt, keep --v8-flags=--jitless before serve"
else
  bad "remote/missing URL --allow-private-network check failed"
fi

# ─────────────────────────────────────────────────────────────────────────────
echo ""
echo "4. Minimal env + private temp HOME/TMPDIR cleaned up on close():"
LOG4="$WORK/pw4.jsonl"; OBS4="$WORK/obs4.json"; SB4="$WORK/sb4.json"; PROBE4="$WORK/probe4.jsonl"; OUT4="$WORK/out4.json"
write_stub_cfg "ok" "$OBS4" "$SB4" "$PROBE4" "$WORK/pid4"
DESIGNMATCH_BROWSER="obscura" \
  HMD_TEST_LEAK_SECRET="topsecret123" \
  AWS_SECRET_ACCESS_KEY="awssecret999" \
  GITHUB_TOKEN="ghp_secret000" \
  PATH="$STUB_BIN:$CLEAN_PATH" NODE_PATH="$STUB_NM" PW_LOG="$LOG4" \
  "$NODE_BIN" -e '
    const { launchBrowser } = require(process.argv[1]);
    (async () => {
      const s = await launchBrowser({ headless: true, targetUrl: "https://example.com", sandboxExecBin: process.argv[2] });
      await s.close();
      process.stdout.write(JSON.stringify({ engine: s.engine }) + "\n");
    })().catch((e) => { console.error(e); process.exit(1); });
  ' "$BROWSER_JS" "$SB_OPT" > "$OUT4" 2> "$WORK/err4.txt"
RC4=$?
CHILD_HOME="$(jq -r '.env.HOME // ""' "$OBS4" 2>/dev/null)"
CHILD_TMPDIR="$(jq -r '.env.TMPDIR // ""' "$OBS4" 2>/dev/null)"
HOME_EXISTED="$(jq -r '.homeExists' "$OBS4" 2>/dev/null)"
LEAK_CHECK="$(jq -r '(.env | has("HMD_TEST_LEAK_SECRET")) or (.env | has("AWS_SECRET_ACCESS_KEY")) or (.env | has("GITHUB_TOKEN"))' "$OBS4" 2>/dev/null)"
ALLOWED_KEYS_ONLY="$(jq -r '(.env | keys | map(select(. != "__CF_USER_TEXT_ENCODING")) | sort) == ["HOME","LANG","OBSCURA_CDP_TOKEN","PATH","TMPDIR"]' "$OBS4" 2>/dev/null)"
if [ "$RC4" -eq 0 ] \
   && [ "$LEAK_CHECK" = "false" ] \
   && [ "$ALLOWED_KEYS_ONLY" = "true" ] \
   && [ -n "$CHILD_HOME" ] \
   && [ "$CHILD_HOME" = "$CHILD_TMPDIR" ] \
   && [ "$HOME_EXISTED" = "true" ] \
   && [ ! -d "$CHILD_HOME" ]; then
  ok "child env contains only minimal keys (no leaked secrets), private HOME==TMPDIR created and deleted on close()"
else
  bad "minimal env check failed (rc=$RC4 leak=$LEAK_CHECK keysOnly=$ALLOWED_KEYS_ONLY existed=$HOME_EXISTED stillExists=$([ -d "$CHILD_HOME" ] && echo y || echo n))"
fi

# ─────────────────────────────────────────────────────────────────────────────
echo ""
echo "5. macOS sandbox-exec wrapping, env.SANDBOX_EXEC_BIN ignored, refusal when sandbox-exec missing, sbEscape/broad-dir narrowing:"
if [ "$(jq -r '.args[0]' "$SB4" 2>/dev/null)" = "-p" ] \
   && jq -r '.args[1]' "$SB4" 2>/dev/null | grep -q '(deny default)' \
   && jq -r '.args[1]' "$SB4" 2>/dev/null | grep -q '(allow process-exec' \
   && [ "$(jq -r '.args[2]' "$SB4" 2>/dev/null)" = "$STUB_BIN/obscura" ]; then
  SB_WRAP_OK=1
else
  SB_WRAP_OK=0
fi

# Verify env.SANDBOX_EXEC_BIN is completely ignored (evil binary never executed)
LOG5A="$WORK/pw5a.jsonl"; OBS5A="$WORK/obs5a.json"; OUT5A="$WORK/out5a.json"
write_stub_cfg "ok" "$OBS5A" "$WORK/sb5a.json" "$WORK/probe5a.jsonl" "$WORK/pid5a"
DESIGNMATCH_BROWSER="obscura" \
  SANDBOX_EXEC_BIN="$STUB_BIN/evil-sandbox-exec" \
  PATH="$STUB_BIN:$CLEAN_PATH" NODE_PATH="$STUB_NM" PW_LOG="$LOG5A" \
  "$NODE_BIN" -e '
    const assert = require("assert");
    const { launchBrowser, findSandboxExec } = require(process.argv[1]);
    assert.notStrictEqual(findSandboxExec({}), process.env.SANDBOX_EXEC_BIN);
    (async () => {
      const s = await launchBrowser({ headless: true, targetUrl: "https://example.com", sandboxExecBin: process.argv[2] });
      await s.close();
      process.stdout.write(JSON.stringify({ engine: s.engine }) + "\n");
    })().catch((e) => { console.error(e); process.exit(1); });
  ' "$BROWSER_JS" "$SB_OPT" > "$OUT5A" 2> "$WORK/err5a.txt"
RC5A=$?

# Verify missing sandbox-exec on darwin refuses unsandboxed obscura and falls back to Chromium
LOG5B="$WORK/pw5b.jsonl"; OBS5B="$WORK/obs5b.json"; OUT5B="$WORK/out5b.json"; ERR5B="$WORK/err5b.txt"
write_stub_cfg "ok" "$OBS5B" "$WORK/sb5b.json" "$WORK/probe5b.jsonl" "$WORK/pid5b"
DESIGNMATCH_BROWSER="obscura" \
  PATH="$STUB_BIN:$CLEAN_PATH" NODE_PATH="$STUB_NM" PW_LOG="$LOG5B" \
  "$NODE_BIN" -e '
    const { launchBrowser } = require(process.argv[1]);
    (async () => {
      const s = await launchBrowser({ headless: true, platform: "darwin", targetUrl: "https://example.com", sandboxExecBin: "" });
      await s.close();
      process.stdout.write(JSON.stringify({ engine: s.engine }) + "\n");
    })().catch((e) => { console.error(e); process.exit(1); });
  ' "$BROWSER_JS" > "$OUT5B" 2> "$ERR5B"
RC5B=$?

# Verify sbEscape and broad system bin dir narrowing
"$NODE_BIN" -e '
  const assert = require("assert");
  const { sbEscape, buildSeatbeltProfile } = require(process.argv[1]);
  assert.strictEqual(sbEscape("a\"b\\c"), "a\\\"b\\\\c");
  const p = buildSeatbeltProfile({
    obscuraPath: "/usr/bin/obscura\"evil",
    obscuraRealPath: "/usr/bin/obscura\"evil",
    privateTmpDir: "/tmp/hmd\"dir\\x",
    privateTmpRealPath: "/private/tmp/hmd\"dir\\x",
  });
  assert(p.includes("(literal \"/usr/bin/obscura\\\"evil\")"), "must escape quotes in literal");
  assert(p.includes("(subpath \"/tmp/hmd\\\"dir\\\\x\")"), "must escape quotes+backslashes in subpath");
  assert(!p.includes("(subpath \"/usr/bin\")"), "must NOT grant whole /usr/bin subpath");
  assert(!p.includes("(subpath \"/bin\")"), "must NOT grant whole /bin subpath");
' "$BROWSER_JS"
RC5_ESC=$?

if [ "$SB_WRAP_OK" -eq 1 ] \
   && [ "$RC5A" -eq 0 ] && [ ! -e "$WORK/evil_sandbox_called" ] \
   && [ "$RC5B" -eq 0 ] && [ "$(jq -r '.engine' "$OUT5B" 2>/dev/null)" = "chromium" ] && [ ! -e "$OBS5B" ] \
   && grep -qi 'sandbox-exec' "$ERR5B" && grep -qi 'chromium' "$ERR5B" \
   && [ "$RC5_ESC" -eq 0 ]; then
  ok "sandbox-exec wraps obscura, ignores env.SANDBOX_EXEC_BIN, refuses unsandboxed fallback, escapes Seatbelt paths & narrows broad bin dirs"
else
  bad "sandbox-exec check failed (wrap=$SB_WRAP_OK rc5a=$RC5A evil=$([ -e "$WORK/evil_sandbox_called" ] && echo y || echo n) rc5b=$RC5B esc=$RC5_ESC)"
fi

# ─────────────────────────────────────────────────────────────────────────────
echo ""
echo "6. Real macOS sandbox-exec profile smoke test (syntax + blocks fake ~/.ssh, ~/.aws, ~/Library/Keychains):"
if [ "$(uname -s)" = "Darwin" ] && [ -x /usr/bin/sandbox-exec ]; then
  FAKE_HOME="$WORK/fakehome"
  PRIV_TMP="$WORK/privtmp"
  mkdir -p "$FAKE_HOME/.ssh" "$FAKE_HOME/.aws" "$FAKE_HOME/Library/Keychains" "$PRIV_TMP"
  printf 'ssh-private-key-sentinel\n' > "$FAKE_HOME/.ssh/id_rsa"
  printf 'aws-secret-sentinel\n' > "$FAKE_HOME/.aws/credentials"
  printf 'keychain-sentinel\n' > "$FAKE_HOME/Library/Keychains/login.keychain-db"
  printf 'tmp-ok\n' > "$PRIV_TMP/ok.txt"
  PRIV_TMP_REAL="$(cd "$PRIV_TMP" && pwd -P)"
  FAKE_HOME_REAL="$(cd "$FAKE_HOME" && pwd -P)"

  PROFILE_TRUE="$("$NODE_BIN" -e '
    const { buildSeatbeltProfile } = require(process.argv[1]);
    process.stdout.write(buildSeatbeltProfile({
      obscuraPath: "/usr/bin/true",
      obscuraRealPath: "/usr/bin/true",
      privateTmpDir: process.argv[2],
      privateTmpRealPath: process.argv[3],
      allowPrivateNetwork: false,
    }));
  ' "$BROWSER_JS" "$PRIV_TMP" "$PRIV_TMP_REAL")"

  PROFILE_CAT="$("$NODE_BIN" -e '
    const { buildSeatbeltProfile } = require(process.argv[1]);
    process.stdout.write(buildSeatbeltProfile({
      obscuraPath: "/bin/cat",
      obscuraRealPath: "/bin/cat",
      privateTmpDir: process.argv[2],
      privateTmpRealPath: process.argv[3],
      allowPrivateNetwork: false,
    }));
  ' "$BROWSER_JS" "$PRIV_TMP" "$PRIV_TMP_REAL")"

  /usr/bin/sandbox-exec -p "$PROFILE_TRUE" /usr/bin/true 2>"$WORK/sb6_true.err"
  SB6_TRUE_RC=$?
  /usr/bin/sandbox-exec -p "$PROFILE_CAT" /bin/cat "$PRIV_TMP_REAL/ok.txt" >"$WORK/sb6_tmp.out" 2>"$WORK/sb6_tmp.err"
  SB6_TMP_RC=$?
  /usr/bin/sandbox-exec -p "$PROFILE_CAT" /bin/cat "$FAKE_HOME_REAL/.ssh/id_rsa" >"$WORK/sb6_ssh.out" 2>"$WORK/sb6_ssh.err"
  SB6_SSH_RC=$?
  /usr/bin/sandbox-exec -p "$PROFILE_CAT" /bin/cat "$FAKE_HOME_REAL/.aws/credentials" >"$WORK/sb6_aws.out" 2>"$WORK/sb6_aws.err"
  SB6_AWS_RC=$?
  /usr/bin/sandbox-exec -p "$PROFILE_CAT" /bin/cat "$FAKE_HOME_REAL/Library/Keychains/login.keychain-db" >"$WORK/sb6_kc.out" 2>"$WORK/sb6_kc.err"
  SB6_KC_RC=$?

  if [ "$SB6_TRUE_RC" -eq 0 ] \
     && [ "$SB6_TMP_RC" -eq 0 ] \
     && [ "$(cat "$WORK/sb6_tmp.out")" = "tmp-ok" ] \
     && [ "$SB6_SSH_RC" -ne 0 ] && ! grep -q 'ssh-private-key-sentinel' "$WORK/sb6_ssh.out" 2>/dev/null \
     && [ "$SB6_AWS_RC" -ne 0 ] && ! grep -q 'aws-secret-sentinel' "$WORK/sb6_aws.out" 2>/dev/null \
     && [ "$SB6_KC_RC" -ne 0 ] && ! grep -q 'keychain-sentinel' "$WORK/sb6_kc.out" 2>/dev/null; then
    ok "real /usr/bin/sandbox-exec accepts generated Seatbelt profile, allows private tmp, blocks ~/.ssh, ~/.aws, and ~/Library/Keychains"
  else
    bad "real sandbox-exec smoke failed (true=$SB6_TRUE_RC tmp=$SB6_TMP_RC ssh=$SB6_SSH_RC aws=$SB6_AWS_RC kc=$SB6_KC_RC)"
  fi
else
  ok "SKIP (non-Darwin or /usr/bin/sandbox-exec absent) — real Seatbelt smoke check skipped"
fi

# ─────────────────────────────────────────────────────────────────────────────
echo ""
echo "7. DESIGNMATCH_BROWSER=obscura + headed: true -> uses Chromium with concise note:"
LOG7="$WORK/pw7.jsonl"; OBS7="$WORK/obs7.json"; OUT7="$WORK/out7.json"; ERR7="$WORK/err7.txt"
write_stub_cfg "ok" "$OBS7" "$WORK/sb7.json" "$WORK/probe7.jsonl" "$WORK/pid7"
DESIGNMATCH_BROWSER="obscura" \
  PATH="$STUB_BIN:$CLEAN_PATH" NODE_PATH="$STUB_NM" PW_LOG="$LOG7" \
  "$NODE_BIN" -e '
    const { launchBrowser } = require(process.argv[1]);
    (async () => {
      const s = await launchBrowser({ headless: false, headed: true, targetUrl: "http://127.0.0.1:3000/", sandboxExecBin: process.argv[2] });
      await s.close();
      process.stdout.write(JSON.stringify({ engine: s.engine }) + "\n");
    })().catch((e) => { console.error(e); process.exit(1); });
  ' "$BROWSER_JS" "$SB_OPT" > "$OUT7" 2> "$ERR7"
RC7=$?
if [ "$RC7" -eq 0 ] \
   && [ "$(jq -r '.engine' "$OUT7" 2>/dev/null)" = "chromium" ] \
   && [ ! -e "$OBS7" ] \
   && grep -q '"headless":false' "$LOG7" \
   && grep -qi 'headed' "$ERR7"; then
  ok "DESIGNMATCH_BROWSER=obscura + headed:true forces Chromium and prints concise note"
else
  bad "headed override failed (rc=$RC7 out=$(cat "$OUT7") err=$(cat "$ERR7"))"
fi

# ─────────────────────────────────────────────────────────────────────────────
echo ""
echo "8. obscura spawn/CDP failure, 302 redirect probe rejection, and cdpToken stderr redaction:"
LOG8A="$WORK/pw8a.jsonl"; OBS8A="$WORK/obs8a.json"; OUT8A="$WORK/out8a.json"; ERR8A="$WORK/err8a.txt"
write_stub_cfg "fail" "$OBS8A" "$WORK/sb8a.json" "$WORK/probe8a.jsonl" "$WORK/pid8a"
DESIGNMATCH_BROWSER="obscura" \
  PATH="$STUB_BIN:$CLEAN_PATH" NODE_PATH="$STUB_NM" PW_LOG="$LOG8A" \
  "$NODE_BIN" -e '
    const { launchBrowser } = require(process.argv[1]);
    (async () => {
      const s = await launchBrowser({ headless: true, targetUrl: "https://example.com", sandboxExecBin: process.argv[2] });
      await s.close();
      process.stdout.write(JSON.stringify({ engine: s.engine }) + "\n");
    })().catch((e) => { console.error(e); process.exit(1); });
  ' "$BROWSER_JS" "$SB_OPT" > "$OUT8A" 2> "$ERR8A"
RC8A=$?
TMP8A="$(jq -r '.env.TMPDIR // ""' "$OBS8A" 2>/dev/null)"

LOG8B="$WORK/pw8b.jsonl"; OBS8B="$WORK/obs8b.json"; OUT8B="$WORK/out8b.json"; ERR8B="$WORK/err8b.txt"; PID8B_FILE="$WORK/pid8b"
write_stub_cfg "hang" "$OBS8B" "$WORK/sb8b.json" "$WORK/probe8b.jsonl" "$PID8B_FILE"
DESIGNMATCH_BROWSER="obscura" \
  PATH="$STUB_BIN:$CLEAN_PATH" NODE_PATH="$STUB_NM" PW_LOG="$LOG8B" OBSCURA_START_TIMEOUT_MS="250" \
  "$NODE_BIN" -e '
    const { launchBrowser } = require(process.argv[1]);
    (async () => {
      const s = await launchBrowser({ headless: true, targetUrl: "https://example.com", sandboxExecBin: process.argv[2] });
      await s.close();
      process.stdout.write(JSON.stringify({ engine: s.engine }) + "\n");
    })().catch((e) => { console.error(e); process.exit(1); });
  ' "$BROWSER_JS" "$SB_OPT" > "$OUT8B" 2> "$ERR8B"
RC8B=$?
TMP8B="$(jq -r '.env.TMPDIR // ""' "$OBS8B" 2>/dev/null)"
PID8B="$(cat "$PID8B_FILE" 2>/dev/null || echo "")"
sleep 0.1
PID8B_ALIVE=0
if [ -n "$PID8B" ] && kill -0 "$PID8B" 2>/dev/null; then
  PID8B_ALIVE=1
  kill -9 "$PID8B" 2>/dev/null || true
fi

# 302 redirect on /json/version must be rejected (only HTTP 200 accepted)
LOG8C="$WORK/pw8c.jsonl"; OBS8C="$WORK/obs8c.json"; OUT8C="$WORK/out8c.json"; ERR8C="$WORK/err8c.txt"
write_stub_cfg "redirect302" "$OBS8C" "$WORK/sb8c.json" "$WORK/probe8c.jsonl" "$WORK/pid8c"
DESIGNMATCH_BROWSER="obscura" \
  PATH="$STUB_BIN:$CLEAN_PATH" NODE_PATH="$STUB_NM" PW_LOG="$LOG8C" OBSCURA_START_TIMEOUT_MS="250" \
  "$NODE_BIN" -e '
    const { launchBrowser } = require(process.argv[1]);
    (async () => {
      const s = await launchBrowser({ headless: true, targetUrl: "https://example.com", sandboxExecBin: process.argv[2] });
      await s.close();
      process.stdout.write(JSON.stringify({ engine: s.engine }) + "\n");
    })().catch((e) => { console.error(e); process.exit(1); });
  ' "$BROWSER_JS" "$SB_OPT" > "$OUT8C" 2> "$ERR8C"
RC8C=$?

# cdpToken echoed to child stderr must be redacted in browser.js warning
LOG8D="$WORK/pw8d.jsonl"; OBS8D="$WORK/obs8d.json"; OUT8D="$WORK/out8d.json"; ERR8D="$WORK/err8d.txt"
write_stub_cfg "leak-token" "$OBS8D" "$WORK/sb8d.json" "$WORK/probe8d.jsonl" "$WORK/pid8d"
DESIGNMATCH_BROWSER="obscura" \
  PATH="$STUB_BIN:$CLEAN_PATH" NODE_PATH="$STUB_NM" PW_LOG="$LOG8D" \
  "$NODE_BIN" -e '
    const { launchBrowser } = require(process.argv[1]);
    (async () => {
      const s = await launchBrowser({ headless: true, targetUrl: "https://example.com", sandboxExecBin: process.argv[2] });
      await s.close();
      process.stdout.write(JSON.stringify({ engine: s.engine }) + "\n");
    })().catch((e) => { console.error(e); process.exit(1); });
  ' "$BROWSER_JS" "$SB_OPT" > "$OUT8D" 2> "$ERR8D"
RC8D=$?
TOK8D="$(jq -r '.env.OBSCURA_CDP_TOKEN // ""' "$OBS8D" 2>/dev/null)"

if [ "$RC8A" -eq 0 ] && [ "$RC8B" -eq 0 ] && [ "$RC8C" -eq 0 ] && [ "$RC8D" -eq 0 ] \
   && [ "$(jq -r '.engine' "$OUT8A" 2>/dev/null)" = "chromium" ] \
   && [ "$(jq -r '.engine' "$OUT8B" 2>/dev/null)" = "chromium" ] \
   && [ "$(jq -r '.engine' "$OUT8C" 2>/dev/null)" = "chromium" ] \
   && [ "$(jq -r '.engine' "$OUT8D" 2>/dev/null)" = "chromium" ] \
   && [ -n "$TMP8A" ] && [ ! -d "$TMP8A" ] \
   && [ -n "$TMP8B" ] && [ ! -d "$TMP8B" ] \
   && [ "$PID8B_ALIVE" -eq 0 ] \
   && grep -q '"chromium.launch"' "$LOG8C" \
   && ! grep -q '"chromium.connectOverCDP"' "$LOG8C" \
   && [ -n "$TOK8D" ] && ! grep -q "$TOK8D" "$ERR8D" && grep -q '\[REDACTED\]' "$ERR8D"; then
  ok "obscura failure/timeout/302-redirect clean up child & temp dir, reject 302, redact cdpToken, fall back to Chromium"
else
  bad "failure/redirect/redaction check failed (rc=$RC8A/$RC8B/$RC8C/$RC8D alive=$PID8B_ALIVE)"
fi

# ─────────────────────────────────────────────────────────────────────────────
echo ""
echo "9. isLocalUrl edge cases + wired designmatch callers + docs/CLI CVE security notices:"
"$NODE_BIN" -e '
  const assert = require("assert");
  const { isLocalUrl, shouldAllowPrivateNetwork } = require(process.argv[1]);

  assert.strictEqual(isLocalUrl("http://127.0.0.1:3000/app"), true);
  assert.strictEqual(isLocalUrl("https://localhost:5173/"), true);
  assert.strictEqual(isLocalUrl("http://localhost./test"), true);
  assert.strictEqual(isLocalUrl("http://[::1]:8080/"), true);
  assert.strictEqual(isLocalUrl("file:///tmp/x.html"), true);

  assert.strictEqual(isLocalUrl("https://example.com"), false);
  assert.strictEqual(isLocalUrl("http://localhost.evil.com"), false);
  assert.strictEqual(isLocalUrl("http://127.0.0.1.evil.com"), false);
  assert.strictEqual(isLocalUrl("http://localhost@evil.com"), false);
  assert.strictEqual(isLocalUrl("http://0.0.0.0:3000"), false);
  assert.strictEqual(isLocalUrl("http://169.254.169.254/latest/meta-data"), false);
  assert.strictEqual(isLocalUrl("file://evil.com/share/x.html"), false);
  assert.strictEqual(isLocalUrl("javascript:alert(1)"), false);
  assert.strictEqual(isLocalUrl(""), false);
  assert.strictEqual(isLocalUrl(null), false);

  assert.strictEqual(shouldAllowPrivateNetwork({}), false);
  assert.strictEqual(shouldAllowPrivateNetwork({ urls: [] }), false);
  assert.strictEqual(shouldAllowPrivateNetwork({ targetUrl: "http://127.0.0.1:3000" }), true);
  assert.strictEqual(shouldAllowPrivateNetwork({ targetUrl: "https://example.com" }), false);
  assert.strictEqual(shouldAllowPrivateNetwork({ urls: ["http://localhost:3000", "https://example.com"] }), false);
' "$BROWSER_JS"
RC9_UNIT=$?

FIX_HTML="$WORK/app.html"
FIX_STATE="$WORK/state.json"
cat > "$FIX_HTML" <<'HTML'
<!DOCTYPE html><html><body><script>window.__APP_READY__ = true;</script></body></html>
HTML
echo '{"user":{}}' > "$FIX_STATE"

# Wired default (unset DESIGNMATCH_BROWSER) -> Chromium for render-canonical
LOG9A="$WORK/pw9a.jsonl"; OBS9A="$WORK/obs9a.json"
write_stub_cfg "ok" "$OBS9A" "$WORK/sb9a.json" "$WORK/probe9a.jsonl" "$WORK/pid9a"
env -u DESIGNMATCH_BROWSER PATH="$STUB_BIN:$CLEAN_PATH" NODE_PATH="$STUB_NM" PW_LOG="$LOG9A" \
  "$NODE_BIN" -r "$PRELOAD_SB" "$RENDER_CANON" --html "$FIX_HTML" --state "$FIX_STATE" --out "$WORK/canon_def.png" --wait 0 > "$WORK/rc9a.json" 2>"$WORK/rc9a.err"
RC9A=$?

# Wired opt-in obscura on render-canonical (local static server -> --allow-private-network)
LOG9B="$WORK/pw9b.jsonl"; OBS9B="$WORK/obs9b.json"
write_stub_cfg "ok" "$OBS9B" "$WORK/sb9b.json" "$WORK/probe9b.jsonl" "$WORK/pid9b"
DESIGNMATCH_BROWSER="obscura" PATH="$STUB_BIN:$CLEAN_PATH" NODE_PATH="$STUB_NM" PW_LOG="$LOG9B" \
  "$NODE_BIN" -r "$PRELOAD_SB" "$RENDER_CANON" --html "$FIX_HTML" --state "$FIX_STATE" --out "$WORK/canon_obs.png" --wait 0 > "$WORK/rc9b.json" 2>"$WORK/rc9b.err"
RC9B=$?

# Wired opt-in obscura on render-web-candidate with remote URL -> NO --allow-private-network
LOG9C="$WORK/pw9c.jsonl"; OBS9C="$WORK/obs9c.json"
write_stub_cfg "ok" "$OBS9C" "$WORK/sb9c.json" "$WORK/probe9c.jsonl" "$WORK/pid9c"
DESIGNMATCH_BROWSER="obscura" PATH="$STUB_BIN:$CLEAN_PATH" NODE_PATH="$STUB_NM" PW_LOG="$LOG9C" \
  "$NODE_BIN" -r "$PRELOAD_SB" "$RENDER_WEB" --url "https://example.com" --out "$WORK/web_remote.png" --wait 0 > "$WORK/rc9c.json" 2>"$WORK/rc9c.err"
RC9C=$?

# Wired opt-in obscura on fetch-canonical with remote URL -> NO --allow-private-network; headed -> Chromium
LOG9D="$WORK/pw9d.jsonl"; OBS9D="$WORK/obs9d.json"
write_stub_cfg "ok" "$OBS9D" "$WORK/sb9d.json" "$WORK/probe9d.jsonl" "$WORK/pid9d"
DESIGNMATCH_BROWSER="obscura" PATH="$STUB_BIN:$CLEAN_PATH" NODE_PATH="$STUB_NM" PW_LOG="$LOG9D" \
  "$NODE_BIN" -r "$PRELOAD_SB" "$FETCH_CANON" --url "https://example.com/App.html" --out-dir "$WORK/fetched_remote" > "$WORK/rc9d.json" 2>"$WORK/rc9d.err"
RC9D=$?

LOG9E="$WORK/pw9e.jsonl"; OBS9E="$WORK/obs9e.json"
write_stub_cfg "ok" "$OBS9E" "$WORK/sb9e.json" "$WORK/probe9e.jsonl" "$WORK/pid9e"
DESIGNMATCH_BROWSER="obscura" PATH="$STUB_BIN:$CLEAN_PATH" NODE_PATH="$STUB_NM" PW_LOG="$LOG9E" \
  "$NODE_BIN" -r "$PRELOAD_SB" "$FETCH_CANON" --url "http://127.0.0.1:9999/App.html" --out-dir "$WORK/fetched_headed" --headed > "$WORK/rc9e.json" 2>"$WORK/rc9e.err"
RC9E=$?

DOCS_OK=1
for f in \
  "$REPO/skills/designmatch/SKILL.md" \
  "$REPO/commands/designmatch.md" \
  "$REPO/agents/test-runner.md" \
  "$REPO/skills/stacks/nextjs/PACK.md" \
  "$DM"; do
  if ! grep -q 'CVE-2026-85046' "$f" || ! grep -q 'CVE-2026-87491' "$f" || ! grep -q 'DESIGNMATCH_BROWSER=obscura' "$f"; then
    echo "    missing CVE-2026-85046 / CVE-2026-87491 / DESIGNMATCH_BROWSER=obscura in $f" >&2
    DOCS_OK=0
  fi
done

if [ "$RC9_UNIT" -eq 0 ] && [ "$DOCS_OK" -eq 1 ] \
   && [ "$RC9A" -eq 0 ] && [ ! -e "$OBS9A" ] && grep -q '"chromium.launch"' "$LOG9A" \
   && [ "$RC9B" -eq 0 ] && [ "$(jq -r '.args | index("--allow-private-network") != null' "$OBS9B")" = "true" ] && grep -q '"chromium.connectOverCDP"' "$LOG9B" \
   && [ "$RC9C" -eq 0 ] && [ "$(jq -r '.args | index("--allow-private-network") != null' "$OBS9C")" = "false" ] && grep -q '"chromium.connectOverCDP"' "$LOG9C" \
   && [ "$RC9D" -eq 0 ] && [ "$(jq -r '.args | index("--allow-private-network") != null' "$OBS9D")" = "false" ] && grep -q '"chromium.connectOverCDP"' "$LOG9D" \
   && [ "$RC9E" -eq 0 ] && [ ! -e "$OBS9E" ] && grep -q '"chromium.launch"' "$LOG9E" && grep -q '"headless":false' "$LOG9E"; then
  ok "isLocalUrl, wired callers, and CVE/opt-in docs/CLI assertions all pass"
else
  bad "isLocalUrl/wired callers/docs check failed (unit=$RC9_UNIT docs=$DOCS_OK rc=$RC9A/$RC9B/$RC9C/$RC9D/$RC9E)"
fi

# ─────────────────────────────────────────────────────────────────────────────
echo ""
echo "10. isNarrowDedicatedDir rejects \$HOME, parents, trailing slashes, and symlinks to them while accepting narrow subdirs:"
FAKE_HOME10="$WORK/user-space/alice"
DEDICATED_IN_HOME="$FAKE_HOME10/opt/obscura/bin"
DEDICATED_TMP="$WORK/dedicated-obscura-bin"
LINK_TO_HOME="$WORK/link-to-home"
LINK_TO_PARENT="$WORK/link-to-parent"
mkdir -p "$DEDICATED_IN_HOME" "$DEDICATED_TMP"
ln -s "$FAKE_HOME10" "$LINK_TO_HOME"
ln -s "$(dirname "$FAKE_HOME10")" "$LINK_TO_PARENT"

HOME="$FAKE_HOME10" "$NODE_BIN" -e '
  const assert = require("assert");
  const fs = require("fs");
  const path = require("path");
  const { isNarrowDedicatedDir, buildSeatbeltProfile } = require(process.argv[1]);

  const fakeHome = process.argv[2];
  const fakeParent = path.dirname(fakeHome);
  const dedicatedInHome = process.argv[3];
  const dedicatedTmp = process.argv[4];
  const linkToHome = process.argv[5];
  const linkToParent = process.argv[6];

  assert.strictEqual(typeof isNarrowDedicatedDir, "function", "isNarrowDedicatedDir must be exported");
  assert.strictEqual(isNarrowDedicatedDir(fakeHome), false, "$HOME must be rejected");
  assert.strictEqual(isNarrowDedicatedDir(fakeHome + "/"), false, "$HOME/ with trailing slash must be rejected");
  assert.strictEqual(isNarrowDedicatedDir(fakeParent), false, "parent of $HOME must be rejected");
  assert.strictEqual(isNarrowDedicatedDir(fakeParent + "/"), false, "parent of $HOME/ must be rejected");
  assert.strictEqual(isNarrowDedicatedDir("/"), false, "filesystem root must be rejected");
  assert.strictEqual(isNarrowDedicatedDir("/Users"), false, "/Users must be rejected");
  assert.strictEqual(isNarrowDedicatedDir("/home"), false, "/home must be rejected");
  assert.strictEqual(isNarrowDedicatedDir(linkToHome), false, "symlink to $HOME must be rejected");
  assert.strictEqual(isNarrowDedicatedDir(linkToParent), false, "symlink to parent of $HOME must be rejected");

  assert.strictEqual(isNarrowDedicatedDir(dedicatedInHome), true, "narrow dedicated subdir under $HOME must pass");
  assert.strictEqual(isNarrowDedicatedDir(dedicatedTmp), true, "narrow dedicated temp dir must pass");

  const homeBinProfile = buildSeatbeltProfile({
    obscuraPath: path.join(fakeHome, "obscura"),
    obscuraRealPath: path.join(fakeHome, "obscura"),
    privateTmpDir: dedicatedTmp,
    privateTmpRealPath: fs.realpathSync(dedicatedTmp),
  });
  assert(!homeBinProfile.includes(`(subpath "${fakeHome}")`), "Seatbelt profile must NOT grant (subpath $HOME)");
  assert(!homeBinProfile.includes(`(subpath "${fs.realpathSync(fakeHome)}")`), "Seatbelt profile must NOT grant realpath (subpath $HOME)");

  const dedicatedProfile = buildSeatbeltProfile({
    obscuraPath: path.join(dedicatedInHome, "obscura"),
    obscuraRealPath: path.join(fs.realpathSync(dedicatedInHome), "obscura"),
    privateTmpDir: dedicatedTmp,
    privateTmpRealPath: fs.realpathSync(dedicatedTmp),
  });
  assert(dedicatedProfile.includes(`(subpath "${fs.realpathSync(dedicatedInHome)}")`), "Seatbelt profile must keep narrow dedicated dir subpath");
' "$BROWSER_JS" "$FAKE_HOME10" "$DEDICATED_IN_HOME" "$DEDICATED_TMP" "$LINK_TO_HOME" "$LINK_TO_PARENT"
RC10_MAIN=$?

HOME="" "$NODE_BIN" -e '
  const assert = require("assert");
  const os = require("os");
  const { isNarrowDedicatedDir } = require(process.argv[1]);
  assert.strictEqual(isNarrowDedicatedDir(""), false);
  assert.strictEqual(isNarrowDedicatedDir(null), false);
  assert.strictEqual(isNarrowDedicatedDir("/"), false);
  const osHome = os.homedir();
  if (osHome) {
    assert.strictEqual(isNarrowDedicatedDir(osHome), false, "os.homedir() must be rejected even when env.HOME is empty");
  }
  assert.strictEqual(isNarrowDedicatedDir(process.argv[2]), true, "dedicated dir must still pass when env.HOME is empty");
' "$BROWSER_JS" "$DEDICATED_TMP"
RC10_EMPTY=$?

if [ "$RC10_MAIN" -eq 0 ] && [ "$RC10_EMPTY" -eq 0 ]; then
  ok "isNarrowDedicatedDir rejects \$HOME, parents, trailing slashes, and symlinks while keeping narrow subdirs"
else
  bad "isNarrowDedicatedDir check failed (main=$RC10_MAIN empty=$RC10_EMPTY)"
fi

echo ""
echo "prefer-obscura.test.sh: $PASS passed, $FAIL failed."
[ "$FAIL" -eq 0 ] || exit 1
