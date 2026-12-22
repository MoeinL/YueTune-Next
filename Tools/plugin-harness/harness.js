const vm = require('vm'), fs = require('fs'), path = require('path'), zlib = require('zlib'), crypto = require('crypto');
// Runs a Coda plugin folder against YueTune's JavaScript prelude (extracted
// from Sources/Plugins/Runtime/PluginPrelude.swift) with a Node mock of the
// native bridge. Usage: node harness.js <plugin-folder> ["search keyword"]
// Set V=1 to print logs and requests.
const dir = process.argv[2];
const swiftSource = fs.readFileSync(path.join(__dirname, '../../Sources/Plugins/Runtime/PluginPrelude.swift'), 'utf8');
const PRELUDE = swiftSource.split('static let source: String = #"""')[1].split('"""#')[0];
const POSTLUDE = JSON.parse('"' + /static let postlude = "(.*)"\n/.exec(swiftSource)[1] + '"');
const manifest = JSON.parse(fs.readFileSync(path.join(dir, 'plugin.json'), 'utf8'));
const ctx = vm.createContext({});
const U8 = vm.runInContext('Uint8Array', ctx);
const toU8 = (buf) => { const u = new U8(buf.length); u.set(buf); return u; };
const hostAllowed = (host) => (manifest.hosts||[]).some(p => p === '*' || (p.startsWith('*.') ? (host === p.slice(2) || host.endsWith('.' + p.slice(2))) : host === p));
function bytes(v) {
  if (v === null || v === undefined) return Buffer.alloc(0);
  if (typeof v === 'string') return Buffer.from(v, 'utf8');
  if (ArrayBuffer.isView(v) || (v && v.constructor && v.constructor.name === 'Uint8Array')) return Buffer.from(v.buffer, v.byteOffset, v.byteLength);
  if (v && v.constructor && v.constructor.name === 'ArrayBuffer') return Buffer.from(v);
  if (Array.isArray(v)) return Buffer.from(v);
  if (v && typeof v === 'object') { if (typeof v.base64 === 'string') return Buffer.from(v.base64, 'base64'); if (typeof v.hex === 'string') return Buffer.from(v.hex, 'hex'); if (v.buffer) return Buffer.from(v.buffer, v.byteOffset, v.byteLength); }
  if (typeof v === 'number') return Buffer.from([v & 255]);
  throw new Error('bad bytes');
}
function out(buf, enc) { enc = (enc || 'bytes').toLowerCase(); if (enc === 'hex') return buf.toString('hex'); if (enc === 'base64') return buf.toString('base64'); if (enc === 'utf8' || enc === 'utf-8') return buf.toString('utf8'); return toU8(buf); }
function err(code, msg) { const e = new (vm.runInContext('Error', ctx))(msg); e.code = code; return e; }
const storage = new Map(); const cookies = [];
const logs = [];
const N = {
  manifestJSON: JSON.stringify(manifest),
  infoJSON: JSON.stringify({ hostVersion: '0.2.0', platform: 'ios', osVersion: '17.5', appVersion: '1.0.0', language: 'zh-Hans-CN', deviceId: 'dev-1234' }),
  log: (l, t) => { logs.push(l + ': ' + t); if (process.env.V) console.log('  [log]', l, t.slice(0, 200)); },
  timer: (id, ms) => { setTimeout(() => ctx.__coda_fire(id), ms); },
  utf8Encode: (s) => toU8(Buffer.from(String(s), 'utf8')),
  decodeText: (b, label, fatal) => { const l = String(label).toLowerCase(); return new TextDecoder(['gbk','gb2312','gb18030'].includes(l) ? 'gb18030' : l, { fatal }).decode(bytes(b)); },
  toBytes: (v) => toU8(bytes(v)),
  base64Encode: (b, url) => { const s = bytes(b).toString('base64'); return url ? s.replace(/\+/g,'-').replace(/\//g,'_').replace(/=+$/,'') : s; },
  base64Decode: (s) => toU8(Buffer.from(String(s).replace(/-/g,'+').replace(/_/g,'/'), 'base64')),
  hexEncode: (b) => bytes(b).toString('hex'),
  hexDecode: (s) => toU8(Buffer.from(s, 'hex')),
  latin1Encode: (s) => toU8(Buffer.from(s, 'latin1')),
  latin1Decode: (b) => bytes(b).toString('latin1'),
  zlib: (op, b, f) => { const d = bytes(b); if (op === 'deflate') return toU8(f === 'gzip' ? zlib.gzipSync(d) : f === 'raw' ? zlib.deflateRawSync(d) : zlib.deflateSync(d)); if (f === 'gzip') return toU8(zlib.gunzipSync(d)); if (f === 'raw') return toU8(zlib.inflateRawSync(d)); if (f === 'zlib') return toU8(zlib.inflateSync(d)); try { return toU8(zlib.unzipSync(d)); } catch (e) { return toU8(zlib.inflateRawSync(d)); } },
  concat: (parts) => toU8(Buffer.concat(Array.from(parts).map(bytes))),
  hash: (a, d, e) => out(crypto.createHash(a).update(bytes(d)).digest(), e),
  hmac: (a, k, d, e) => out(crypto.createHmac(a, bytes(k)).update(bytes(d)).digest(), e),
  cipher: (kind, enc, data, key, o) => {
    try {
      const k = bytes(key); const mode = (o.mode || 'cbc').toLowerCase();
      let alg = kind === 'aes' ? `aes-${k.length * 8}-${mode}` : kind === 'des' ? (mode === 'ecb' ? 'des-ecb' : 'des-cbc') : (mode === 'ecb' ? 'des-ede3' : 'des-ede3-cbc');
      let iv = mode === 'ecb' ? null : (o.iv !== undefined && o.iv !== null ? bytes(o.iv) : Buffer.alloc(kind === 'aes' ? 16 : 8));
      if (iv && mode !== 'gcm') { const n = kind === 'aes' ? 16 : 8; if (iv.length < n) iv = Buffer.concat([iv, Buffer.alloc(n - iv.length)]); iv = iv.slice(0, n); }
      const c = enc ? crypto.createCipheriv(alg, k, iv) : crypto.createDecipheriv(alg, k, iv);
      const pad = o.padding === undefined || o.padding === null ? true : (typeof o.padding === 'string' ? o.padding !== 'none' : !!o.padding);
      if (mode !== 'gcm' && mode !== 'ctr') c.setAutoPadding(pad);
      let d = bytes(data);
      if (mode === 'gcm' && !enc) { const tag = o.tag ? bytes(o.tag) : d.slice(d.length - 16); if (!o.tag) d = d.slice(0, d.length - 16); c.setAuthTag(tag); }
      let r = Buffer.concat([c.update(d), c.final()]);
      if (mode === 'gcm' && enc) r = Buffer.concat([r, c.getAuthTag()]);
      return out(r, o.output);
    } catch (e) { ctx.__thrown = err('crypto', e.message); throw ctx.__thrown; }
  },
  rsa: (d, key, padding, o) => {
    let k = key.trim();
    let pub;
    if (/^[0-9a-fA-F]+$/.test(k)) { pub = crypto.createPublicKey({ key: { kty: 'RSA', n: Buffer.from(k.length % 2 ? '0' + k : k, 'hex').toString('base64url'), e: 'AQAB' }, format: 'jwk' }); }
    else if (k.includes('BEGIN')) pub = crypto.createPublicKey(k);
    else { const der = Buffer.from(k, 'base64'); try { pub = crypto.createPublicKey({ key: der, format: 'der', type: 'spki' }); } catch (e) { pub = crypto.createPublicKey({ key: der, format: 'der', type: 'pkcs1' }); } }
    const pmap = { pkcs1: crypto.constants.RSA_PKCS1_PADDING, oaep: crypto.constants.RSA_PKCS1_OAEP_PADDING, 'oaep-sha256': crypto.constants.RSA_PKCS1_OAEP_PADDING, none: crypto.constants.RSA_NO_PADDING };
    let data = bytes(d); const size = pub.asymmetricKeyDetails.modulusLength / 8;
    if (padding === 'none' && data.length < size) data = Buffer.concat([Buffer.alloc(size - data.length), data]);
    return out(crypto.publicEncrypt({ key: pub, padding: pmap[padding], oaepHash: padding === 'oaep-sha256' ? 'sha256' : 'sha1' }, data), o);
  },
  randomBytes: (n) => toU8(crypto.randomBytes(n)),
  uuid: () => crypto.randomUUID(),
  decryptLyrics: (s, p) => { throw err('decrypt', 'not in harness'); },
  lrcxFactors: () => null,
  storageGet: (k) => storage.has(k) ? storage.get(k) : undefined,
  storageSet: (k, v) => storage.set(k, v),
  storageRemove: (k) => storage.delete(k),
  storageKeys: () => Array.from(storage.keys()),
  secretGet: (s) => storage.get('secret:' + s) || null,
  secretSet: (s, v) => storage.set('secret:' + s, v),
  secretLegacy: () => { throw err('secrets', 'no legacy'); },
  i18nText: (k) => null,
  cookiesList: () => cookies.slice(),
  cookiesSet: (c) => cookies.push(c),
  cookiesRemove: () => {}, cookiesClear: () => { cookies.length = 0; },
  multipart: (fields) => ({ contentType: 'multipart/form-data; boundary=x', body: toU8(Buffer.alloc(0)) }),
  fetch: (req, body, resolve, reject) => {
    (async () => {
      const u = new URL(req.url);
      if (!hostAllowed(u.hostname)) throw { code: 'permission-denied', message: 'host ' + u.hostname };
      const headers = {}; req.headers.forEach(([k, v]) => headers[k] = v);
      if (!Object.keys(headers).some(k => k.toLowerCase() === 'user-agent')) headers['User-Agent'] = req.userAgent || 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Safari/605.1.15';
      const ck = cookies.filter(c => u.hostname.endsWith(String(c.domain).replace(/^\./,''))).map(c => c.name + '=' + c.value).join('; ');
      if (req.cookies && ck && !Object.keys(headers).some(k => k.toLowerCase() === 'cookie')) headers['Cookie'] = ck;
      const ac = new AbortController(); const t = setTimeout(() => ac.abort(), req.timeout);
      const r = await fetch(req.url, { method: req.method, headers, body: body ? bytes(body) : undefined, redirect: req.redirect === 'manual' ? 'manual' : 'follow', signal: ac.signal });
      clearTimeout(t);
      const buf = Buffer.from(await r.arrayBuffer());
      const hs = []; r.headers.forEach((v, k) => { if (k !== 'set-cookie') hs.push([k, v]); });
      const sc = (r.headers.getSetCookie ? r.headers.getSetCookie() : []).map(s => s.split(';')[0]);
      if (req.cookies) sc.forEach(s => { const i = s.indexOf('='); cookies.push({ name: s.slice(0, i), value: s.slice(i + 1), domain: u.hostname }); });
      if (process.env.V) console.log('  [fetch]', req.method, req.url.slice(0, 120), r.status, buf.length);
      return { status: r.status, statusText: r.statusText, url: r.url, redirected: r.redirected, headers: hs, setCookies: sc, charset: null, body: toU8(buf) };
    })().then(resolve, e => reject(e && e.code ? { code: e.code, message: e.message } : { code: 'network', message: String(e && e.message || e) }));
  },
  upload: (r, p, res, rej) => rej({ code: 'unsupported', message: 'harness' }),
  filesPick: (t, res, rej) => rej({ code: 'unsupported', message: 'harness' }),
  filesDescribe: (h, res, rej) => rej({ code: 'unsupported', message: 'harness' }),
  filesRead: (h, o, l, res, rej) => rej({ code: 'unsupported', message: 'harness' }),
  ui: (op, a, res, rej) => rej({ code: 'unsupported', message: 'harness ui ' + op }),
  page: (id, op, a, res, rej) => rej({ code: 'unsupported', message: 'harness' }),
  toast: (t) => console.log('  [toast]', t),
  sourceRegistered: (id) => registered.push(id),
  sourceChanged: (id) => {},
};
const registered = [];
ctx.__native = N;
vm.runInContext(PRELUDE, ctx, { filename: 'prelude.js' });
vm.runInContext(fs.readFileSync(path.join(dir, manifest.main), 'utf8'), ctx, { filename: manifest.main });
vm.runInContext(POSTLUDE, ctx);
function invoke(id, cap, member, args, timeout = 25000) {
  return new Promise((res, rej) => {
    const t = setTimeout(() => rej({ code: 'timeout' }), timeout);
    ctx.__coda_invoke(id, cap, member, JSON.stringify(args), (ok, payload) => { clearTimeout(t); ok ? res(JSON.parse(payload)) : rej(JSON.parse(payload)); });
  });
}
// `node harness.js <dir> probe`: calls the browsing members a home page uses,
// without any login, and prints what each returns.
function summarize(v) {
  if (Array.isArray(v)) return `array(${v.length}) ` + v.slice(0, 2).map(x => JSON.stringify(x && (x.song || x)).slice(0, 140)).join(' | ');
  if (v && typeof v === 'object') return '{' + Object.entries(v).map(([k, x]) => k + ':' + (Array.isArray(x) ? `[${x.length}]` : typeof x === 'object' && x ? '{..}' : JSON.stringify(x))).join(', ').slice(0, 300) + '}';
  return JSON.stringify(v);
}
async function call(id, cap, m, args) {
  const t = Date.now();
  try { const v = await invoke(id, cap, m, args, 25000); console.log(`  OK  ${cap}.${m} (${Date.now() - t}ms): ${summarize(v)}`); return v; }
  catch (e) { console.log(`  ERR ${cap}.${m}: ${JSON.stringify(e).slice(0, 200)}`); return null; }
}
async function probe() {
  for (const id of registered) {
    const d = JSON.parse(ctx.__coda_describe(id));
    for (const [cap, v] of Object.entries(d.caps)) console.log(` ${cap}: fns=${v.functions.join(',')} consts=${JSON.stringify(v.constants).slice(0, 600)}`);
    const has = (c, m) => d.caps[c] && d.caps[c].functions.includes(m);
    const plan = [
      ['coda.home@1', 'getHomeFeed', [false]], ['coda.home@1', 'getHomeSongs', [0]], ['coda.home@1', 'getListeningScenes', []],
      ['recommendations@1', 'getDailySongs', []], ['recommendations@1', 'getRecommendedSongs', []], ['recommendations@1', 'getPersonalFm', []],
      ['recommendations@1', 'getRecommendedCollections', [12]],
      ['explore@1', 'getShelves', []],
      ['coda.charts@1', 'getToplists', []],
      ['coda.browse@1', 'getNewAlbums', [12, 0]], ['coda.browse@1', 'getTopArtists', [12]], ['coda.browse@1', 'getDailyCollections', []],
      ['coda.browse@1', 'getRadarPlaylists', []], ['coda.browse@1', 'getCategoryPlaylists', ['全部', 'hot', 12, 0]],
      ['coda.browse@1', 'getHighQualityPlaylists', ['全部', 12, 0]],
      ['library@1', 'getUserPlaylists', []], ['library@1', 'getLikedSongs', []],
    ];
    const got = {};
    for (const [c, m, a] of plan) if (has(c, m)) got[c + '.' + m] = await call(id, c, m, a);
    const shelves = got['explore@1.getShelves'] || (d.caps['explore@1'] && d.caps['explore@1'].constants.shelves) || [];
    if (shelves[0] && has('explore@1', 'getSectionItems')) await call(id, 'explore@1', 'getSectionItems', [shelves[0].id, 0, 6]);
    const charts = got['coda.charts@1.getToplists'];
    if (charts && charts[0]) {
      if (has('coda.charts@1', 'getToplistPreview')) await call(id, 'coda.charts@1', 'getToplistPreview', [charts[0]]);
      if (has('catalog@1', 'getPlaylistDetail')) await call(id, 'catalog@1', 'getPlaylistDetail', [charts[0]]);
    }
    const lists = got['recommendations@1.getRecommendedCollections'] || [];
    if (lists[0] && has('catalog@1', 'getPlaylistDetail')) await call(id, 'catalog@1', 'getPlaylistDetail', [lists[0]]);
    const albums = got['coda.browse@1.getNewAlbums'] || [];
    if (albums[0] && has('catalog@1', 'getAlbumDetail')) await call(id, 'catalog@1', 'getAlbumDetail', [albums[0]]);
    let song = null, artist = null;
    if (has('search@1', 'searchSongs')) { const p = await call(id, 'search@1', 'searchSongs', ['周杰伦', 3, 0]); song = p && p.items && p.items[0]; }
    if (has('search@1', 'searchArtists')) { const p = await call(id, 'search@1', 'searchArtists', ['周杰伦', 3, 0]); artist = p && p.items && p.items[0]; }
    if (has('search@1', 'searchAlbums')) await call(id, 'search@1', 'searchAlbums', ['范特西', 3, 0]);
    if (has('search@1', 'searchPlaylists')) await call(id, 'search@1', 'searchPlaylists', ['华语', 3, 0]);
    if (artist) {
      if (has('catalog@1', 'getArtistDetail')) await call(id, 'catalog@1', 'getArtistDetail', [artist]);
      if (has('catalog@1', 'getArtistAlbums')) await call(id, 'catalog@1', 'getArtistAlbums', [artist, 6, 0]);
      if (has('catalog@1', 'getArtistTracks')) await call(id, 'catalog@1', 'getArtistTracks', [artist, 6, 0]);
    }
    if (song && has('coda.comments@1', 'getComments')) await call(id, 'coda.comments@1', 'getComments', [song, 'hot', 0, 5]);
  }
}
(async () => {
  const t0 = Date.now();
  await new Promise((res, rej) => ctx.__coda_activate((ok, p) => ok ? res() : rej(JSON.parse(p))));
  console.log(`activate ok in ${Date.now() - t0}ms; registered ${registered}`);
  if (process.argv[3] === 'probe') { await probe(); process.exit(0); }
  if (process.argv[3] === 'eval') { const id = registered[0]; const f = new Function('invoke', 'id', 'return (async () => {' + process.argv[4] + '})()'); try { console.log(JSON.stringify(await f(invoke, id), null, 1).slice(0, +(process.env.MAX || 4000))); } catch (e) { console.log('ERR', JSON.stringify(e)); } process.exit(0); }
  for (const id of registered) {
    const d = JSON.parse(ctx.__coda_describe(id));
    console.log(' caps:', Object.entries(d.caps).map(([k, v]) => `${k}(${v.functions.length})`).join(' '));
    const q = process.argv[3];
    if (!q) continue;
    try {
      const page = await invoke(id, 'search@1', 'searchSongs', [q, 5, 0]);
      const items = page.items || [];
      console.log(` search: ${items.length} hasMore=${page.hasMore}`);
      items.slice(0, 3).forEach(s => console.log('   -', s.id, s.title, '|', Array.isArray(s.artists) ? s.artists.map(a => a.name || a).join('/') : s.artists, '|', s.durationMs, s.fee));
      if (items[0] && d.caps['playback.audio@1']) {
        const cap = d.caps['playback.audio@1'].constants;
        console.log('  playback consts', JSON.stringify(cap));
        try { const a = await invoke(id, 'playback.audio@1', 'getAudioSource', [items[0], 'exhigh'], 30000); console.log('  audio:', JSON.stringify(a).slice(0, 300)); } catch (e) { console.log('  audio err:', JSON.stringify(e).slice(0, 300)); }
      }
      if (items[0] && d.caps['lyrics@1']) {
        try { const l = await invoke(id, 'lyrics@1', 'getLyrics', [items[0]]); console.log('  lyrics keys:', Object.keys(l), JSON.stringify(l).slice(0, 260)); } catch (e) { console.log('  lyrics err:', JSON.stringify(e).slice(0, 200)); }
      }
    } catch (e) { console.log('  search err:', JSON.stringify(e).slice(0, 300)); }
  }
  const warns = logs.filter(l => l.startsWith('warn') || l.startsWith('error'));
  if (warns.length) console.log(' warn/error logs:', warns.slice(0, 5).map(s => s.slice(0, 160)));
  process.exit(0);
})().catch(e => { console.log('FAILED', JSON.stringify(e) || e); process.exit(1); });
