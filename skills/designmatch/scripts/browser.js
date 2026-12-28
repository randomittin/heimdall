'use strict';

/*
 * browser.js — Playwright browser launcher that prefers `obscura` over bundled
 * Chrome/Chromium for headless automation, with clean fallback to Chromium.
 *
 * Selection order:
 *   1. If `headed` (headless === false) OR `DESIGNMATCH_BROWSER=chromium`:
 *      launch Playwright `chromium.launch(...)` directly.
 *   2. Look up `obscura` via `OBSCURA_BIN` or `PATH`.
 *      - Absent: print one concise `brew install obscura` hint to stderr and
 *        fall back to `chromium.launch(...)`.
 *      - Present: spawn `obscura serve --port <ephemeral> --allow-private-network`,
 *        wait for its CDP `/json/version` endpoint, and connect via
 *        `chromium.connectOverCDP(...)`. `close()` closes the Playwright browser
 *        and terminates the spawned `obscura` child process.
 *      - On spawn/CDP failure: terminate child cleanly, warn on stderr with the
 *        exact reason, and fall back to `chromium.launch(...)`.
 */

const fs = require('fs');
const http = require('http');
const net = require('net');
const path = require('path');
const { spawn } = require('child_process');

const INSTALL_HINT = 'hint: install obscura for faster headless automation: brew install obscura\n';
const DEFAULT_STARTUP_TIMEOUT_MS = 10000;
const STDERR_CAP_BYTES = 4096;

let hintedAbsence = false;

function requirePlaywright(override) {
  if (override && override.chromium) return override;
  try {
    return require('playwright');
  } catch (e) {
    const err = new Error('playwright not installed. Run: npm i playwright');
    err.cause = e;
    throw err;
  }
}

function isExecutableFile(filePath) {
  if (!filePath) return false;
  try {
    const st = fs.statSync(filePath);
    if (!st.isFile()) return false;
    fs.accessSync(filePath, fs.constants.X_OK);
    return true;
  } catch (_) {
    return false;
  }
}

function findOnPath(binName, pathEnv) {
  const dirs = String(pathEnv || '').split(path.delimiter).filter(Boolean);
  for (const dir of dirs) {
    const candidate = path.join(dir, binName);
    if (isExecutableFile(candidate)) return candidate;
  }
  return null;
}

function findObscura(env = process.env) {
  const override = env.OBSCURA_BIN;
  if (override !== undefined) {
    const trimmed = String(override).trim();
    if (!trimmed) return null;
    if (trimmed.includes(path.sep) || trimmed.includes('/')) {
      return isExecutableFile(trimmed) ? trimmed : null;
    }
    return findOnPath(trimmed, env.PATH);
  }
  return findOnPath('obscura', env.PATH);
}

function isChromiumForced(opts = {}, env = process.env) {
  if (opts.headed || opts.headless === false) return true;
  return String(env.DESIGNMATCH_BROWSER || '').trim().toLowerCase() === 'chromium';
}

function findFreePort() {
  return new Promise((resolve, reject) => {
    const srv = net.createServer();
    srv.unref();
    srv.on('error', reject);
    srv.listen(0, '127.0.0.1', () => {
      const addr = srv.address();
      const port = addr && typeof addr === 'object' ? addr.port : 0;
      srv.close(() => resolve(port));
    });
  });
}

function appendCapped(chunks, chunk, state) {
  if (state.total >= STDERR_CAP_BYTES) return;
  const buf = Buffer.isBuffer(chunk) ? chunk : Buffer.from(String(chunk));
  const remaining = STDERR_CAP_BYTES - state.total;
  const slice = buf.length > remaining ? buf.subarray(0, remaining) : buf;
  chunks.push(slice);
  state.total += slice.length;
}

function formatCapturedOutput(chunks) {
  const text = Buffer.concat(chunks).toString('utf8').trim();
  if (!text) return '';
  const singleLine = text.replace(/\s+/g, ' ');
  return ` (${singleLine})`;
}

function stopChildProcess(child) {
  if (!child || child.exitCode !== null || child.signalCode !== null) {
    return Promise.resolve();
  }
  return new Promise((resolve) => {
    let settled = false;
    let killTimer = null;

    const finish = () => {
      if (settled) return;
      settled = true;
      if (killTimer) clearTimeout(killTimer);
      child.removeListener('exit', finish);
      child.removeListener('error', finish);
      resolve();
    };

    child.once('exit', finish);
    child.once('error', finish);

    try {
      child.kill('SIGTERM');
    } catch (_) {
      finish();
      return;
    }

    killTimer = setTimeout(() => {
      if (child.exitCode === null && child.signalCode === null) {
        try {
          child.kill('SIGKILL');
        } catch (_) {
          finish();
          return;
        }
      }
      setTimeout(finish, 150).unref();
    }, 800);
    killTimer.unref();
  });
}

function probeHttpEndpoint(port) {
  return new Promise((resolve) => {
    const req = http.get(
      { host: '127.0.0.1', port, path: '/json/version', timeout: 500 },
      (res) => {
        res.resume();
        resolve(res.statusCode >= 200 && res.statusCode < 500);
      }
    );
    req.on('timeout', () => {
      req.destroy();
      resolve(false);
    });
    req.on('error', () => resolve(false));
  });
}

function waitForCdpReady(port, child, stderrChunks, timeoutMs, initialSpawnErr) {
  if (initialSpawnErr) {
    return Promise.reject(initialSpawnErr);
  }
  if (child.exitCode !== null || child.signalCode !== null) {
    return Promise.reject(
      new Error(
        `obscura exited early (code=${child.exitCode}, signal=${child.signalCode})${formatCapturedOutput(stderrChunks)}`
      )
    );
  }

  return new Promise((resolve, reject) => {
    let settled = false;
    let pollTimer = null;
    let deadlineTimer = null;

    const cleanup = () => {
      if (pollTimer) clearTimeout(pollTimer);
      if (deadlineTimer) clearTimeout(deadlineTimer);
      child.removeListener('exit', onExit);
      child.removeListener('error', onError);
    };

    const succeed = () => {
      if (settled) return;
      settled = true;
      cleanup();
      resolve();
    };

    const failWith = (err) => {
      if (settled) return;
      settled = true;
      cleanup();
      reject(err);
    };

    const onExit = (code, signal) => {
      failWith(
        new Error(
          `obscura exited before CDP ready (code=${code}, signal=${signal})${formatCapturedOutput(stderrChunks)}`
        )
      );
    };

    const onError = (err) => {
      failWith(new Error(`failed to spawn obscura: ${err.message}`));
    };

    child.once('exit', onExit);
    child.once('error', onError);

    deadlineTimer = setTimeout(() => {
      failWith(
        new Error(
          `obscura CDP endpoint timed out after ${timeoutMs}ms${formatCapturedOutput(stderrChunks)}`
        )
      );
    }, timeoutMs);
    deadlineTimer.unref();

    const tick = async () => {
      if (settled) return;
      const ready = await probeHttpEndpoint(port);
      if (settled) return;
      if (ready) {
        succeed();
        return;
      }
      pollTimer = setTimeout(tick, 40);
      pollTimer.unref();
    };

    tick();
  });
}

async function launchChromiumFallback(chromium, launchOpts) {
  const browser = await chromium.launch(launchOpts);
  let closed = false;
  const close = async () => {
    if (closed) return;
    closed = true;
    await browser.close();
  };
  return { browser, engine: 'chromium', close };
}

async function launchBrowser(opts = {}) {
  const env = opts.env || process.env;
  const stderr = opts.stderr || process.stderr;
  const pw = opts.chromium ? { chromium: opts.chromium } : requirePlaywright(opts.playwright);
  const chromium = pw.chromium;

  const headed = Boolean(opts.headed || opts.headless === false);
  const forcedChromium = isChromiumForced(opts, env);
  const launchOpts = Object.assign({ headless: !headed }, opts.launchOptions || {});

  const obscuraPath = findObscura(env);
  if (!obscuraPath && !hintedAbsence) {
    hintedAbsence = true;
    stderr.write(INSTALL_HINT);
  }

  if (headed || forcedChromium || !obscuraPath) {
    return launchChromiumFallback(chromium, launchOpts);
  }

  const timeoutMs =
    Number(opts.startupTimeoutMs || env.OBSCURA_START_TIMEOUT_MS) || DEFAULT_STARTUP_TIMEOUT_MS;

  let child = null;
  let exitHandler = null;
  try {
    const port = await findFreePort();
    const spawnArgs = ['serve', '--port', String(port), '--allow-private-network'];
    const stderrChunks = [];
    const capState = { total: 0 };

    let spawnErr = null;
    child = spawn(obscuraPath, spawnArgs, { stdio: ['ignore', 'pipe', 'pipe'] });
    child.on('error', (err) => {
      spawnErr = err;
    });
    if (child.stdout) {
      child.stdout.on('data', (chunk) => appendCapped(stderrChunks, chunk, capState));
    }
    if (child.stderr) {
      child.stderr.on('data', (chunk) => appendCapped(stderrChunks, chunk, capState));
    }

    exitHandler = () => {
      try {
        if (child && child.exitCode === null && child.signalCode === null) {
          child.kill('SIGKILL');
        }
      } catch (_) {
        return;
      }
    };
    process.once('exit', exitHandler);

    await waitForCdpReady(port, child, stderrChunks, timeoutMs, spawnErr);
    const browser = await chromium.connectOverCDP(`http://127.0.0.1:${port}`);

    let closed = false;
    const close = async () => {
      if (closed) return;
      closed = true;
      if (exitHandler) {
        process.off('exit', exitHandler);
        exitHandler = null;
      }
      try {
        await browser.close();
      } finally {
        await stopChildProcess(child);
      }
    };

    return { browser, engine: 'obscura', close };
  } catch (err) {
    if (exitHandler) {
      process.off('exit', exitHandler);
      exitHandler = null;
    }
    await stopChildProcess(child);
    const reason = err && err.message ? err.message : String(err);
    stderr.write(`warn: obscura failed (${reason}); falling back to chromium\n`);
    return launchChromiumFallback(chromium, launchOpts);
  }
}

module.exports = {
  launchBrowser,
  requirePlaywright,
  findObscura,
  findFreePort,
  isChromiumForced,
  INSTALL_HINT,
};
