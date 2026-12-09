// rotator.js - proxy HTTP CONNECT lokal yang memutar upstream tiap request.
//
// Kenapa ada: UnlimitedCode mode `http-connect` memakai SATU upstream dan
// mematikan rotasi bawaannya ("rotate disabled: egress mode is http-connect").
// Rotator ini yang memutar: tiap CONNECT dikirim ke instance usque berbeda,
// sehingga IP keluar berubah tanpa perlu tool-nya diubah.
//
// Upstream bisa HTTP CONNECT atau SOCKS5. SOCKS5 dipakai karena usque mode
// `socks` memilih IPv6 untuk tujuan dual-stack, sedangkan mode `http-proxy`
// dan `l4-http-proxy` memilih IPv4. Egress IPv4 WARP gratis dipakai bersama
// semua device (104.28.x), IPv6 per device (2a09:...) -> hanya lewat SOCKS5
// rotasinya benar-benar ganti IP.
//
// Pakai:
//   node rotator.js --port 8899 --upstreams socks5://127.0.0.1:11001,11002
//   node rotator.js --port 8899 --upstreams 11001,11002          (http, default)
//
// Perilaku:
//   - upstream dipilih LRU per CONNECT (adil, bukan acak)
//   - upstream yang gagal dilewati, request dicoba ke upstream berikutnya
//   - upstream yang gagal 2x beruntun diistirahatkan 30 s
//   - /rotate HANYA menutup tunnel yang sudah diam >= --rotate-idle ms (default
//     15 menit, 0 = tidak menutup apa pun); tunnel yang masih mengalir tidak
//     pernah diputus supaya stream yang jalan tidak jadi ECONNRESET
//   - /rotate?hard=1 menutup semua tunnel (reset total, dipakai manual)
//   - log ringkas ke rotator.log (matikan dengan --log "")
'use strict';

const net = require('net');
const http = require('http');
const fs = require('fs');
const path = require('path');

const argv = process.argv.slice(2);
const arg = (name, def) => {
  const i = argv.indexOf('--' + name);
  return i >= 0 && argv[i + 1] !== undefined ? argv[i + 1] : def;
};

const listenPort = Number(arg('port', '8899'));
const listenHost = arg('listen', '127.0.0.1');
const logFile = arg('log', path.join(__dirname, 'rotator.log'));
const statusFile = arg('status', path.join(__dirname, 'pool-status.json'));
const connectTimeout = Number(arg('timeout', '20000'));
const cooldownMs = Number(arg('cooldown', '30000'));
// Port kontrol lokal: dipakai plugin UnlimitedCode saat provider balas 429.
// Di mode http-connect daemon menolak rotate ({"status":"disabled"}), jadi
// rotator yang menutup semua tunnel supaya request berikutnya keluar lewat
// device lain (IP baru) alih-alih menempel di koneksi lama.
const controlPort = Number(arg('control', '0'));
// Keepalive: usque menutup tunnel saat idle ("Tunnel idle. Waiting for outbound
// activity before reconnecting..."), jadi request pertama setelah lama diam
// menunggu reconnect ~5 s. Tiap --keepalive detik rotator membuka CONNECT ringan
// ke host di `allow` + satu HEAD, supaya tunnel tiap device tetap panas.
// 0 = matikan. Kegagalan keepalive hanya dicatat, TIDAK memicu cooldown.
const keepaliveSec = Number(arg('keepalive', '15'));
const keepaliveTarget = arg('keepalive-target', 'www.cloudflare.com:443');
// Ambang "tunnel dianggap menganggur" untuk /rotate. Tunnel yang masih punya
// lalu lintas dua arah TIDAK ditutup: menutupnya memutus stream yang sedang
// dipakai OpenCode dan muncul sebagai ECONNRESET di retry berikutnya.
// Default 15 menit: hanya koneksi yang benar-benar mati dibersihkan. Stream
// yang sedang menunggu jawaban model bisa diam lama tanpa byte, jadi ambangnya
// sengaja jauh. 0 = jangan tutup apa pun saat /rotate (hanya hitung); reset
// total tetap bisa lewat /rotate?hard=1.
const rotateIdleMs = Math.max(0, Number(arg('rotate-idle', '900000')))

function parseUpstream(spec) {
  const s = String(spec).trim();
  let proto = 'http';
  let rest = s;
  const m = s.match(/^(socks5h?|socks|http):\/\/(.+)$/i);
  if (m) {
    proto = /^socks/i.test(m[1]) ? 'socks5' : 'http';
    rest = m[2];
  }
  const ci = rest.lastIndexOf(':');
  const host = ci > 0 ? rest.slice(0, ci) : '127.0.0.1';
  const port = Number(ci > 0 ? rest.slice(ci + 1) : rest);
  if (!port) return null;
  return { proto, host, port };
}

const upstreams = String(arg('upstreams', '11001'))
  .split(',')
  .map(parseUpstream)
  .filter(Boolean);
const useSocks = arg('protocol', '') === 'socks5';

if (upstreams.length === 0) {
  console.error('tidak ada upstream. pakai: node rotator.js --upstreams socks5://127.0.0.1:11001');
  process.exit(1);
}
if (useSocks) for (const u of upstreams) u.proto = 'socks5';

const state = upstreams.map(u => ({ ...u, ok: 0, fail: 0, until: 0, lastUsed: 0 }));

function log(msg) {
  const line = new Date().toISOString() + ' ' + msg;
  if (logFile) { try { fs.appendFileSync(logFile, line + '\r\n'); } catch { /* ignore */ } }
  if (process.env.ROTATOR_VERBOSE) console.log(line);
}

// Pilih upstream yang paling lama tidak dipakai (LRU), bukan round-robin.
// Round-robin membuat rotasi tidak merata: tiap request bisa memicu lebih dari
// satu pick (trace + request), jadi device tertentu terlewat dan retry 429 hanya
// berputar di 2 dari 4 IP. LRU menjamin retry berikutnya selalu device lain.
function pick() {
  const now = Date.now();
  let best = null;
  for (const s of state) {
    if (s.until > now) continue;
    if (!best || s.lastUsed < best.lastUsed) best = s;
  }
  if (best) best.lastUsed = now;
  return best;
}

// Status pool untuk UI: UnlimitedCode di mode http-connect tidak punya slot
// MASQUE, jadi /status daemon kosong (UI menampilkan "pool 0/0"). File ini
// memberi angka sebenarnya: berapa upstream hidup dari berapa total.
let lastStatusWrite = 0;
function writeStatus(force) {
  if (!statusFile) return;
  const now = Date.now();
  if (!force && now - lastStatusWrite < 500) return;
  lastStatusWrite = now;
  const healthy = state.filter(s => s.until <= now).length;
  const doc = {
    updated: new Date(now).toISOString(),
    listen: listenHost + ':' + listenPort,
    mode: 'http-connect -> socks5',
    control: controlPort || 0,
    total: state.length,
    healthy,
    upstreams: state.map(s => ({
      addr: s.host + ':' + s.port,
      proto: s.proto,
      ok: s.ok,
      fail: s.fail,
      cooldown: s.until > now,
    })),
  };
  try { fs.writeFileSync(statusFile, JSON.stringify(doc, null, 2)); } catch { /* ignore */ }
}

function markFail(s, why) {
  s.fail++;
  if (s.fail >= 2) { s.until = Date.now() + cooldownMs; s.fail = 0; }
  log('upstream ' + s.host + ':' + s.port + ' gagal: ' + why);
  writeStatus(true);
}

function markOk(s) { s.ok++; s.fail = 0; writeStatus(false); }

function parseTarget(target) {
  const i = target.lastIndexOf(':');
  if (i < 0) return null;
  const host = target.slice(0, i).replace(/^\[|\]$/g, '');
  const port = Number(target.slice(i + 1));
  if (!host || !port) return null;
  return { host, port };
}

// --- SOCKS5: CONNECT ke target (ATYP domain/IP) ---
function socksConnect(s, target, cb) {
  const sock = net.connect({ host: s.host, port: s.port });
  const t = parseTarget(target);
  let step = 0;
  let buf = Buffer.alloc(0);
  let done = false;

  const finish = (err) => {
    if (done) return;
    done = true;
    sock.removeListener('data', onData);
    sock.removeListener('error', onErr);
    sock.removeListener('timeout', onTimeout);
    sock.setTimeout(0);
    if (err) { sock.destroy(); return cb(err); }
    cb(null, sock, null);
  };

  const isV4 = /^\d{1,3}(\.\d{1,3}){3}$/.test(t ? t.host : '');
  const isV6 = t ? t.host.includes(':') : false;
  let req = null;
  if (t) {
    if (isV4) {
      req = Buffer.alloc(10);
      req[0] = 5; req[1] = 1; req[2] = 0; req[3] = 1;
      t.host.split('.').forEach((o, i) => { req[4 + i] = Number(o); });
      req.writeUInt16BE(t.port, 8);
    } else if (isV6) {
      req = Buffer.alloc(22);
      req[0] = 5; req[1] = 1; req[2] = 0; req[3] = 4;
      const parts = expandV6(t.host);
      parts.forEach((b, i) => { req[4 + i] = b; });
      req.writeUInt16BE(t.port, 20);
    } else {
      const name = Buffer.from(t.host, 'utf8');
      req = Buffer.alloc(7 + name.length);
      req[0] = 5; req[1] = 1; req[2] = 0; req[3] = 3;
      req[4] = name.length;
      name.copy(req, 5);
      req.writeUInt16BE(t.port, 5 + name.length);
    }
  }

  const onErr = (e) => finish(e);
  const onTimeout = () => finish(new Error('timeout ' + connectTimeout + 'ms'));

  const onData = (chunk) => {
    buf = Buffer.concat([buf, chunk]);
    if (step === 0) {
      if (buf.length < 2) return;
      if (buf[0] !== 5 || buf[1] !== 0) return finish(new Error('socks method ditolak'));
      buf = buf.slice(2);
      step = 1;
      if (!req) return finish(new Error('target tidak valid: ' + target));
      sock.write(req);
      return;
    }
    if (step === 1) {
      if (buf.length < 4) return;
      if (buf[1] !== 0) return finish(new Error('socks CONNECT kode ' + buf[1]));
      const atyp = buf[3];
      const need = atyp === 1 ? 10 : atyp === 4 ? 22 : 7 + buf[4];
      if (buf.length < need) return;
      finish(null);
    }
  };

  sock.on('connect', () => sock.write(Buffer.from([5, 1, 0])));
  sock.on('data', onData);
  sock.on('error', onErr);
  sock.setTimeout(connectTimeout, onTimeout);
}

function expandV6(addr) {
  const clean = addr.split('%')[0];
  const dbl = clean.split('::');
  const head = dbl[0] ? dbl[0].split(':') : [];
  const tail = dbl.length > 1 && dbl[1] ? dbl[1].split(':') : [];
  const fill = new Array(8 - head.length - tail.length).fill('0');
  const groups = head.concat(fill, tail);
  const bytes = [];
  for (const g of groups) {
    const n = parseInt(g || '0', 16);
    bytes.push((n >> 8) & 0xff, n & 0xff);
  }
  return bytes;
}

// --- HTTP CONNECT ke upstream ---
function httpConnect(s, target, cb) {
  const sock = net.connect({ host: s.host, port: s.port });
  let buf = Buffer.alloc(0);
  let done = false;

  const finish = (err, leftover) => {
    if (done) return;
    done = true;
    sock.removeListener('data', onData);
    sock.removeListener('error', onErr);
    sock.removeListener('timeout', onTimeout);
    sock.setTimeout(0);
    if (err) { sock.destroy(); return cb(err); }
    cb(null, sock, leftover);
  };

  const onErr = (e) => finish(e);
  const onTimeout = () => finish(new Error('timeout ' + connectTimeout + 'ms'));
  const onData = (chunk) => {
    buf = Buffer.concat([buf, chunk]);
    const idx = buf.indexOf('\r\n\r\n');
    if (idx === -1) {
      if (buf.length > 8192) finish(new Error('header upstream kebesaran'));
      return;
    }
    const head = buf.slice(0, idx).toString('latin1');
    const rest = buf.slice(idx + 4);
    const m = head.match(/^HTTP\/1\.[01]\s+(\d{3})/);
    const code = m ? Number(m[1]) : 0;
    if (code !== 200) return finish(new Error('upstream balas ' + (code || '?')));
    finish(null, rest.length ? rest : null);
  };

  sock.setTimeout(connectTimeout, onTimeout);
  sock.on('connect', () => {
    sock.write(
      'CONNECT ' + target + ' HTTP/1.1\r\n' +
      'Host: ' + target + '\r\n' +
      'Proxy-Connection: keep-alive\r\n\r\n'
    );
  });
  sock.on('data', onData);
  sock.on('error', onErr);
}

// --- keepalive per upstream (paralel, tidak memblokir request user) ---
function keepAlive(s) {
  const via = s.proto === 'socks5' ? socksConnect : httpConnect;
  const host = keepaliveTarget.slice(0, keepaliveTarget.lastIndexOf(':'));
  let closed = false;
  const close = (up, err) => {
    if (closed) return;
    closed = true;
    if (up) { try { up.destroy(); } catch { /* ignore */ } }
    if (err) log('keepalive ' + s.host + ':' + s.port + ' gagal: ' + err.message);
  };
  via(s, keepaliveTarget, (err, up) => {
    if (err) return close(null, err);
    try {
      up.write(
        'HEAD /cdn-cgi/trace HTTP/1.1\r\n' +
        'Host: ' + host + '\r\n' +
        'User-Agent: uc-rotator-keepalive\r\n' +
        'Connection: close\r\n\r\n'
      );
    } catch (e) { return close(up, e); }
    up.once('data', () => close(up));
    up.once('error', () => close(up));
    up.once('close', () => close(up));
    const t = setTimeout(() => close(up), 6000);
    if (t.unref) t.unref();
  });
}

function tryConnect(target, client, attempt, rec) {
  if (attempt >= state.length) {
    log('CONNECT ' + target + ' GAGAL: semua upstream error');
    if (!client.destroyed) client.end('HTTP/1.1 502 Bad Gateway\r\n\r\n');
    return;
  }
  const s = pick();
  if (!s) {
    log('CONNECT ' + target + ' GAGAL: semua upstream cooldown');
    if (!client.destroyed) client.end('HTTP/1.1 503 Service Unavailable\r\n\r\n');
    return;
  }
  const via = s.proto === 'socks5' ? socksConnect : httpConnect;
  via(s, target, (err, up, leftover) => {
    if (err) {
      markFail(s, err.message);
      return tryConnect(target, client, attempt + 1, rec);
    }
    markOk(s);
    log('CONNECT ' + target + ' -> ' + s.proto + ' ' + s.host + ':' + s.port);
    if (client.destroyed) { up.destroy(); return; }
    client.write('HTTP/1.1 200 Connection Established\r\n\r\n');
    if (leftover) client.write(leftover);

    // Tunnel resmi hidup: catat upstream + aktivitas dua arah. Listener 'data'
    // hanya menyentuh timestamp, aliran byte tetap lewat pipe di bawah.
    if (rec) {
      rec.up = up;
      rec.established = true;
      rec.lastActive = Date.now();
      const touch = () => { rec.lastActive = Date.now(); };
      client.on('data', touch);
      up.on('data', touch);
    }

    client.setTimeout(0);
    client.on('error', () => up.destroy());
    up.on('error', () => client.destroy());
    client.on('close', () => up.destroy());
    up.on('close', () => client.destroy());
    up.pipe(client);
    client.pipe(up);
  });
}

// Tunnel hidup dicatat sebagai record, bukan socket mentah, supaya /rotate bisa
// membedakan tunnel yang masih mengalir dari yang cuma keep-alive menganggur.
// rec.established = false berarti masih handshake CONNECT (belum ada byte user).
const tunnels = new Set();

function addTunnel(client) {
  const rec = { client, up: null, at: Date.now(), lastActive: Date.now(), established: false };
  tunnels.add(rec);
  const drop = () => { tunnels.delete(rec); };
  client.on('close', drop);
  client.on('error', drop);
  return rec;
}

const server = net.createServer((client) => {
  const rec = addTunnel(client);
  client.setTimeout(30000);
  let head = Buffer.alloc(0);
  const onData = (chunk) => {
    head = Buffer.concat([head, chunk]);
    const idx = head.indexOf('\r\n\r\n');
    if (idx === -1) {
      if (head.length > 8192) client.destroy();
      return;
    }
    client.removeListener('data', onData);
    const firstLine = head.slice(0, idx).toString('latin1').split('\r\n')[0];
    const m = firstLine.match(/^CONNECT\s+(\S+)\s+HTTP\/1\.[01]\s*$/i);
    if (!m) {
      client.end('HTTP/1.1 405 Method Not Allowed\r\nContent-Length: 0\r\n\r\n');
      return;
    }
    tryConnect(m[1], client, 0, rec);
  };
  client.on('data', onData);
  client.on('error', () => client.destroy());
  client.on('timeout', () => { if (head.length === 0) client.destroy(); });
});

server.on('error', (e) => {
  log('server error: ' + e.message);
  console.error('rotator error: ' + e.message);
  process.exit(1);
});

// hard=true: tutup semua tunnel (reset total).
// hard=false: hanya tunnel established yang diam >= rotateIdleMs; tunnel yang
// masih mengalir dan yang masih handshake CONNECT dibiarkan hidup.
function closeTunnels(opts) {
  const hard = !!(opts && opts.hard);
  const idleMs = opts && opts.idleMs !== undefined ? opts.idleMs : rotateIdleMs;
  const now = Date.now();
  let closed = 0;
  let kept = 0;
  let pending = 0;
  for (const rec of Array.from(tunnels)) {
    if (!rec.established) {
      if (!hard) { pending++; continue; }
    } else if (!hard && (idleMs <= 0 || now - rec.lastActive < idleMs)) {
      kept++;
      continue;
    }
    closed++;
    try { rec.client.destroy(); } catch { /* ignore */ }
    try { if (rec.up) rec.up.destroy(); } catch { /* ignore */ }
    tunnels.delete(rec);
  }
  return { closed, kept, pending };
}

if (controlPort) {
  const control = http.createServer((req, res) => {
    const url = (req.url || '').split('?')[0];
    const send = (code, obj) => {
      res.writeHead(code, { 'content-type': 'application/json' });
      res.end(JSON.stringify(obj));
    };
    if (url === '/rotate' && (req.method === 'POST' || req.method === 'GET')) {
      const q = new URL('http://rotator' + (req.url || '')).searchParams;
      const hard = q.get('hard') === '1' || q.get('all') === '1';
      const r = closeTunnels({ hard });
      log(
        'rotate: ' + r.closed + ' tunnel ditutup, ' + r.kept + ' aktif dipertahankan, ' +
        r.pending + ' handshake' + (hard ? ' (hard)' : rotateIdleMs > 0 ? ' (idle>=' + rotateIdleMs + 'ms)' : ' (sweep off)')
      );
      writeStatus(true);
      return send(200, {
        status: 'ok',
        closed: r.closed,
        kept: r.kept,
        pending: r.pending,
        idle_ms: rotateIdleMs,
        hard: hard,
      });
    }
    if (url === '/status') {
      const now = Date.now();
      return send(200, {
        status: 'ok',
        tunnels: tunnels.size,
        idle_ms: rotateIdleMs,
        total: state.length,
        healthy: state.filter(s => s.until <= now).length,
      });
    }
    send(404, { status: 'not found' });
  });
  control.on('error', (e) => log('control error: ' + e.message));
  control.listen(controlPort, listenHost, () => {
    log('control listening ' + listenHost + ':' + controlPort);
    console.log('rotator control ' + listenHost + ':' + controlPort);
  });
}

server.listen(listenPort, listenHost, () => {
  const map = upstreams.map(u => u.proto + '://' + u.host + ':' + u.port).join(', ');
  log('rotator listening ' + listenHost + ':' + listenPort + ' upstreams=' + map);
  console.log('rotator ' + listenHost + ':' + listenPort + ' -> ' + map);
  writeStatus(true);
});

// segarkan status supaya cooldown yang sudah lewat ikut terhitung
setInterval(() => writeStatus(true), 5000).unref();

// Panaskan tiap upstream sekarang, lalu ulangi tiap --keepalive detik.
if (keepaliveSec > 0) {
  state.forEach((s, i) => {
    const warm = setTimeout(() => { if (s.until <= Date.now()) keepAlive(s); }, 1200 + i * 600);
    if (warm.unref) warm.unref();
    const timer = setInterval(() => { if (s.until <= Date.now()) keepAlive(s); }, keepaliveSec * 1000);
    if (timer.unref) timer.unref();
  });
  log('keepalive tiap ' + keepaliveSec + 's -> ' + keepaliveTarget);
}

for (const sig of ['SIGINT', 'SIGTERM']) {
  process.on(sig, () => {   log('rotator stop (' + sig + ')');
  if (statusFile) { try { fs.unlinkSync(statusFile); } catch { /* ignore */ } }
  process.exit(0); });
}
