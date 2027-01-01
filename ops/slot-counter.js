#!/usr/bin/env node
'use strict';

// Minimal zero-dependency atomic round-robin slot counter for sub.html.
// Binds ONLY on 127.0.0.1 and serves GET /slot/<token> -> {"slot": K, "total": N}.
//
// Security invariants:
// - Strictly validates <token> against /^[A-Za-z0-9_-]{8,128}$/ (no dots/slashes).
// - Only checks existence of public/configs/<token>_s1.._s9 (never reads data/).
// - Stores counter state in data/.slot_counter.json (mode 0600, outside public/).
// - Subscription downloads (/configs/ and /providers/) stay 100% pure static files
//   served by Angie even if this helper process is stopped.

const http = require('http');
const fs = require('fs');
const path = require('path');

const ROOT_DIR = path.resolve(process.env.SUBMAN_ROOT || path.join(__dirname, '..'));
const PUBLIC_CONFIGS_DIR = path.join(ROOT_DIR, 'public', 'configs');
const STATE_FILE = path.resolve(process.env.SLOT_STATE_FILE || path.join(ROOT_DIR, 'data', '.slot_counter.json'));
const BIND_HOST = process.env.SLOT_BIND_HOST || '127.0.0.1';
const BIND_PORT = parseInt(process.env.SLOT_BIND_PORT || '8787', 10);
const MAX_SLOTS = 9;
const TOKEN_PATH_RE = /^\/slot\/([A-Za-z0-9_-]{8,128})$/;

function loadState(statePath) {
  try {
    if (!fs.existsSync(statePath)) return {};
    const parsed = JSON.parse(fs.readFileSync(statePath, 'utf8'));
    return parsed && typeof parsed === 'object' && !Array.isArray(parsed) ? parsed : {};
  } catch {
    return {};
  }
}

function saveStateAtomic(statePath, state) {
  fs.mkdirSync(path.dirname(statePath), { recursive: true });
  const tmpPath = `${statePath}.${process.pid}.tmp`;
  fs.writeFileSync(tmpPath, JSON.stringify(state, null, 2) + '\n', { mode: 0o600 });
  fs.renameSync(tmpPath, statePath);
}

function countSlotsForToken(configsDir, token) {
  let count = 0;
  for (let i = 1; i <= MAX_SLOTS; i++) {
    if (fs.existsSync(path.join(configsDir, `${token}_s${i}`))) {
      count = i;
    } else {
      break;
    }
  }
  return count;
}

// Allocation order starts at slot 2 -> 3 -> ... -> N -> 1 so a user who
// already imported a bare Android URL (UA fallback -> s1) gets s2 on their
// first new browser open via sub.html, avoiding migration collisions.
function nextSlotForToken(state, token, totalSlots) {
  if (totalSlots <= 0) return 0;
  if (totalSlots === 1) return 1;
  const prev = Number.isInteger(state[token]) && state[token] >= 1 && state[token] <= totalSlots
    ? state[token]
    : 1;
  const next = (prev % totalSlots) + 1;
  state[token] = next;
  return next;
}

function createSlotCounterServer({
  configsDir = PUBLIC_CONFIGS_DIR,
  stateFile = STATE_FILE
} = {}) {
  const state = loadState(stateFile);

  return http.createServer((req, res) => {
    const sendJson = (status, body) => {
      const payload = JSON.stringify(body);
      res.writeHead(status, {
        'Content-Type': 'application/json; charset=utf-8',
        'Cache-Control': 'no-cache, no-store, must-revalidate',
        'X-Content-Type-Options': 'nosniff',
        'Content-Length': Buffer.byteLength(payload)
      });
      res.end(payload);
    };

    if (req.method !== 'GET' && req.method !== 'HEAD') {
      return sendJson(405, { error: 'method_not_allowed' });
    }

    const rawUrl = String(req.url || '/');
    const pathname = rawUrl.split('?')[0];

    if (pathname === '/health') {
      return sendJson(200, { ok: true });
    }

    const m = TOKEN_PATH_RE.exec(pathname);
    if (!m) {
      return sendJson(404, { error: 'not_found' });
    }

    const token = m[1];
    const total = countSlotsForToken(configsDir, token);
    if (total === 0) {
      return sendJson(200, { slot: 0, total: 0 });
    }

    if (req.method === 'HEAD') {
      res.writeHead(200, {
        'Content-Type': 'application/json; charset=utf-8',
        'Cache-Control': 'no-cache, no-store, must-revalidate'
      });
      return res.end();
    }

    const slot = nextSlotForToken(state, token, total);
    try {
      saveStateAtomic(stateFile, state);
    } catch (err) {
      console.error('[slot-counter] failed to persist state:', err.message);
    }

    return sendJson(200, { slot, total });
  });
}

if (require.main === module) {
  const server = createSlotCounterServer();
  server.listen(BIND_PORT, BIND_HOST, () => {
    console.log(`[slot-counter] listening on http://${BIND_HOST}:${BIND_PORT} (configs: ${PUBLIC_CONFIGS_DIR})`);
  });
  const shutdown = () => server.close(() => process.exit(0));
  process.on('SIGTERM', shutdown);
  process.on('SIGINT', shutdown);
}

module.exports = {
  createSlotCounterServer,
  countSlotsForToken,
  nextSlotForToken
};
