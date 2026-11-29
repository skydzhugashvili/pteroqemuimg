'use strict';
// Web VNC client for the Proxmox VM.
// Browser <-(Guacamole protocol over WebSocket)-> guacamole-lite -> guacd -> QEMU VNC (loopback only)
const http = require('http');
const fs = require('fs');
const path = require('path');
const crypto = require('crypto');
const GuacamoleLite = require('guacamole-lite');

const PORT = parseInt(process.env.WEB_VNC_PORT, 10);
const USER = process.env.WEB_VNC_USER || 'admin';
const PASS = process.env.WEB_VNC_PASSWORD || '';
const VNC_PORT = String(process.env.VNC_INTERNAL_PORT || '5977');
const VNC_PASS = process.env.VNC_PASS || '';
const VM_NAME = process.env.VM_NAME || 'proxmox-ve';

if (!PORT || PASS.length < 8) {
  console.error('WEB_VNC_PORT / WEB_VNC_PASSWORD not set');
  process.exit(1);
}

// Fresh key every boot: tokens are useless after a restart.
const KEY = crypto.randomBytes(32);
const CIPHER = 'AES-256-CBC';

function encryptToken(obj) {
  const iv = crypto.randomBytes(16);
  const c = crypto.createCipheriv(CIPHER, KEY, iv);
  const enc = Buffer.concat([c.update(JSON.stringify(obj), 'utf8'), c.final()]);
  return Buffer.from(JSON.stringify({ iv: iv.toString('base64'), value: enc.toString('base64') })).toString('base64');
}

function safeEqual(a, b) {
  const ha = crypto.createHash('sha256').update(a).digest();
  const hb = crypto.createHash('sha256').update(b).digest();
  return crypto.timingSafeEqual(ha, hb);
}

// Simple brute-force brake: 10 failures per IP -> 60 s lockout
const fails = new Map();
function authorized(req) {
  const ip = req.socket.remoteAddress || '?';
  const f = fails.get(ip);
  if (f && f.until > Date.now()) return 'locked';
  const h = req.headers.authorization || '';
  if (h.startsWith('Basic ')) {
    const [u, ...rest] = Buffer.from(h.slice(6), 'base64').toString('utf8').split(':');
    if (safeEqual(u, USER) && safeEqual(rest.join(':'), PASS)) { fails.delete(ip); return true; }
    const n = (f ? f.n : 0) + 1;
    fails.set(ip, { n, until: n >= 10 ? Date.now() + 60000 : 0 });
  }
  return false;
}

const PUBLIC = path.join(__dirname, 'public');
const guacJsPath = path.join(__dirname, 'node_modules', 'guacamole-common-js', 'dist', 'cjs', 'guacamole-common.min.js');
// The CJS bundle ends with `module.exports = Guacamole`; give the browser a dummy `module`.
const guacJs = 'var module={exports:{}};\n' + fs.readFileSync(guacJsPath, 'utf8');
const indexHtml = fs.readFileSync(path.join(PUBLIC, 'index.html'), 'utf8').replace(/__VM_NAME__/g, VM_NAME);

const server = http.createServer((req, res) => {
  const a = authorized(req);
  if (a !== true) {
    res.writeHead(a === 'locked' ? 429 : 401, {
      'WWW-Authenticate': 'Basic realm="Proxmox VM console", charset="UTF-8"',
      'Content-Type': 'text/plain'
    });
    return res.end(a === 'locked' ? 'Too many attempts, wait a minute.' : 'Login required');
  }
  const url = new URL(req.url, 'http://x');
  const sec = { 'Cache-Control': 'no-store', 'X-Frame-Options': 'SAMEORIGIN', 'X-Content-Type-Options': 'nosniff' };
  if (url.pathname === '/' || url.pathname === '/index.html') {
    res.writeHead(200, { ...sec, 'Content-Type': 'text/html; charset=utf-8' });
    return res.end(indexHtml);
  }
  if (url.pathname === '/guacamole-common.js') {
    res.writeHead(200, { ...sec, 'Content-Type': 'application/javascript' });
    return res.end(guacJs);
  }
  if (url.pathname === '/favicon.ico') { res.writeHead(204); return res.end(); }
  if (url.pathname === '/token') {
    const token = encryptToken({
      connection: {
        type: 'vnc',
        settings: {
          hostname: '127.0.0.1',
          port: VNC_PORT,
          password: VNC_PASS,
          'color-depth': 24,
          'cursor': 'local',
          'disable-audio': true,
          'autoretry': 5
        }
      },
      exp: Date.now() + 60000
    });
    res.writeHead(200, { ...sec, 'Content-Type': 'application/json' });
    return res.end(JSON.stringify({ token }));
  }
  res.writeHead(404, sec); res.end('not found');
});

new GuacamoleLite(
  { server, path: '/tunnel' },
  { host: '127.0.0.1', port: 4822 },
  {
    crypt: { cypher: CIPHER, key: KEY },
    maxInactivityTime: 30000,
    log: { level: 'ERRORS' }
  },
  {
    processConnectionSettings: (settings, cb) => {
      if (!settings.exp || settings.exp < Date.now()) return cb(new Error('Token expired'));
      cb(undefined, settings);
    }
  }
);

server.listen(PORT, '0.0.0.0', () => console.log(`listening on 0.0.0.0:${PORT}`));
