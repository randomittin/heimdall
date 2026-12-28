#!/usr/bin/env bash
#
# prefer-obscura.test.sh — acceptance tests for preferring `obscura` over
# bundled Chrome/Chromium in designmatch and browser automation guidance.
#
# Hermetic: uses mktemp -d, a stub `obscura` binary on PATH, and a stub
# `playwright` module on NODE_PATH. No live network, no real Chrome/obscura.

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

command -v node >/dev/null 2>&1 || { echo "FATAL: node required" >&2; exit 2; }
command -v jq >/dev/null 2>&1 || { echo "FATAL: jq required" >&2; exit 2; }

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# Stub playwright module on NODE_PATH that logs calls to $PW_LOG and returns a
# minimal browser/context/page surface sufficient for browser.js and the
# designmatch scripts.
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
              // Minimal valid 1x1 PNG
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
    async connectOverCDP(endpoint) {
      logCall({ op: 'chromium.connectOverCDP', endpoint });
      return makeBrowser('cdp');
    },
  },
};
JS

# Stub obscura binary (Node script) that handles:
#   obscura serve --port <P> --allow-private-network
# Modes via STUB_OBSCURA_MODE:
#   ok       (default) — listens on 127.0.0.1:<P>, serves /json/version, records args & pid
#   fail     — prints error to stderr and exits 1 immediately
#   hang     — sleeps without binding port (triggers startup timeout)
STUB_BIN="$WORK/bin"
mkdir -p "$STUB_BIN"
cat > "$STUB_BIN/obscura" <<'JS'
#!/usr/bin/env node
'use strict';
const fs = require('fs');
const http = require('http');

const args = process.argv.slice(2);
if (process.env.OBSCURA_ARGS_LOG) {
  fs.writeFileSync(process.env.OBSCURA_ARGS_LOG, JSON.stringify({ pid: process.pid, args }));
}
if (process.env.OBSCURA_PID_FILE) {
  fs.writeFileSync(process.env.OBSCURA_PID_FILE, String(process.pid));
}

const mode = process.env.STUB_OBSCURA_MODE || 'ok';
if (mode === 'fail') {
  process.stderr.write('stub obscura: simulated bind failure\n');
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
  const srv = http.createServer((req, res) => {
    if (req.url === '/json/version') {
      res.writeHead(200, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify({ Browser: 'obscura-stub', webSocketDebuggerUrl: `ws://127.0.0.1:${port}/devtools/browser/stub` }));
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
JS
chmod +x "$STUB_BIN/obscura"

# Clean PATH with node + core POSIX utils, WITHOUT obscura
CLEAN_PATH="$(dirname "$(command -v node)"):/usr/bin:/bin"

echo "prefer-obscura.test.sh — obscura preference & Chromium fallback"
echo ""

# ─────────────────────────────────────────────────────────────────────────────
echo "1. obscura on PATH + headless -> engine 'obscura', CDP connect, clean close:"
LOG1="$WORK/pw1.jsonl"
ARGS1="$WORK/obs1.args.json"
PID1_FILE="$WORK/obs1.pid"
OUT1_FILE="$WORK/out1.json"
ERR1_FILE="$WORK/err1.txt"
PATH="$STUB_BIN:$CLEAN_PATH" NODE_PATH="$STUB_NM" PW_LOG="$LOG1" OBSCURA_ARGS_LOG="$ARGS1" OBSCURA_PID_FILE="$PID1_FILE" \
  node -e '
    const { launchBrowser } = require(process.argv[1]);
    (async () => {
      const s = await launchBrowser({ headless: true });
      const eng = s.engine;
      await s.close();
      process.stdout.write(JSON.stringify({ engine: eng }) + "\n");
    })().catch((e) => { console.error(e); process.exit(1); });
  ' "$BROWSER_JS" > "$OUT1_FILE" 2> "$ERR1_FILE"
RC1=$?
if [ "$RC1" -eq 0 ] \
   && [ "$(jq -r '.engine' "$OUT1_FILE" 2>/dev/null)" = "obscura" ] \
   && grep -q '"--allow-private-network"' "$ARGS1" 2>/dev/null \
   && grep -q '"--port"' "$ARGS1" 2>/dev/null \
   && grep -q '"serve"' "$ARGS1" 2>/dev/null \
   && grep -q '"chromium.connectOverCDP"' "$LOG1" 2>/dev/null \
   && ! grep -q '"chromium.launch"' "$LOG1" 2>/dev/null; then
  PID1="$(cat "$PID1_FILE")"
  sleep 0.1
  if ! kill -0 "$PID1" 2>/dev/null; then
    ok "obscura selected, --allow-private-network + --port passed, connectOverCDP called, child PID $PID1 reaped on close()"
  else
    kill -9 "$PID1" 2>/dev/null || true
    bad "obscura child PID $PID1 survived close()"
  fi
else
  bad "obscura headless flow failed (rc=$RC1 out=$(cat "$OUT1_FILE" 2>/dev/null) err=$(cat "$ERR1_FILE" 2>/dev/null))"
fi

# ─────────────────────────────────────────────────────────────────────────────
echo ""
echo "2. obscura absent -> prints brew install obscura hint to stderr & falls back to chromium.launch:"
LOG2="$WORK/pw2.jsonl"
OUT2_FILE="$WORK/out2.json"
ERR2_FILE="$WORK/err2.txt"
PATH="$CLEAN_PATH" NODE_PATH="$STUB_NM" PW_LOG="$LOG2" OBSCURA_BIN="" \
  node -e '
    const { launchBrowser } = require(process.argv[1]);
    (async () => {
      const s = await launchBrowser({ headless: true });
      const eng = s.engine;
      await s.close();
      process.stdout.write(JSON.stringify({ engine: eng }) + "\n");
    })().catch((e) => { console.error(e); process.exit(1); });
  ' "$BROWSER_JS" > "$OUT2_FILE" 2> "$ERR2_FILE"
RC2=$?
if [ "$RC2" -eq 0 ] \
   && [ "$(jq -r '.engine' "$OUT2_FILE" 2>/dev/null)" = "chromium" ] \
   && grep -q 'brew install obscura' "$ERR2_FILE" 2>/dev/null \
   && grep -q '"chromium.launch"' "$LOG2" 2>/dev/null \
   && ! grep -q '"chromium.connectOverCDP"' "$LOG2" 2>/dev/null; then
  ok "absent obscura -> printed 'brew install obscura' hint on stderr + fell back to chromium.launch"
else
  bad "absent fallback failed (rc=$RC2 out=$(cat "$OUT2_FILE" 2>/dev/null) err=$(cat "$ERR2_FILE" 2>/dev/null))"
fi

# ─────────────────────────────────────────────────────────────────────────────
echo ""
echo "3. headed: true OR DESIGNMATCH_BROWSER=chromium -> uses chromium.launch even with obscura on PATH:"
LOG3A="$WORK/pw3a.jsonl"
OUT3A="$WORK/out3a.json"
PATH="$STUB_BIN:$CLEAN_PATH" NODE_PATH="$STUB_NM" PW_LOG="$LOG3A" \
  node -e '
    const { launchBrowser } = require(process.argv[1]);
    (async () => {
      const s = await launchBrowser({ headless: false, headed: true });
      const eng = s.engine;
      await s.close();
      process.stdout.write(JSON.stringify({ engine: eng }) + "\n");
    })().catch((e) => { console.error(e); process.exit(1); });
  ' "$BROWSER_JS" > "$OUT3A" 2>"$WORK/err3a.txt"
RC3A=$?

LOG3B="$WORK/pw3b.jsonl"
OUT3B="$WORK/out3b.json"
PATH="$STUB_BIN:$CLEAN_PATH" NODE_PATH="$STUB_NM" PW_LOG="$LOG3B" DESIGNMATCH_BROWSER="chromium" \
  node -e '
    const { launchBrowser } = require(process.argv[1]);
    (async () => {
      const s = await launchBrowser({ headless: true });
      const eng = s.engine;
      await s.close();
      process.stdout.write(JSON.stringify({ engine: eng }) + "\n");
    })().catch((e) => { console.error(e); process.exit(1); });
  ' "$BROWSER_JS" > "$OUT3B" 2>"$WORK/err3b.txt"
RC3B=$?

if [ "$RC3A" -eq 0 ] && [ "$RC3B" -eq 0 ] \
   && [ "$(jq -r '.engine' "$OUT3A" 2>/dev/null)" = "chromium" ] \
   && [ "$(jq -r '.engine' "$OUT3B" 2>/dev/null)" = "chromium" ] \
   && grep -q '"headless":false' "$LOG3A" 2>/dev/null \
   && grep -q '"chromium.launch"' "$LOG3B" 2>/dev/null \
   && ! grep -q '"chromium.connectOverCDP"' "$LOG3A" 2>/dev/null \
   && ! grep -q '"chromium.connectOverCDP"' "$LOG3B" 2>/dev/null; then
  ok "headed:true and DESIGNMATCH_BROWSER=chromium both bypass obscura and use chromium.launch"
else
  bad "override check failed (rc3a=$RC3A rc3b=$RC3B out3a=$(cat "$OUT3A") out3b=$(cat "$OUT3B"))"
fi

# ─────────────────────────────────────────────────────────────────────────────
echo ""
echo "4. obscura exits/fails to bind -> cleans up child, warns on stderr, falls back to chromium.launch:"
LOG4A="$WORK/pw4a.jsonl"
OUT4A="$WORK/out4a.json"
ERR4A="$WORK/err4a.txt"
PATH="$STUB_BIN:$CLEAN_PATH" NODE_PATH="$STUB_NM" PW_LOG="$LOG4A" STUB_OBSCURA_MODE="fail" \
  node -e '
    const { launchBrowser } = require(process.argv[1]);
    (async () => {
      const s = await launchBrowser({ headless: true });
      const eng = s.engine;
      await s.close();
      process.stdout.write(JSON.stringify({ engine: eng }) + "\n");
    })().catch((e) => { console.error(e); process.exit(1); });
  ' "$BROWSER_JS" > "$OUT4A" 2> "$ERR4A"
RC4A=$?

LOG4B="$WORK/pw4b.jsonl"
OUT4B="$WORK/out4b.json"
ERR4B="$WORK/err4b.txt"
PID4B_FILE="$WORK/obs4b.pid"
PATH="$STUB_BIN:$CLEAN_PATH" NODE_PATH="$STUB_NM" PW_LOG="$LOG4B" STUB_OBSCURA_MODE="hang" OBSCURA_PID_FILE="$PID4B_FILE" OBSCURA_START_TIMEOUT_MS="250" \
  node -e '
    const { launchBrowser } = require(process.argv[1]);
    (async () => {
      const s = await launchBrowser({ headless: true });
      const eng = s.engine;
      await s.close();
      process.stdout.write(JSON.stringify({ engine: eng }) + "\n");
    })().catch((e) => { console.error(e); process.exit(1); });
  ' "$BROWSER_JS" > "$OUT4B" 2> "$ERR4B"
RC4B=$?

PID4B="$(cat "$PID4B_FILE" 2>/dev/null || echo "")"
sleep 0.1
PID4B_ALIVE=0
if [ -n "$PID4B" ] && kill -0 "$PID4B" 2>/dev/null; then
  PID4B_ALIVE=1
  kill -9 "$PID4B" 2>/dev/null || true
fi

if [ "$RC4A" -eq 0 ] && [ "$RC4B" -eq 0 ] \
   && [ "$(jq -r '.engine' "$OUT4A" 2>/dev/null)" = "chromium" ] \
   && [ "$(jq -r '.engine' "$OUT4B" 2>/dev/null)" = "chromium" ] \
   && grep -qi 'obscura' "$ERR4A" && grep -qi 'chromium' "$ERR4A" \
   && grep -qi 'obscura' "$ERR4B" && grep -qi 'chromium' "$ERR4B" \
   && grep -q '"chromium.launch"' "$LOG4A" \
   && grep -q '"chromium.launch"' "$LOG4B" \
   && [ "$PID4B_ALIVE" -eq 0 ]; then
  ok "obscura exit + startup timeout both clean up child, warn on stderr, and fall back to chromium.launch"
else
  bad "failure-fallback check failed (rc4a=$RC4A rc4b=$RC4B alive=$PID4B_ALIVE err4a=$(cat "$ERR4A") err4b=$(cat "$ERR4B"))"
fi

# ─────────────────────────────────────────────────────────────────────────────
echo ""
echo "5. wired designmatch scripts (render-canonical, render-web-candidate, fetch-canonical) use browser.js:"
FIX_HTML="$WORK/app.html"
FIX_STATE="$WORK/state.json"
cat > "$FIX_HTML" <<'HTML'
<!DOCTYPE html><html><body><script>window.__APP_READY__ = true;</script></body></html>
HTML
echo '{"user":{}}' > "$FIX_STATE"

LOG5A="$WORK/pw5a.jsonl"
PATH="$STUB_BIN:$CLEAN_PATH" NODE_PATH="$STUB_NM" PW_LOG="$LOG5A" \
  node "$RENDER_CANON" --html "$FIX_HTML" --state "$FIX_STATE" --out "$WORK/canon.png" --wait 0 > "$WORK/rc5a.json" 2>"$WORK/rc5a.err"
RC5A=$?

LOG5B="$WORK/pw5b.jsonl"
PATH="$STUB_BIN:$CLEAN_PATH" NODE_PATH="$STUB_NM" PW_LOG="$LOG5B" \
  node "$RENDER_WEB" --html "$FIX_HTML" --out "$WORK/web.png" --wait 0 > "$WORK/rc5b.json" 2>"$WORK/rc5b.err"
RC5B=$?

LOG5C="$WORK/pw5c.jsonl"
PATH="$STUB_BIN:$CLEAN_PATH" NODE_PATH="$STUB_NM" PW_LOG="$LOG5C" \
  node "$FETCH_CANON" --url "http://127.0.0.1:9999/App.html" --out-dir "$WORK/fetched_headless" > "$WORK/rc5c.json" 2>"$WORK/rc5c.err"
RC5C=$?

LOG5D="$WORK/pw5d.jsonl"
PATH="$STUB_BIN:$CLEAN_PATH" NODE_PATH="$STUB_NM" PW_LOG="$LOG5D" \
  node "$FETCH_CANON" --url "http://127.0.0.1:9999/App.html" --out-dir "$WORK/fetched_headed" --headed > "$WORK/rc5d.json" 2>"$WORK/rc5d.err"
RC5D=$?

if [ "$RC5A" -eq 0 ] && [ -s "$WORK/canon.png" ] && grep -q '"chromium.connectOverCDP"' "$LOG5A" \
   && [ "$RC5B" -eq 0 ] && [ -s "$WORK/web.png" ] && grep -q '"chromium.connectOverCDP"' "$LOG5B" \
   && [ "$RC5C" -eq 0 ] && grep -q '"chromium.connectOverCDP"' "$LOG5C" \
   && [ "$RC5D" -eq 0 ] && grep -q '"chromium.launch"' "$LOG5D" && grep -q '"headless":false' "$LOG5D"; then
  ok "render-canonical + render-web-candidate + fetch-canonical use obscura CDP headless; --headed forces Chromium"
else
  bad "wired scripts failed (rc5a=$RC5A rc5b=$RC5B rc5c=$RC5C rc5d=$RC5D)"
fi

# ─────────────────────────────────────────────────────────────────────────────
echo ""
echo "6. docs & CLI sanity (SKILL.md, PACK.md, agents/test-runner.md, commands/designmatch.md, bin/designmatch):"
DOCS_OK=1
for f in \
  "$REPO/skills/designmatch/SKILL.md" \
  "$REPO/skills/stacks/nextjs/PACK.md" \
  "$REPO/agents/test-runner.md" \
  "$REPO/commands/designmatch.md" \
  "$DM"; do
  if ! grep -q 'obscura' "$f" || ! grep -q 'brew install obscura' "$f"; then
    echo "    missing obscura or 'brew install obscura' in $f" >&2
    DOCS_OK=0
  fi
done
if [ "$DOCS_OK" -eq 1 ]; then
  ok "SKILL.md, PACK.md, agents/test-runner.md, commands/designmatch.md, bin/designmatch mention obscura + brew install obscura"
else
  bad "one or more doc/CLI files missing obscura guidance"
fi

echo ""
echo "prefer-obscura.test.sh: $PASS passed, $FAIL failed."
[ "$FAIL" -eq 0 ] || exit 1
