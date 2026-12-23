import Foundation

/// JavaScript evaluated before an LX custom source script: a small Node-style
/// `Buffer`, timers, `console`, and `globalThis.lx` (version, env,
/// currentScriptInfo, EVENT_NAMES, request, on, send, utils) bridged to
/// `__lxNative` (installed by LXRuntime).
enum LXPrelude {
    static let source = #"""
(function () {
  'use strict';
  const native = globalThis.__lxNative;

  // ---------- Buffer ----------
  const B64 = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
  const B64MAP = {};
  for (let i = 0; i < B64.length; i++) B64MAP[B64[i]] = i;
  B64MAP['-'] = 62; B64MAP['_'] = 63;

  function bytesToBase64(bytes) {
    let out = '';
    let i = 0;
    for (; i + 2 < bytes.length; i += 3) {
      const n = (bytes[i] << 16) | (bytes[i + 1] << 8) | bytes[i + 2];
      out += B64[(n >> 18) & 63] + B64[(n >> 12) & 63] + B64[(n >> 6) & 63] + B64[n & 63];
    }
    const rest = bytes.length - i;
    if (rest === 1) {
      const n = bytes[i] << 16;
      out += B64[(n >> 18) & 63] + B64[(n >> 12) & 63] + '==';
    } else if (rest === 2) {
      const n = (bytes[i] << 16) | (bytes[i + 1] << 8);
      out += B64[(n >> 18) & 63] + B64[(n >> 12) & 63] + B64[(n >> 6) & 63] + '=';
    }
    return out;
  }

  function base64ToBytes(text) {
    const clean = String(text).replace(/[^A-Za-z0-9+/\-_]/g, '');
    const out = [];
    let buf = 0, bits = 0;
    for (let i = 0; i < clean.length; i++) {
      buf = (buf << 6) | B64MAP[clean[i]];
      bits += 6;
      if (bits >= 8) { bits -= 8; out.push((buf >> bits) & 255); }
    }
    return out;
  }

  function utf8Encode(str) {
    const out = [];
    for (let i = 0; i < str.length; i++) {
      let c = str.charCodeAt(i);
      if (c >= 0xd800 && c < 0xdc00 && i + 1 < str.length) {
        const d = str.charCodeAt(i + 1);
        if (d >= 0xdc00 && d < 0xe000) { c = 0x10000 + ((c - 0xd800) << 10) + (d - 0xdc00); i++; }
      }
      if (c < 0x80) out.push(c);
      else if (c < 0x800) out.push(0xc0 | (c >> 6), 0x80 | (c & 63));
      else if (c < 0x10000) out.push(0xe0 | (c >> 12), 0x80 | ((c >> 6) & 63), 0x80 | (c & 63));
      else out.push(0xf0 | (c >> 18), 0x80 | ((c >> 12) & 63), 0x80 | ((c >> 6) & 63), 0x80 | (c & 63));
    }
    return out;
  }

  function utf8Decode(bytes) {
    let out = '';
    for (let i = 0; i < bytes.length;) {
      const b = bytes[i++];
      let c;
      if (b < 0x80) c = b;
      else if (b >= 0xf0) { c = ((b & 7) << 18) | ((bytes[i++] & 63) << 12) | ((bytes[i++] & 63) << 6) | (bytes[i++] & 63); }
      else if (b >= 0xe0) { c = ((b & 15) << 12) | ((bytes[i++] & 63) << 6) | (bytes[i++] & 63); }
      else if (b >= 0xc0) { c = ((b & 31) << 6) | (bytes[i++] & 63); }
      else c = 0xfffd;
      if (c > 0xffff) { c -= 0x10000; out += String.fromCharCode(0xd800 + (c >> 10), 0xdc00 + (c & 1023)); }
      else out += String.fromCharCode(c);
    }
    return out;
  }

  class Buffer extends Uint8Array {
    static from(value, encoding) {
      if (typeof value === 'string') {
        const enc = String(encoding || 'utf8').toLowerCase();
        let bytes;
        if (enc === 'hex') {
          bytes = [];
          for (let i = 0; i + 1 < value.length; i += 2) bytes.push(parseInt(value.substr(i, 2), 16));
        } else if (enc === 'base64' || enc === 'base64url') {
          bytes = base64ToBytes(value);
        } else if (enc === 'binary' || enc === 'latin1' || enc === 'ascii') {
          bytes = [];
          for (let i = 0; i < value.length; i++) bytes.push(value.charCodeAt(i) & 255);
        } else if (enc === 'ucs2' || enc === 'utf16le' || enc === 'ucs-2' || enc === 'utf-16le') {
          bytes = [];
          for (let i = 0; i < value.length; i++) { const c = value.charCodeAt(i); bytes.push(c & 255, c >> 8); }
        } else {
          bytes = utf8Encode(value);
        }
        const b = new Buffer(bytes.length);
        b.set(bytes);
        return b;
      }
      if (value instanceof ArrayBuffer) return new Buffer(value.slice(0));
      if (ArrayBuffer.isView(value) || Array.isArray(value)) {
        const b = new Buffer(value.length);
        b.set(value);
        return b;
      }
      if (value && value.type === 'Buffer' && Array.isArray(value.data)) return Buffer.from(value.data);
      throw new TypeError('Buffer.from: unsupported value');
    }
    static alloc(size, fill) {
      const b = new Buffer(size);
      if (fill !== undefined) b.fill(typeof fill === 'number' ? fill : (Buffer.from(String(fill))[0] || 0));
      return b;
    }
    static allocUnsafe(size) { return new Buffer(size); }
    static isBuffer(v) { return v instanceof Buffer; }
    static byteLength(v, enc) { return typeof v === 'string' ? Buffer.from(v, enc).length : v.byteLength; }
    static concat(list, total) {
      const length = total !== undefined ? total : list.reduce((n, b) => n + b.length, 0);
      const out = new Buffer(length);
      let offset = 0;
      for (const b of list) {
        if (offset >= length) break;
        const part = b.length + offset > length ? b.subarray(0, length - offset) : b;
        out.set(part, offset);
        offset += part.length;
      }
      return out;
    }
    toString(encoding, start, end) {
      const bytes = (start !== undefined || end !== undefined) ? this.subarray(start || 0, end === undefined ? this.length : end) : this;
      const enc = String(encoding || 'utf8').toLowerCase();
      if (enc === 'hex') {
        let s = '';
        for (let i = 0; i < bytes.length; i++) s += (bytes[i] < 16 ? '0' : '') + bytes[i].toString(16);
        return s;
      }
      if (enc === 'base64') return bytesToBase64(bytes);
      if (enc === 'base64url') return bytesToBase64(bytes).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
      if (enc === 'binary' || enc === 'latin1' || enc === 'ascii') {
        let s = '';
        for (let i = 0; i < bytes.length; i++) s += String.fromCharCode(bytes[i]);
        return s;
      }
      return utf8Decode(bytes);
    }
    toJSON() { return { type: 'Buffer', data: Array.from(this) }; }
    equals(other) {
      if (!other || other.length !== this.length) return false;
      for (let i = 0; i < this.length; i++) if (this[i] !== other[i]) return false;
      return true;
    }
    write(string, offset) {
      const b = Buffer.from(string);
      this.set(b.subarray(0, this.length - (offset || 0)), offset || 0);
      return Math.min(b.length, this.length - (offset || 0));
    }
    readUInt32BE(o) { o = o || 0; return ((this[o] << 24) >>> 0) + (this[o + 1] << 16) + (this[o + 2] << 8) + this[o + 3]; }
    readUInt32LE(o) { o = o || 0; return ((this[o + 3] << 24) >>> 0) + (this[o + 2] << 16) + (this[o + 1] << 8) + this[o]; }
  }
  globalThis.Buffer = Buffer;

  const toB64 = (v) => {
    if (v === undefined || v === null) return '';
    if (typeof v === 'string') return bytesToBase64(utf8Encode(v));
    return bytesToBase64(Buffer.from(v));
  };

  if (typeof globalThis.btoa !== 'function') {
    globalThis.btoa = (s) => bytesToBase64(Buffer.from(String(s), 'binary'));
    globalThis.atob = (s) => Buffer.from(String(s), 'base64').toString('binary');
  }

  // ---------- console / timers ----------
  const fmt = (args) => args.map((a) => {
    if (typeof a === 'string') return a;
    if (a instanceof Error) return a.message + (a.stack ? '\n' + a.stack : '');
    try { return JSON.stringify(a); } catch (e) { return String(a); }
  }).join(' ');
  globalThis.console = {
    log: (...a) => native.log('info', fmt(a)),
    info: (...a) => native.log('info', fmt(a)),
    debug: (...a) => native.log('debug', fmt(a)),
    warn: (...a) => native.log('warn', fmt(a)),
    error: (...a) => native.log('error', fmt(a)),
    group: () => {}, groupEnd: () => {}, time: () => {}, timeEnd: () => {},
  };

  let timerSeq = 0;
  const timers = {};
  globalThis.__lx_timer = (id) => {
    const t = timers[id];
    if (!t) return;
    if (!t.repeat) delete timers[id];
    try { t.fn.apply(null, t.args); } catch (e) { native.log('error', 'timer: ' + (e && e.message || e)); }
  };
  globalThis.setTimeout = (fn, ms, ...args) => {
    const id = ++timerSeq;
    timers[id] = { fn: typeof fn === 'function' ? fn : () => {}, args, repeat: false };
    native.setTimer(id, Math.max(0, Number(ms) || 0), false);
    return id;
  };
  globalThis.setInterval = (fn, ms, ...args) => {
    const id = ++timerSeq;
    timers[id] = { fn: typeof fn === 'function' ? fn : () => {}, args, repeat: true };
    native.setTimer(id, Math.max(10, Number(ms) || 0), true);
    return id;
  };
  globalThis.clearTimeout = globalThis.clearInterval = (id) => {
    if (timers[id]) { delete timers[id]; native.clearTimer(id); }
  };

  // ---------- lx ----------
  const EVENT_NAMES = Object.freeze({ request: 'request', inited: 'inited', updateAlert: 'updateAlert' });
  const handlers = {};
  let requestSeq = 0;
  const pendingRequests = {};

  function request(url, options, callback) {
    if (typeof options === 'function') { callback = options; options = {}; }
    options = options || {};
    const id = ++requestSeq;
    pendingRequests[id] = typeof callback === 'function' ? callback : () => {};
    let opts = '{}';
    try {
      const copy = Object.assign({}, options);
      if (copy.body && typeof copy.body === 'object' && ArrayBuffer.isView(copy.body)) copy.body = Buffer.from(copy.body).toString('utf8');
      opts = JSON.stringify(copy);
    } catch (e) { opts = '{}'; }
    native.request(id, String(url), opts);
    return () => {
      if (pendingRequests[id]) { delete pendingRequests[id]; native.cancel(id); }
    };
  }

  globalThis.__lx_response = (id, error, respJSON, rawB64) => {
    const cb = pendingRequests[id];
    if (!cb) return;
    delete pendingRequests[id];
    if (error) {
      try { cb(new Error(error), null, null); } catch (e) { native.log('error', 'request callback: ' + (e && e.message || e)); }
      return;
    }
    const resp = JSON.parse(respJSON);
    resp.raw = Buffer.from(rawB64 || '', 'base64');
    resp.bytes = resp.raw.length;
    try { cb(null, resp, resp.body); } catch (e) { native.log('error', 'request callback: ' + (e && e.message || e)); }
  };

  function on(name, handler) {
    if (name !== EVENT_NAMES.request) return Promise.reject(new Error('The event is not supported: ' + name));
    if (typeof handler !== 'function') return Promise.reject(new Error('handler must be a function'));
    handlers[name] = handler;
    return Promise.resolve();
  }

  function send(name, data) {
    let payload = 'null';
    try { payload = JSON.stringify(data === undefined ? null : data); } catch (e) { payload = 'null'; }
    const error = native.send(String(name), payload);
    if (error) return Promise.reject(new Error(error));
    return Promise.resolve();
  }

  globalThis.__lx_dispatch = (callID, payloadJSON) => {
    const done = (ok, value) => {
      if (ok) {
        let text = 'null';
        try { text = JSON.stringify(value === undefined ? null : value); } catch (e) { text = JSON.stringify(String(value)); }
        native.done(callID, true, text);
      } else {
        native.done(callID, false, String((value && value.message) || value || '未知错误'));
      }
    };
    const handler = handlers[EVENT_NAMES.request];
    if (!handler) return done(false, '脚本没有注册 request 事件');
    let result;
    try { result = handler(JSON.parse(payloadJSON)); } catch (e) { return done(false, e); }
    if (!result || typeof result.then !== 'function') return done(false, 'request 事件没有返回 Promise');
    result.then((v) => done(true, v), (e) => done(false, e));
  };

  const info = JSON.parse(native.scriptInfo());
  const utils = {
    buffer: {
      from: (...a) => Buffer.from(...a),
      bufToString: (buf, format) => Buffer.from(buf).toString(format),
    },
    crypto: {
      md5: (str) => native.md5(toB64(str)),
      aesEncrypt: (buffer, mode, key, iv) => Buffer.from(native.aes(toB64(buffer), String(mode || ''), toB64(key), toB64(iv)), 'base64'),
      rsaEncrypt: (buffer, key) => Buffer.from(native.rsa(toB64(buffer), String(key)), 'base64'),
      randomBytes: (size) => native.randomHex(Number(size) || 0),
    },
    zlib: {
      inflate: (buf) => new Promise((resolve, reject) => {
        const r = native.inflate(toB64(buf));
        if (r === null || r === undefined) reject(new Error('inflate failed')); else resolve(Buffer.from(r, 'base64'));
      }),
      deflate: (buf) => new Promise((resolve, reject) => {
        const r = native.deflate(toB64(buf));
        if (r === null || r === undefined) reject(new Error('deflate failed')); else resolve(Buffer.from(r, 'base64'));
      }),
    },
  };

  globalThis.lx = {
    version: '2.0.0',
    env: 'mobile',
    currentScriptInfo: info,
    EVENT_NAMES,
    request,
    on,
    send,
    utils,
  };
})();
"""#
}
