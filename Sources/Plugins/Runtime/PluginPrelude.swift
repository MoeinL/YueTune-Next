import Foundation

/// JavaScript that runs before every plugin: the Web-ish globals the SDK
/// promises (`URL`, `URLSearchParams`, `Headers`, `TextEncoder`,
/// `TextDecoder`, timers, `atob`/`btoa`, `console`, `fetch`) and the `coda`
/// host object, built on the native bridge `__native`.
enum PluginPrelude {
    static let source: String = #"""
(function () {
  'use strict';
  var N = globalThis.__native;
  var M = JSON.parse(N.manifestJSON);
  var INFO = JSON.parse(N.infoJSON);
  try { delete globalThis.__native; } catch (e) { globalThis.__native = undefined; }

  // ---------------------------------------------------------------- errors
  function mkErr(code, message, details) {
    var e = new Error(message || code);
    e.name = 'SourceError';
    e.code = String(code);
    if (details !== undefined) e.details = details;
    return e;
  }
  globalThis.__coda_mkErr = mkErr;
  function errJSON(e) {
    if (e && typeof e === 'object') {
      var out = { code: e.code ? String(e.code) : 'script', message: e.message != null ? String(e.message) : String(e) };
      if (!e.code && e.stack) out.stack = String(e.stack).slice(0, 2000);
      if (e.details !== undefined) { try { out.details = JSON.parse(JSON.stringify(e.details)); } catch (x) {} }
      return JSON.stringify(out);
    }
    return JSON.stringify({ code: 'script', message: String(e) });
  }
  globalThis.__coda_errJSON = errJSON;

  function perm(p) {
    if (M.permissions.indexOf(p) < 0) throw mkErr('permission-denied', '插件没有在 plugin.json 中声明 ' + p + ' 权限');
  }
  function asyncPerm(p, fn) {
    return function () {
      try { perm(p); } catch (e) { return Promise.reject(e); }
      return fn.apply(this, arguments);
    };
  }
  function call(fn) {
    return new Promise(function (resolve, reject) {
      try {
        fn(resolve, function (e) { reject(typeof e === 'string' ? mkErr('script', e) : (e && e.code ? mkErr(e.code, e.message, e.details) : e)); });
      } catch (e) { reject(e); }
    });
  }

  // ---------------------------------------------------------------- console / log
  function fmt(args) {
    var parts = [];
    for (var i = 0; i < args.length; i++) {
      var a = args[i];
      if (typeof a === 'string') parts.push(a);
      else if (a instanceof Error) parts.push((a.code ? '[' + a.code + '] ' : '') + a.message);
      else if (a === undefined) parts.push('undefined');
      else { try { parts.push(JSON.stringify(a)); } catch (e) { parts.push(String(a)); } }
    }
    return parts.join(' ');
  }
  var log = {
    debug: function () { N.log('debug', fmt(arguments)); },
    info: function () { N.log('info', fmt(arguments)); },
    warn: function () { N.log('warn', fmt(arguments)); },
    error: function () { N.log('error', fmt(arguments)); }
  };
  globalThis.console = {
    log: log.debug, debug: log.debug, info: log.info, warn: log.warn, error: log.error,
    trace: log.debug, assert: function (c) { if (!c) log.error.apply(null, Array.prototype.slice.call(arguments, 1)); },
    time: function () {}, timeEnd: function () {}, group: function () {}, groupEnd: function () {}, table: log.debug, dir: log.debug
  };

  // ---------------------------------------------------------------- timers
  var timers = new Map();
  var nextTimer = 1;
  function addTimer(fn, ms, args, repeat) {
    var id = nextTimer++;
    var delay = Math.max(0, Number(ms) || 0);
    timers.set(id, { fn: fn, args: args, interval: repeat ? Math.max(4, delay) : 0 });
    N.timer(id, repeat ? Math.max(4, delay) : delay);
    return id;
  }
  globalThis.setTimeout = function (fn, ms) { return addTimer(fn, ms, Array.prototype.slice.call(arguments, 2), false); };
  globalThis.setInterval = function (fn, ms) { return addTimer(fn, ms, Array.prototype.slice.call(arguments, 2), true); };
  globalThis.clearTimeout = globalThis.clearInterval = function (id) { timers.delete(id); };
  globalThis.setImmediate = function (fn) { return addTimer(fn, 0, Array.prototype.slice.call(arguments, 1), false); };
  globalThis.queueMicrotask = function (fn) { Promise.resolve().then(fn); };
  globalThis.__coda_fire = function (id) {
    var t = timers.get(id);
    if (!t) return;
    if (t.interval) N.timer(id, t.interval); else timers.delete(id);
    try { if (typeof t.fn === 'function') t.fn.apply(null, t.args); } catch (e) { log.error('timer:', e); }
  };

  // ---------------------------------------------------------------- bytes
  function isBytes(v) { return v instanceof Uint8Array; }
  globalThis.atob = function (s) { return N.latin1Decode(N.base64Decode(String(s))); };
  globalThis.btoa = function (s) {
    s = String(s);
    for (var i = 0; i < s.length; i++) if (s.charCodeAt(i) > 255) throw new Error('btoa: 字符超出 Latin-1 范围');
    return N.base64Encode(N.latin1Encode(s), false);
  };
  function TextEncoder() {}
  TextEncoder.prototype.encoding = 'utf-8';
  TextEncoder.prototype.encode = function (s) { return N.utf8Encode(s === undefined ? '' : String(s)); };
  TextEncoder.prototype.encodeInto = function (s, dest) {
    var b = N.utf8Encode(String(s)); var n = Math.min(b.length, dest.length); dest.set(b.subarray(0, n));
    return { read: s.length, written: n };
  };
  globalThis.TextEncoder = TextEncoder;
  function TextDecoder(label, options) {
    this.encoding = String(label || 'utf-8').toLowerCase();
    this.fatal = !!(options && options.fatal);
    this.ignoreBOM = !!(options && options.ignoreBOM);
  }
  TextDecoder.prototype.decode = function (input) {
    if (input === undefined || input === null) return '';
    return N.decodeText(input, this.encoding, this.fatal);
  };
  globalThis.TextDecoder = TextDecoder;
  globalThis.structuredClone = function (v) { return v === undefined ? undefined : JSON.parse(JSON.stringify(v)); };

  // ---------------------------------------------------------------- URLSearchParams
  function encodeParam(s) {
    return encodeURIComponent(s).replace(/%20/g, '+').replace(/[!'()~]/g, function (c) {
      return '%' + c.charCodeAt(0).toString(16).toUpperCase();
    });
  }
  function decodeParam(s) {
    s = s.replace(/\+/g, ' ');
    try { return decodeURIComponent(s); } catch (e) { return s; }
  }
  function URLSearchParams(init) {
    this._list = [];
    this._url = null;
    if (init === undefined || init === null) return;
    if (init instanceof URLSearchParams) { this._list = init._list.map(function (p) { return [p[0], p[1]]; }); return; }
    if (typeof init === 'string') { this._parse(init); return; }
    if (typeof init === 'object') {
      if (typeof init[Symbol.iterator] === 'function') {
        var self = this;
        Array.from(init).forEach(function (p) { self._list.push([String(p[0]), String(p[1])]); });
      } else {
        for (var k in init) if (Object.prototype.hasOwnProperty.call(init, k)) {
          var v = init[k];
          if (v === undefined) continue;
          this._list.push([k, String(v)]);
        }
      }
    }
  }
  URLSearchParams.prototype._parse = function (s) {
    this._list = [];
    if (s.charAt(0) === '?') s = s.slice(1);
    var self = this;
    s.split('&').forEach(function (part) {
      if (!part) return;
      var i = part.indexOf('=');
      if (i < 0) self._list.push([decodeParam(part), '']);
      else self._list.push([decodeParam(part.slice(0, i)), decodeParam(part.slice(i + 1))]);
    });
  };
  URLSearchParams.prototype._update = function () { if (this._url) this._url._setSearchFromParams(this.toString()); };
  URLSearchParams.prototype.append = function (k, v) { this._list.push([String(k), String(v)]); this._update(); };
  URLSearchParams.prototype['delete'] = function (k) { k = String(k); this._list = this._list.filter(function (p) { return p[0] !== k; }); this._update(); };
  URLSearchParams.prototype.get = function (k) { k = String(k); for (var i = 0; i < this._list.length; i++) if (this._list[i][0] === k) return this._list[i][1]; return null; };
  URLSearchParams.prototype.getAll = function (k) { k = String(k); return this._list.filter(function (p) { return p[0] === k; }).map(function (p) { return p[1]; }); };
  URLSearchParams.prototype.has = function (k) { return this.get(k) !== null; };
  URLSearchParams.prototype.set = function (k, v) {
    k = String(k); v = String(v);
    var found = false;
    this._list = this._list.filter(function (p) {
      if (p[0] !== k) return true;
      if (found) return false;
      found = true; p[1] = v; return true;
    });
    if (!found) this._list.push([k, v]);
    this._update();
  };
  URLSearchParams.prototype.sort = function () { this._list.sort(function (a, b) { return a[0] < b[0] ? -1 : a[0] > b[0] ? 1 : 0; }); this._update(); };
  URLSearchParams.prototype.forEach = function (cb, thisArg) { var self = this; this._list.slice().forEach(function (p) { cb.call(thisArg, p[1], p[0], self); }); };
  URLSearchParams.prototype.keys = function () { return this._list.map(function (p) { return p[0]; })[Symbol.iterator](); };
  URLSearchParams.prototype.values = function () { return this._list.map(function (p) { return p[1]; })[Symbol.iterator](); };
  URLSearchParams.prototype.entries = function () { return this._list.map(function (p) { return [p[0], p[1]]; })[Symbol.iterator](); };
  URLSearchParams.prototype[Symbol.iterator] = URLSearchParams.prototype.entries;
  URLSearchParams.prototype.toString = function () { return this._list.map(function (p) { return encodeParam(p[0]) + '=' + encodeParam(p[1]); }).join('&'); };
  Object.defineProperty(URLSearchParams.prototype, 'size', { get: function () { return this._list.length; } });
  globalThis.URLSearchParams = URLSearchParams;

  // ---------------------------------------------------------------- URL
  var DEFAULT_PORTS = { 'http:': '80', 'https:': '443', 'ws:': '80', 'wss:': '443', 'ftp:': '21' };
  function encodePart(s, extra) {
    return String(s).replace(extra || /[^A-Za-z0-9\-._~!$&'()*+,;=:@\/%?#\[\]]/g, function (c) {
      return encodeURIComponent(c);
    }).replace(/%(?![0-9A-Fa-f]{2})/g, '%25');
  }
  function removeDots(path) {
    var out = [];
    var parts = path.split('/');
    for (var i = 0; i < parts.length; i++) {
      var p = parts[i];
      if (p === '..') { if (out.length > 1) out.pop(); if (i === parts.length - 1) out.push(''); }
      else if (p === '.') { if (i === parts.length - 1) out.push(''); }
      else out.push(p);
    }
    var r = out.join('/');
    if (path.charAt(0) === '/' && r.charAt(0) !== '/') r = '/' + r;
    return r;
  }
  var URL_RE = /^([a-zA-Z][a-zA-Z0-9+.\-]*:)?(\/\/([^\/?#]*))?([^?#]*)(\?[^#]*)?(#[\s\S]*)?$/;
  function URL(input, base) {
    input = String(input).trim();
    var m = URL_RE.exec(input);
    if (!m) throw new TypeError('Invalid URL: ' + input);
    var protocol = m[1], authority = m[2] !== undefined ? m[3] : undefined, path = m[4] || '', search = m[5] || '', hash = m[6] || '';
    if (!protocol) {
      if (base === undefined) throw new TypeError('Invalid URL: ' + input);
      var b = base instanceof URL ? base : new URL(String(base));
      protocol = b.protocol;
      if (authority === undefined) {
        authority = b.host;
        if (b.username) authority = b.username + (b.password ? ':' + b.password : '') + '@' + authority;
        if (!path) { path = b.pathname; if (!search) search = b.search; }
        else if (path.charAt(0) !== '/') {
          var dir = b.pathname.slice(0, b.pathname.lastIndexOf('/') + 1);
          path = dir + path;
        }
      }
    }
    this._protocol = protocol.toLowerCase();
    var special = DEFAULT_PORTS[this._protocol] !== undefined;
    var userinfo = '', hostport = authority || '';
    var at = hostport.lastIndexOf('@');
    if (at >= 0) { userinfo = hostport.slice(0, at); hostport = hostport.slice(at + 1); }
    var ci = userinfo.indexOf(':');
    this._username = ci >= 0 ? userinfo.slice(0, ci) : userinfo;
    this._password = ci >= 0 ? userinfo.slice(ci + 1) : '';
    var hm = /^(\[[^\]]*\]|[^:]*)(?::(\d*))?$/.exec(hostport);
    this._hostname = hm ? hm[1].toLowerCase() : hostport.toLowerCase();
    this._port = hm && hm[2] ? hm[2] : '';
    if (this._port && DEFAULT_PORTS[this._protocol] === this._port) this._port = '';
    if (special && authority !== undefined && !this._hostname) throw new TypeError('Invalid URL: ' + input);
    if (special && !path) path = '/';
    this._pathname = special || path.charAt(0) === '/' ? encodePart(removeDots(path.replace(/\\/g, '/'))) : encodePart(path);
    this._search = search === '?' ? '' : encodePart(search, /[^A-Za-z0-9\-._~!$&'()*+,;=:@\/%?\[\]]/g);
    this._hash = hash === '#' ? '' : encodePart(hash, /[^A-Za-z0-9\-._~!$&'()*+,;=:@\/%?#\[\]]/g);
    this._params = new URLSearchParams(this._search);
    this._params._url = this;
  }
  URL.prototype._setSearchFromParams = function (s) { this._search = s ? '?' + s : ''; };
  function prop(name, get, set) { Object.defineProperty(URL.prototype, name, { get: get, set: set, enumerable: true }); }
  prop('protocol', function () { return this._protocol; }, function (v) { v = String(v); this._protocol = (v.slice(-1) === ':' ? v : v + ':').toLowerCase(); });
  prop('username', function () { return this._username; }, function (v) { this._username = String(v); });
  prop('password', function () { return this._password; }, function (v) { this._password = String(v); });
  prop('hostname', function () { return this._hostname; }, function (v) { this._hostname = String(v).toLowerCase(); });
  prop('port', function () { return this._port; }, function (v) { v = String(v); this._port = DEFAULT_PORTS[this._protocol] === v ? '' : v; });
  prop('host', function () { return this._hostname + (this._port ? ':' + this._port : ''); }, function (v) {
    var parts = String(v).split(':'); this._hostname = parts[0].toLowerCase(); this._port = parts[1] || '';
  });
  prop('origin', function () { return DEFAULT_PORTS[this._protocol] !== undefined ? this._protocol + '//' + this.host : 'null'; });
  prop('pathname', function () { return this._pathname; }, function (v) { v = String(v); this._pathname = encodePart(v.charAt(0) === '/' ? v : '/' + v); });
  prop('search', function () { return this._search; }, function (v) {
    v = String(v); if (v && v.charAt(0) !== '?') v = '?' + v; this._search = v === '?' ? '' : v; this._params._parse(this._search);
  });
  prop('searchParams', function () { return this._params; });
  prop('hash', function () { return this._hash; }, function (v) { v = String(v); if (v && v.charAt(0) !== '#') v = '#' + v; this._hash = v === '#' ? '' : v; });
  prop('href', function () {
    var auth = this._username ? this._username + (this._password ? ':' + this._password : '') + '@' : '';
    var slashes = (DEFAULT_PORTS[this._protocol] !== undefined || this._hostname) ? '//' : '';
    return this._protocol + slashes + auth + this.host + this._pathname + this._search + this._hash;
  }, function (v) { var u = new URL(String(v)); for (var k in u) if (k.charAt(0) === '_') this[k] = u[k]; this._params._url = this; });
  URL.prototype.toString = function () { return this.href; };
  URL.prototype.toJSON = function () { return this.href; };
  URL.canParse = function (u, b) { try { new URL(u, b); return true; } catch (e) { return false; } };
  globalThis.URL = URL;

  // ---------------------------------------------------------------- Headers
  function Headers(init) {
    this._map = {};
    if (!init) return;
    var self = this;
    if (init instanceof Headers) init.forEach(function (v, k) { self.append(k, v); });
    else if (Array.isArray(init)) init.forEach(function (p) { self.append(p[0], p[1]); });
    else if (typeof init === 'object') Object.keys(init).forEach(function (k) { if (init[k] !== undefined && init[k] !== null) self.append(k, init[k]); });
  }
  Headers.prototype.append = function (k, v) {
    var key = String(k).toLowerCase();
    var e = this._map[key];
    if (e) e.values.push(String(v)); else this._map[key] = { name: String(k), values: [String(v)] };
  };
  Headers.prototype.set = function (k, v) { this._map[String(k).toLowerCase()] = { name: String(k), values: [String(v)] }; };
  Headers.prototype.get = function (k) { var e = this._map[String(k).toLowerCase()]; return e ? e.values.join(', ') : null; };
  Headers.prototype.has = function (k) { return !!this._map[String(k).toLowerCase()]; };
  Headers.prototype['delete'] = function (k) { delete this._map[String(k).toLowerCase()]; };
  Headers.prototype.forEach = function (cb, thisArg) {
    var self = this;
    Object.keys(this._map).sort().forEach(function (k) { cb.call(thisArg, self._map[k].values.join(', '), k, self); });
  };
  Headers.prototype.getSetCookie = function () { var e = this._map['set-cookie']; return e ? e.values.slice() : []; };
  Headers.prototype.entries = function () { var out = []; this.forEach(function (v, k) { out.push([k, v]); }); return out[Symbol.iterator](); };
  Headers.prototype.keys = function () { return Object.keys(this._map).sort()[Symbol.iterator](); };
  Headers.prototype.values = function () { var out = []; this.forEach(function (v) { out.push(v); }); return out[Symbol.iterator](); };
  Headers.prototype[Symbol.iterator] = Headers.prototype.entries;
  Headers.prototype._pairs = function () {
    var out = [], self = this;
    Object.keys(this._map).forEach(function (k) { self._map[k].values.forEach(function (v) { out.push([self._map[k].name, v]); }); });
    return out;
  };
  globalThis.Headers = Headers;

  // ---------------------------------------------------------------- coda.net
  function headerPairs(h) {
    if (!h) return [];
    if (h instanceof Headers) return h._pairs();
    if (Array.isArray(h)) return h.map(function (p) { return [String(p[0]), String(p[1])]; });
    var out = [];
    Object.keys(h).forEach(function (k) { if (h[k] !== undefined && h[k] !== null) out.push([k, String(h[k])]); });
    return out;
  }
  function hasHeader(pairs, name) { name = name.toLowerCase(); return pairs.some(function (p) { return p[0].toLowerCase() === name; }); }
  function charsetOf(headers) {
    var ct = headers.get('content-type') || '';
    var m = /charset\s*=\s*"?([^";\s]+)/i.exec(ct);
    return m ? m[1] : null;
  }
  function makeResponse(r, body) {
    var headers = new Headers();
    r.headers.forEach(function (p) { if (p[0] !== 'set-cookie') headers.append(p[0], p[1]); });
    var cookies = r.setCookies.slice();
    cookies.forEach(function (c) { headers.append('set-cookie', c); });
    headers.getSetCookie = function () { return cookies.slice(); };
    var charset = charsetOf(headers) || r.charset;
    var res = {
      status: r.status, statusText: r.statusText, ok: r.status >= 200 && r.status < 300,
      url: r.url, redirected: r.redirected, headers: headers, type: 'basic', bodyUsed: false,
      bytes: function () { return Promise.resolve(new Uint8Array(body)); },
      arrayBuffer: function () { return Promise.resolve(body.buffer.slice(body.byteOffset, body.byteOffset + body.byteLength)); },
      text: function () {
        try { return Promise.resolve(N.decodeText(body, charset || 'utf-8', false)); } catch (e) { return Promise.reject(e); }
      },
      json: function () {
        return res.text().then(function (t) {
          try { return JSON.parse(t); } catch (e) { throw mkErr('script', '响应不是合法的 JSON'); }
        });
      },
      blob: function () { return Promise.reject(mkErr('unsupported', '没有 Blob')); },
      clone: function () { return makeResponse(r, body); }
    };
    return res;
  }
  function buildRequest(input, init) {
    init = init || {};
    var url = typeof input === 'string' ? input : (input && input.href) ? input.href : (input && input.url) ? input.url : String(input);
    if (init.query) {
      var q = init.query instanceof URLSearchParams ? init.query.toString() : new URLSearchParams(init.query).toString();
      if (q) {
        var hashAt = url.indexOf('#');
        var hash = hashAt >= 0 ? url.slice(hashAt) : '';
        if (hashAt >= 0) url = url.slice(0, hashAt);
        url += (url.indexOf('?') >= 0 ? (/[?&]$/.test(url) ? '' : '&') : '?') + q + hash;
      }
    }
    var headers = headerPairs(init.headers);
    var body = null;
    if (init.json !== undefined) {
      body = N.utf8Encode(JSON.stringify(init.json));
      if (!hasHeader(headers, 'content-type')) headers.push(['Content-Type', 'application/json']);
    } else if (init.form !== undefined) {
      var f = init.form instanceof URLSearchParams ? init.form : new URLSearchParams(init.form);
      body = N.utf8Encode(f.toString());
      if (!hasHeader(headers, 'content-type')) headers.push(['Content-Type', 'application/x-www-form-urlencoded;charset=UTF-8']);
    } else if (init.body !== undefined && init.body !== null) {
      var b = init.body;
      if (b instanceof URLSearchParams) {
        body = N.utf8Encode(b.toString());
        if (!hasHeader(headers, 'content-type')) headers.push(['Content-Type', 'application/x-www-form-urlencoded;charset=UTF-8']);
      } else if (b && b.__codaMultipart) {
        body = b._body;
        if (!hasHeader(headers, 'content-type')) headers.push(['Content-Type', b._contentType]);
      } else if (typeof b === 'string') {
        body = N.utf8Encode(b);
        if (!hasHeader(headers, 'content-type')) headers.push(['Content-Type', 'text/plain;charset=UTF-8']);
      } else {
        body = N.toBytes(b);
      }
    }
    var method = init.method ? String(init.method).toUpperCase() : (body ? 'POST' : 'GET');
    return {
      req: {
        url: url, method: method, headers: headers,
        timeout: Math.min(Math.max(Number(init.timeout) || 20000, 1000), 60000),
        redirect: init.redirect || 'follow',
        cookies: init.cookies !== false,
        userAgent: init.userAgent || null
      },
      body: body
    };
  }
  function netFetch(input, init) {
    var built;
    try { built = buildRequest(input, init); } catch (e) { return Promise.reject(e); }
    return call(function (res, rej) { N.fetch(built.req, built.body, res, rej); }).then(function (r) {
      return makeResponse(r, r.body);
    });
  }

  var net = {
    fetch: asyncPerm('net', netFetch),
    cookies: {
      list: function (domain) { perm('net'); return N.cookiesList(domain === undefined ? null : String(domain)); },
      get: function (name, domain) {
        perm('net');
        var list = N.cookiesList(domain === undefined ? null : String(domain));
        for (var i = 0; i < list.length; i++) if (list[i].name === name) return list[i];
        return null;
      },
      set: function (cookie) { perm('net'); N.cookiesSet(cookie); },
      remove: function (name, domain) { perm('net'); N.cookiesRemove(name === undefined ? null : name, domain === undefined ? null : domain); },
      clear: function () { perm('net'); N.cookiesClear(); }
    },
    multipart: function (fields) {
      var m = N.multipart((fields || []).map(function (f) {
        return { name: String(f.name), value: N.toBytes(f.value), filename: f.filename || null, contentType: f.contentType || null };
      }));
      return { __codaMultipart: true, _contentType: m.contentType, _body: m.body };
    },
    upload: asyncPerm('net', function (url, options) {
      options = options || {};
      var onProgress = typeof options.onProgress === 'function' ? options.onProgress : null;
      var req = {
        url: String(url), file: String(options.file), method: options.method || 'PUT',
        headers: headerPairs(options.headers),
        offset: options.offset === undefined ? null : Number(options.offset),
        length: options.length === undefined ? null : Number(options.length),
        timeout: options.timeout === undefined ? null : Number(options.timeout),
        cookies: options.cookies !== false
      };
      return call(function (res, rej) {
        N.upload(req, function (sent, total) { if (onProgress) { try { onProgress(sent, total); } catch (e) {} } }, res, rej);
      }).then(function (r) { return makeResponse(r, r.body); });
    })
  };
  globalThis.fetch = function (input, init) { return net.fetch(input, init); };

  // ---------------------------------------------------------------- crypto / codec
  function enc(o) { return o === undefined || o === null ? null : String(o); }
  function cipher(kind) {
    return {
      encrypt: function (data, key, options) { return N.cipher(kind, true, data, key, options || {}); },
      decrypt: function (data, key, options) { return N.cipher(kind, false, data, key, options || {}); }
    };
  }
  var crypto = {
    md5: function (d, e) { return N.hash('md5', d, e || 'hex'); },
    sha1: function (d, e) { return N.hash('sha1', d, e || 'hex'); },
    sha256: function (d, e) { return N.hash('sha256', d, e || 'hex'); },
    sha512: function (d, e) { return N.hash('sha512', d, e || 'hex'); },
    hash: function (alg, d, e) { return N.hash(String(alg), d, e || 'hex'); },
    hmac: function (alg, key, d, e) { return N.hmac(String(alg), key, d, e || 'hex'); },
    aes: cipher('aes'), des: cipher('des'), tripleDes: cipher('3des'),
    rsa: {
      encrypt: function (data, publicKey, options) {
        options = options || {};
        return N.rsa(data, String(publicKey), options.padding || 'pkcs1', options.output || 'bytes');
      }
    },
    randomBytes: function (n) { return N.randomBytes(Number(n) || 0); },
    uuid: function () { return N.uuid(); },
    getRandomValues: function (arr) { var b = N.randomBytes(arr.byteLength); new Uint8Array(arr.buffer, arr.byteOffset, arr.byteLength).set(b); return arr; },
    randomUUID: function () { return N.uuid(); }
  };
  var codec = {
    utf8: { encode: function (t) { return N.utf8Encode(String(t)); }, decode: function (b) { return N.decodeText(b, 'utf-8', false); } },
    base64: {
      encode: function (b, o) { return N.base64Encode(b, !!(o && o.url)); },
      decode: function (t) { return N.base64Decode(String(t)); }
    },
    hex: { encode: function (b) { return N.hexEncode(b); }, decode: function (t) { return N.hexDecode(String(t)); } },
    latin1: { encode: function (t) { return N.latin1Encode(String(t)); }, decode: function (b) { return N.latin1Decode(b); } },
    zlib: {
      inflate: function (b, f) { return N.zlib('inflate', b, f || 'auto'); },
      deflate: function (b, f) { return N.zlib('deflate', b, f || 'zlib'); }
    },
    gzip: {
      decompress: function (b) { return N.zlib('inflate', b, 'gzip'); },
      compress: function (b) { return N.zlib('deflate', b, 'gzip'); }
    },
    concat: function () { return N.concat(Array.prototype.slice.call(arguments)); }
  };
  var decrypt = {
    schemes: function () { return { audio: ['qmc', 'qishui'], lyrics: ['qrc', 'krc', 'lrcx'] }; },
    lyrics: function (scheme, payload) { return N.decryptLyrics(String(scheme), String(payload)); },
    lrcxTiming: function (text) {
      var f = N.lrcxFactors(String(text));
      if (!f) return function () { return null; };
      return function (a, b) {
        a = Number(a); b = Number(b);
        if (!isFinite(a) || !isFinite(b)) return null;
        return { start: Math.abs(Math.trunc((a + b) / (f[0] * 2))), duration: Math.abs(Math.trunc((a - b) / (f[1] * 2))) };
      };
    }
  };

  // ---------------------------------------------------------------- storage / secrets / files / ui
  var storage = {
    get: function (key, fallback) {
      perm('storage');
      var raw = N.storageGet(String(key));
      if (raw === undefined || raw === null) return fallback;
      try { return JSON.parse(raw); } catch (e) { return fallback; }
    },
    set: function (key, value) {
      perm('storage');
      if (value === undefined) { N.storageRemove(String(key)); return; }
      N.storageSet(String(key), JSON.stringify(value));
    },
    remove: function (key) { perm('storage'); N.storageRemove(String(key)); },
    keys: function () { perm('storage'); return N.storageKeys(); }
  };
  var secrets = {
    get: function (slot) { perm('secrets'); return N.secretGet(String(slot)); },
    set: function (slot, value) { perm('secrets'); N.secretSet(String(slot), value === null || value === undefined ? null : String(value)); },
    remove: function (slot) { perm('secrets'); N.secretSet(String(slot), null); },
    legacy: function (key) { perm('secrets'); return N.secretLegacy(String(key)); }
  };
  var files = {
    pick: asyncPerm('files.pick', function (options) {
      var types = options && options.types ? options.types.map(String) : [];
      return call(function (res, rej) { N.filesPick(types, res, rej); });
    }),
    describe: function (handle) { return call(function (res, rej) { N.filesDescribe(String(handle), res, rej); }); },
    read: function (handle, offset, length) {
      return call(function (res, rej) {
        N.filesRead(String(handle), offset === undefined ? 0 : Number(offset), length === undefined ? -1 : Number(length), res, rej);
      });
    }
  };
  function makePage(id) {
    function op(name, args) { return call(function (res, rej) { N.page(id, name, args === undefined ? null : args, res, rej); }); }
    return {
      load: function () { return op('load'); },
      evaluate: function (script, args) { return op('evaluate', { script: String(script), args: args || {} }); },
      runScript: function (path) { return op('runScript', { path: String(path) }); },
      cookies: function () { return op('cookies'); },
      show: function (o) { return op('show', { title: o && o.title ? String(o.title) : null }); },
      hide: function () { return op('hide'); },
      close: function () { return op('close'); }
    };
  }
  var ui = {
    openWebSession: asyncPerm('ui.web', function (options) {
      return call(function (res, rej) { N.ui('openWebSession', JSON.parse(JSON.stringify(options || {})), res, rej); });
    }),
    openPage: asyncPerm('ui.web', function (options) {
      return call(function (res, rej) { N.ui('openPage', JSON.parse(JSON.stringify(options || {})), res, rej); })
        .then(function (id) { return makePage(id); });
    }),
    openExternal: function (url) { return call(function (res, rej) { N.ui('openExternal', { url: String(url) }, res, rej); }); },
    toast: function (text) { N.toast(String(text)); }
  };

  // ---------------------------------------------------------------- sources
  var registry = {};
  globalThis.__coda_registry = registry;
  var sources = {
    register: function (def) {
      if (!def || typeof def !== 'object') throw mkErr('invalid-argument', 'register 需要一个对象');
      var id = String(def.id);
      var decl = null;
      for (var i = 0; i < M.sources.length; i++) if (M.sources[i].id === id) decl = M.sources[i];
      if (!decl) throw mkErr('invalid-argument', '平台 ' + id + ' 没有在 plugin.json 中声明');
      if (registry[id]) throw mkErr('invalid-argument', '平台 ' + id + ' 重复注册');
      var caps = def.capabilities || {};
      var ids = Object.keys(caps).filter(function (k) { return caps[k]; });
      if (!ids.length) throw mkErr('invalid-argument', '平台 ' + id + ' 没有注册任何能力');
      for (var j = 0; j < ids.length; j++) {
        var k = ids[j];
        if (k.indexOf('x.') !== 0 && decl.requires.indexOf(k) < 0) throw mkErr('invalid-argument', '能力 ' + k + ' 没有写进 plugin.json 的 requires');
      }
      registry[id] = def;
      N.sourceRegistered(id);
      return { id: id, changed: function () { N.sourceChanged(id); } };
    },
    error: function (code, message, details) { return mkErr(code, message, details); }
  };

  function memberKeys(obj) {
    var keys = [];
    var seen = {};
    var o = obj;
    while (o && o !== Object.prototype) {
      Object.getOwnPropertyNames(o).forEach(function (k) { if (!seen[k] && k !== 'constructor') { seen[k] = true; keys.push(k); } });
      o = Object.getPrototypeOf(o);
    }
    return keys;
  }
  globalThis.__coda_describe = function (id) {
    var def = registry[id];
    if (!def) return null;
    var caps = {};
    var c = def.capabilities || {};
    Object.keys(c).forEach(function (cap) {
      var obj = c[cap];
      if (!obj || typeof obj !== 'object') return;
      var fns = [], consts = {};
      memberKeys(obj).forEach(function (k) {
        var v;
        try { v = obj[k]; } catch (e) { return; }
        if (typeof v === 'function') fns.push(k);
        else if (v !== undefined) { try { consts[k] = JSON.parse(JSON.stringify(v)); } catch (e) {} }
      });
      caps[cap] = { functions: fns, constants: consts };
    });
    return JSON.stringify({ caps: caps, hasAvailability: typeof def.getAvailability === 'function' });
  };

  globalThis.__coda_invoke = function (id, cap, member, argsJSON, done) {
    var settled = false;
    function finish(ok, payload) { if (settled) return; settled = true; done(ok, payload); }
    try {
      var def = registry[id];
      if (!def) throw mkErr('unsupported', '平台 ' + id + ' 没有注册');
      var target = cap ? (def.capabilities || {})[cap] : def;
      if (!target) throw mkErr('unsupported', '平台没有能力 ' + cap);
      var fn = target[member];
      if (typeof fn !== 'function') throw mkErr('unsupported', '平台没有实现 ' + (cap ? cap + '.' : '') + member);
      var args = JSON.parse(argsJSON);
      var result = fn.apply(target, args);
      Promise.resolve(result).then(function (v) {
        var text;
        try { text = JSON.stringify(v === undefined ? null : v); } catch (e) { finish(false, errJSON(mkErr('script', '返回值无法转成 JSON'))); return; }
        finish(true, text === undefined ? 'null' : text);
      }, function (e) { finish(false, errJSON(e)); });
    } catch (e) {
      finish(false, errJSON(e));
    }
  };

  var stopHandler = null;
  globalThis.__coda_activate = function (done) {
    try {
      var exp = module.exports;
      var fn = (exp && typeof exp.activate === 'function') ? exp.activate
        : (exp && exp.default && typeof exp.default.activate === 'function') ? exp.default.activate
        : (typeof exports.activate === 'function') ? exports.activate
        : (typeof globalThis.activate === 'function') ? globalThis.activate : null;
      if (!fn) throw mkErr('script', '入口脚本没有导出 activate');
      var r = fn(coda);
      Promise.resolve(r).then(function (v) {
        if (typeof v === 'function') stopHandler = v;
        done(true, null);
      }, function (e) { done(false, errJSON(e)); });
    } catch (e) {
      done(false, errJSON(e));
    }
  };
  globalThis.__coda_stop = function () {
    if (typeof stopHandler === 'function') { try { stopHandler(); } catch (e) {} }
    stopHandler = null;
    timers.clear();
  };

  // ---------------------------------------------------------------- coda
  var coda = {
    version: INFO.hostVersion,
    plugin: { id: M.id, version: M.version },
    sources: sources,
    net: net,
    crypto: crypto,
    codec: codec,
    decrypt: decrypt,
    storage: storage,
    secrets: secrets,
    files: files,
    ui: ui,
    device: {
      platform: INFO.platform, osVersion: INFO.osVersion, appVersion: INFO.appVersion,
      language: INFO.language, deviceId: INFO.deviceId
    },
    i18n: {
      language: function () { return INFO.language; },
      text: function (key, values) {
        var t = N.i18nText(String(key));
        if (t === null || t === undefined) t = String(key);
        if (values) t = t.replace(/\{(\w+)\}/g, function (m, k) { return values[k] !== undefined ? String(values[k]) : m; });
        return t;
      }
    },
    log: log
  };
  globalThis.__coda = coda;
  globalThis.module = { exports: {} };
  globalThis.exports = globalThis.module.exports;
})();
"""#

    /// Called after the entry script: keeps `exports` in sync when a script
    /// replaced `module.exports`.
    static let postlude = "if (typeof module === 'object' && module.exports !== exports && typeof exports.activate === 'function' && !module.exports.activate) { module.exports.activate = exports.activate; }"
}
