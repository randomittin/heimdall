'use strict';

/*
 * browser.js — Playwright browser launcher.
 *
 * Defaults to Playwright's bundled Chromium. Obscura is opt-in ONLY via
 * `DESIGNMATCH_BROWSER=obscura` in headless mode, and runs hardened:
 *   - `--v8-flags=--jitless` before `serve`
 *   - random 256-bit `OBSCURA_CDP_TOKEN` passed via minimal child env only
 *     (never argv/logs) and sent as `Authorization: Bearer <token>` on both
 *     the CDP readiness probe (strict HTTP 200) and `chromium.connectOverCDP(...)`
 *   - dedicated private `HOME` / `TMPDIR` temp dir cleaned up on close/failure
 *   - `--allow-private-network` ONLY when target URLs are explicitly provided
 *     and every one is local (`localhost`, `127.0.0.1`, `[::1]`/`::1`, `file:`)
 *   - on macOS (`darwin`), wrapped in pinned `/usr/bin/sandbox-exec` with a
 *     default-deny Seatbelt profile; refuses to launch unsandboxed Obscura if missing
 *
 * Falls back cleanly to Chromium when `--headed` / `headless: false`, when
 * `DESIGNMATCH_BROWSER !== 'obscura'`, when `obscura` or `sandbox-exec`
 * (macOS) is unavailable, or when Obscura spawn/CDP fails.
 */

const crypto = require('crypto');
const fs = require('fs');
const http = require('http');
const net = require('net');
const os = require('os');
const path = require('path');
const { spawn } = require('child_process');

const DEFAULT_STARTUP_TIMEOUT_MS = 10000;
const STDERR_CAP_BYTES = 4096;
const MINIMAL_CHILD_PATH = '/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin';
const PINNED_SANDBOX_EXEC = '/usr/bin/sandbox-exec';
const BROAD_BIN_DIRS = new Set([
  '/',
  '/bin',
  '/sbin',
  '/usr',
  '/usr/bin',
  '/usr/sbin',
  '/usr/local',
  '/usr/local/bin',
  '/opt',
  '/opt/homebrew',
  '/opt/homebrew/bin',
  '/home',
  '/Users',
  '/tmp',
  '/private',
  '/private/tmp',
  '/var',
  '/var/tmp',
  '/private/var',
  '/private/var/tmp',
]);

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

// Pin /usr/bin/sandbox-exec; never honor env overrides for the sandbox binary.
// Only an explicit JS `opts.sandboxExecBin` argument may override for unit tests.
function findSandboxExec(opts = {}) {
  let candidate = null;
  if (opts && opts.sandboxExecBin !== undefined) {
    const trimmed = String(opts.sandboxExecBin || '').trim();
    candidate = trimmed && isExecutableFile(trimmed) ? trimmed : null;
  } else {
    candidate = isExecutableFile(PINNED_SANDBOX_EXEC) ? PINNED_SANDBOX_EXEC : null;
  }
  if (!candidate) return null;
  try {
    return fs.realpathSync(candidate);
  } catch (_) {
    return candidate;
  }
}

function isObscuraRequested(env = process.env) {
  return String(env.DESIGNMATCH_BROWSER || '').trim().toLowerCase() === 'obscura';
}

function isChromiumForced(opts = {}, env = process.env) {
  if (opts.headed || opts.headless === false) return true;
  return !isObscuraRequested(env);
}

function isLocalUrl(rawUrl) {
  if (typeof rawUrl !== 'string') return false;
  const trimmed = rawUrl.trim();
  if (!trimmed) return false;
  let parsed;
  try {
    parsed = new URL(trimmed);
  } catch (_) {
    return false;
  }

  if (parsed.protocol === 'file:') {
    const fileHost = parsed.hostname.toLowerCase();
    return fileHost === '' || fileHost === 'localhost';
  }

  if (parsed.protocol !== 'http:' && parsed.protocol !== 'https:') {
    return false;
  }

  const host = parsed.hostname.toLowerCase().replace(/\.$/, '');
  return host === 'localhost' || host === '127.0.0.1' || host === '[::1]' || host === '::1';
}

function collectTargetUrls(opts = {}) {
  const list = [];
  if (opts.targetUrl !== undefined && opts.targetUrl !== null) {
    list.push(opts.targetUrl);
  }
  if (opts.url !== undefined && opts.url !== null) {
    list.push(opts.url);
  }
  if (Array.isArray(opts.urls)) {
    for (const u of opts.urls) list.push(u);
  }
  return list;
}

function shouldAllowPrivateNetwork(opts = {}) {
  const urls = collectTargetUrls(opts);
  if (urls.length === 0) return false;
  return urls.every((u) => isLocalUrl(u));
}

function buildMinimalObscuraEnv(cdpToken, privateTmpDir) {
  return {
    OBSCURA_CDP_TOKEN: cdpToken,
    PATH: MINIMAL_CHILD_PATH,
    HOME: privateTmpDir,
    TMPDIR: privateTmpDir,
    LANG: 'C.UTF-8',
  };
}

function sbEscape(value) {
  return String(value).replace(/\\/g, '\\\\').replace(/"/g, '\\"');
}

function safeRealpath(targetPath) {
  try {
    return fs.realpathSync(targetPath);
  } catch (_) {
    return path.resolve(targetPath);
  }
}

function getBlockedHomeDirs(env = process.env) {
  const blocked = new Set();
  const candidates = [];
  if (env && typeof env.HOME === 'string' && env.HOME.trim()) {
    candidates.push(env.HOME.trim());
  }
  try {
    const osHome = os.homedir();
    if (typeof osHome === 'string' && osHome.trim()) {
      candidates.push(osHome.trim());
    }
  } catch (_) {
    // Ignore os.homedir() failures when no passwd entry exists.
  }

  for (const candidate of candidates) {
    if (!path.isAbsolute(candidate)) continue;
    const roots = new Set([path.resolve(candidate), safeRealpath(candidate)]);
    for (const start of roots) {
      let cur = start;
      while (cur) {
        blocked.add(cur);
        const parent = path.dirname(cur);
        if (parent === cur) break;
        cur = parent;
      }
    }
  }
  return blocked;
}

function isNarrowDedicatedDir(dirPath, env = process.env) {
  if (typeof dirPath !== 'string' || !dirPath.trim()) return false;
  const resolved = path.resolve(dirPath);
  const real = safeRealpath(resolved);
  const blockedHomes = getBlockedHomeDirs(env);

  for (const candidate of [resolved, real]) {
    if (BROAD_BIN_DIRS.has(candidate)) return false;
    if (candidate === '/System' || candidate.startsWith('/System/')) return false;
    if (blockedHomes.has(candidate)) return false;
  }
  return true;
}

function buildSeatbeltProfile({
  obscuraPath,
  obscuraRealPath,
  privateTmpDir,
  privateTmpRealPath,
  allowPrivateNetwork = false,
}) {
  const resolvedObs = obscuraRealPath || obscuraPath;
  const rawObsDir = path.dirname(resolvedObs);
  const obsPath = sbEscape(obscuraPath);
  const obsReal = sbEscape(resolvedObs);
  const obsDirRule = isNarrowDedicatedDir(rawObsDir) ? `  (subpath "${sbEscape(rawObsDir)}")` : null;
  const tmpPath = sbEscape(privateTmpDir);
  const tmpReal = sbEscape(privateTmpRealPath || privateTmpDir);

  const lines = [
    '(version 1)',
    '(deny default)',
    '(import "system.sb")',
    '(allow process-exec',
    `  (literal "${obsPath}")`,
    `  (literal "${obsReal}")`,
    ')',
    '(allow process-fork)',
    '(allow signal (target self))',
    '(allow sysctl-read)',
    // Required by dyld, XPC/CoreServices, and mDNSResponder DNS resolution on macOS.
    '(allow mach-lookup)',
    '(allow ipc-posix-shm)',
    '(allow file-read-metadata)',
    '(allow file-map-executable',
    `  (literal "${obsPath}")`,
    `  (literal "${obsReal}")`,
    ...(obsDirRule ? [obsDirRule] : []),
    '  (subpath "/System/Library")',
    '  (subpath "/usr/lib")',
    '  (subpath "/opt/homebrew")',
    '  (subpath "/usr/local")',
    ')',
    '(allow file-read*',
    `  (literal "${obsPath}")`,
    `  (literal "${obsReal}")`,
    ...(obsDirRule ? [obsDirRule] : []),
    '  (subpath "/System/Library")',
    '  (subpath "/usr/lib")',
    '  (subpath "/usr/share")',
    '  (subpath "/opt/homebrew")',
    '  (subpath "/usr/local")',
    '  (subpath "/Library/Preferences")',
    '  (literal "/dev/null")',
    '  (literal "/dev/urandom")',
    '  (literal "/dev/random")',
    '  (literal "/dev/zero")',
    '  (literal "/dev/dtracehelper")',
    '  (subpath "/dev/fd")',
    ')',
    '(allow file-write*',
    '  (literal "/dev/null")',
    '  (literal "/dev/dtracehelper")',
    ')',
    '(allow file-read* file-write* file-ioctl',
    `  (subpath "${tmpPath}")`,
    `  (subpath "${tmpReal}")`,
    ')',
    '(allow network-bind (local ip "localhost:*"))',
    '(allow network-inbound (local ip "localhost:*"))',
    // Required for DNS/TLS/target page fetches; localhost outbound is denied unless allowPrivateNetwork.
    '(allow network-outbound)',
  ];

  if (!allowPrivateNetwork) {
    lines.push('(deny network-outbound (remote ip "localhost:*"))');
  }

  return lines.join('\n');
}

function cleanupDir(dirPath) {
  if (!dirPath) return;
  try {
    fs.rmSync(dirPath, { recursive: true, force: true });
  } catch (_) {
    return;
  }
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

function redactSecret(text, secret) {
  if (!text || !secret) return text;
  return String(text).split(secret).join('[REDACTED]');
}

function formatCapturedOutput(chunks, secret) {
  const text = redactSecret(Buffer.concat(chunks).toString('utf8').trim(), secret);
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

function probeHttpEndpoint(port, cdpToken) {
  return new Promise((resolve) => {
    const headers = cdpToken ? { Authorization: `Bearer ${cdpToken}` } : {};
    const req = http.get(
      { host: '127.0.0.1', port, path: '/json/version', headers, timeout: 500 },
      (res) => {
        res.resume();
        resolve(res.statusCode === 200);
      }
    );
    req.on('timeout', () => {
      req.destroy();
      resolve(false);
    });
    req.on('error', () => resolve(false));
  });
}

function waitForCdpReady(port, child, stderrChunks, timeoutMs, initialSpawnErr, cdpToken) {
  if (initialSpawnErr) {
    return Promise.reject(initialSpawnErr);
  }
  if (child.exitCode !== null || child.signalCode !== null) {
    return Promise.reject(
      new Error(
        `obscura exited early (code=${child.exitCode}, signal=${child.signalCode})${formatCapturedOutput(stderrChunks, cdpToken)}`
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
          `obscura exited before CDP ready (code=${code}, signal=${signal})${formatCapturedOutput(stderrChunks, cdpToken)}`
        )
      );
    };

    const onError = (err) => {
      failWith(new Error(`failed to spawn obscura: ${redactSecret(err.message, cdpToken)}`));
    };

    child.once('exit', onExit);
    child.once('error', onError);

    deadlineTimer = setTimeout(() => {
      failWith(
        new Error(
          `obscura CDP endpoint timed out after ${timeoutMs}ms${formatCapturedOutput(stderrChunks, cdpToken)}`
        )
      );
    }, timeoutMs);
    deadlineTimer.unref();

    const tick = async () => {
      if (settled) return;
      const ready = await probeHttpEndpoint(port, cdpToken);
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
  const platform = opts.platform || process.platform;
  const pw = opts.chromium ? { chromium: opts.chromium } : requirePlaywright(opts.playwright);
  const chromium = pw.chromium;

  const headed = Boolean(opts.headed || opts.headless === false);
  const obscuraRequested = isObscuraRequested(env);
  const launchOpts = Object.assign({ headless: !headed }, opts.launchOptions || {});

  if (headed) {
    if (obscuraRequested) {
      stderr.write('note: DESIGNMATCH_BROWSER=obscura ignored because headed mode requires chromium\n');
    }
    return launchChromiumFallback(chromium, launchOpts);
  }

  if (!obscuraRequested) {
    return launchChromiumFallback(chromium, launchOpts);
  }

  const obscuraPath = findObscura(env);
  if (!obscuraPath) {
    stderr.write('warn: DESIGNMATCH_BROWSER=obscura requested, but obscura binary not found; falling back to chromium\n');
    return launchChromiumFallback(chromium, launchOpts);
  }

  let sandboxExecBin = null;
  if (platform === 'darwin') {
    sandboxExecBin = findSandboxExec(opts);
    if (!sandboxExecBin) {
      stderr.write('warn: sandbox-exec unavailable on macOS; refusing to launch unsandboxed obscura; falling back to chromium\n');
      return launchChromiumFallback(chromium, launchOpts);
    }
  }

  const timeoutMs =
    Number(opts.startupTimeoutMs || env.OBSCURA_START_TIMEOUT_MS) || DEFAULT_STARTUP_TIMEOUT_MS;
  const allowPrivateNetwork = shouldAllowPrivateNetwork(opts);

  let child = null;
  let exitHandler = null;
  let privateTmpDir = null;
  let cdpToken = '';
  try {
    const port = await findFreePort();
    cdpToken = crypto.randomBytes(32).toString('hex');
    privateTmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'hmd-obscura-'));
    try {
      fs.chmodSync(privateTmpDir, 0o700);
    } catch (_) {
      // Best-effort permission tightening on platforms that support it.
    }

    const childEnv = buildMinimalObscuraEnv(cdpToken, privateTmpDir);
    const obscuraArgs = [
      '--v8-flags=--jitless',
      'serve',
      '--port',
      String(port),
      ...(allowPrivateNetwork ? ['--allow-private-network'] : []),
    ];

    let spawnCmd = obscuraPath;
    let spawnArgs = obscuraArgs;
    if (platform === 'darwin') {
      const profile = buildSeatbeltProfile({
        obscuraPath,
        obscuraRealPath: safeRealpath(obscuraPath),
        privateTmpDir,
        privateTmpRealPath: safeRealpath(privateTmpDir),
        allowPrivateNetwork,
      });
      spawnCmd = sandboxExecBin;
      spawnArgs = ['-p', profile, obscuraPath, ...obscuraArgs];
    }

    const stderrChunks = [];
    const capState = { total: 0 };

    let spawnErr = null;
    child = spawn(spawnCmd, spawnArgs, {
      stdio: ['ignore', 'pipe', 'pipe'],
      env: childEnv,
    });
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
        // Ignore kill failures during process teardown.
      }
      cleanupDir(privateTmpDir);
    };
    process.once('exit', exitHandler);

    await waitForCdpReady(port, child, stderrChunks, timeoutMs, spawnErr, cdpToken);
    const browser = await chromium.connectOverCDP(`http://127.0.0.1:${port}`, {
      headers: { Authorization: `Bearer ${cdpToken}` },
    });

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
        cleanupDir(privateTmpDir);
        privateTmpDir = null;
      }
    };

    return { browser, engine: 'obscura', close };
  } catch (err) {
    if (exitHandler) {
      process.off('exit', exitHandler);
      exitHandler = null;
    }
    await stopChildProcess(child);
    cleanupDir(privateTmpDir);
    privateTmpDir = null;
    const reason = redactSecret(err && err.message ? err.message : String(err), cdpToken);
    stderr.write(`warn: obscura failed (${reason}); falling back to chromium\n`);
    return launchChromiumFallback(chromium, launchOpts);
  }
}

module.exports = {
  launchBrowser,
  requirePlaywright,
  findObscura,
  findSandboxExec,
  findFreePort,
  isObscuraRequested,
  isChromiumForced,
  isLocalUrl,
  shouldAllowPrivateNetwork,
  buildMinimalObscuraEnv,
  buildSeatbeltProfile,
  isNarrowDedicatedDir,
  sbEscape,
  redactSecret,
};
