// Runs in every new page context of every browser that may host
// extensions (ext_shim.c evaluates it and calls the function it yields).
// `native` is never put on the page: post() talks to Search, read() reads
// a file from the extensions folder, run() compiles code outside the page's
// Content-Security-Policy, listen() takes what Search sends back.
//
// In a tab's page: the content scripts whose patterns match, each
// extension's in a scope of its own with its own `chrome`.
// In an extension's own page (its background, popup, options): `chrome`
// and `browser` as globals, the whole API.
(function (native, configJSON, url, isMain, frameId) {
  'use strict';
  // Before any page script runs: see chrome.js.
  const { stringify, parse } = JSON;
  const assign = Object.assign;
  let config;
  try { config = parse(configJSON); } catch (e) { return; }
  if (!config || !config.extensions) return;

  const make = native.run(native.read(config.runtime), 'search://extensions/chrome.js');
  const runtimes = new Map();
  function apiFor(ext) {
    if (!runtimes.has(ext.id)) runtimes.set(ext.id, make({ ext, role: 'content', transport: transport(ext.id), url, frameId, isMain, native }));
    return runtimes.get(ext.id);
  }

  // chrome.scripting from an extension: code, files or a function, run as
  // its content scripts are, answered with what it returned.
  function exec(m) {
    const ext = config.extensions.find((e) => e.id === m.ext);
    const answer = (result, error) => native.post(stringify({ ext: m.ext, t: 'respond', reply: m.reply, frame: frameId, result: result === undefined ? null : result, error }));
    if (!ext) return answer(null, 'no such extension');
    try {
      if (m.css !== undefined || (m.cssFiles && m.cssFiles.length)) {
        const text = (m.css || '') + (m.cssFiles || []).map((f) => native.read(ext.root + '/' + f.replace(/^\//, '')) || '').join('\n');
        const style = document.createElement('style');
        style.textContent = text;
        style.setAttribute('data-search-extension', ext.id);
        (document.head || document.documentElement).appendChild(style);
        return answer(null);
      }
      let body;
      if (m.func) body = 'return (' + m.func + ').apply(null, ' + stringify(m.args || []) + ');';
      else if (m.code) body = 'return eval(' + stringify(m.code) + ');';
      else body = (m.files || []).map((f) => native.read(ext.root + '/' + f.replace(/^\//, '')) || '').join(';\n');
      const api = apiFor(ext);
      const fn = m.world === 'MAIN'
        ? native.run('(function () {\n' + body + '\n})', 'search-extension://' + ext.id + '/executeScript.js')
        : native.run('(function (chrome, browser) {\n' + body + '\n})', 'search-extension://' + ext.id + '/executeScript.js');
      const result = fn.call(globalThis, api, api);
      if (result && typeof result.then === 'function') result.then((r) => answer(r), (e) => answer(null, String(e)));
      else answer(result);
    } catch (e) {
      answer(null, String(e && e.message || e));
    }
  }

  // One channel per context, shared by every extension in it.
  const handlers = new Map();  // extension id -> api's receive()
  native.listen((json) => {
    let message;
    try { message = parse(json); } catch (e) { return; }
    if (message.t === 'exec') return exec(message);
    const receive = handlers.get(message.ext);
    if (receive) receive(message);
  });
  const transport = (ext) => ({
    post: (message) => native.post(stringify(assign({ ext }, message))),
    receive: (fn) => handlers.set(ext, fn),
  });

  // ---- an extension's own page ----------------------------------------
  const prefix = 'search-extension://';
  if (url.startsWith(prefix)) {
    const id = url.slice(prefix.length).split('/')[0];
    const ext = config.extensions.find((e) => e.id === id);
    if (!ext) return;
    const role = config.role === 'background' && isMain ? 'background' : config.role === 'popup' && isMain ? 'popup' : 'page';
    const api = make({ ext, role, transport: transport(id), url, frameId, isMain, native });
    for (const name of ['chrome', 'browser']) {
      Object.defineProperty(globalThis, name, { value: api, writable: false, configurable: false, enumerable: false });
    }
    if (role === 'popup') {
      // Chrome sizes a popup to its content, between 25 and 800 by 600.
      const fit = document.createElement('style');
      fit.textContent = 'html { width: max-content; height: max-content; }';
      const report = () => {
        const r = document.documentElement.getBoundingClientRect();
        native.post(stringify({ ext: id, t: 'size', w: Math.ceil(r.width), h: Math.ceil(r.height) }));
      };
      addEventListener('DOMContentLoaded', () => {
        document.head.prepend(fit);
        new ResizeObserver(report).observe(document.documentElement);
        report();
      });
    }
    if (role === 'background') {
      addEventListener('load', () => native.post(stringify({ ext: id, t: 'ready' })));
      // A service worker's own globals, for the page that stands in for it.
      globalThis.importScripts = (...files) => {
        for (const file of files) {
          const path = new URL(file, location.href).pathname;
          const code = native.read(ext.root + path);
          if (code === null) throw new TypeError('importScripts: no file ' + file);
          native.run(code + '\n//# sourceURL=' + prefix + id + path, prefix + id + path);
        }
      };
      globalThis.registration = globalThis.registration || { scope: prefix + id + '/', active: {}, unregister: async () => false, showNotification: (title, options) => api.notifications.create('', assign({ title, message: (options && options.body) || '' }, options)) };
      globalThis.clients = globalThis.clients || { matchAll: async () => [], claim: async () => {}, openWindow: async (u) => api.tabs.create({ url: u }) };
      globalThis.skipWaiting = async () => {};
      addEventListener('load', () => {
        for (const type of ['install', 'activate']) dispatchEvent(assign(new Event(type), { waitUntil() {} }));
      });
    }
    return;
  }

  // ---- a tab's page: content scripts --------------------------------
  if (config.role !== 'page') return;

  const later = { document_start: [], document_end: [], document_idle: [] };
  for (const ext of config.extensions) {
    for (const cs of ext.contentScripts || []) {
      if (!isMain && !cs.all_frames) continue;
      if (!matchesAny(cs.matches, url) || matchesAny(cs.exclude_matches || [], url)) continue;
      if (cs.include_globs && cs.include_globs.length && !cs.include_globs.some((g) => glob(g, url))) continue;
      if ((cs.exclude_globs || []).some((g) => glob(g, url))) continue;
      later[cs.run_at || 'document_idle'].push({ ext, cs });
    }
  }

  const css = (ext, cs) => {
    for (const file of cs.css || []) {
      const text = native.read(ext.root + '/' + file);
      if (text === null) continue;
      const style = document.createElement('style');
      style.textContent = localize(text, ext);
      style.setAttribute('data-search-extension', ext.id);
      const put = () => (document.head || document.documentElement).appendChild(style);
      if (document.documentElement) put();
      else new MutationObserver((_, o) => { if (document.documentElement) { o.disconnect(); put(); } }).observe(document, { childList: true });
    }
  };
  const js = (ext, cs) => {
    const files = cs.js || [];
    if (!files.length) return;
    // An extension's files for one moment share one scope, as they share
    // their world's globals in Chrome.
    const body = files.map((file) => {
      const code = native.read(ext.root + '/' + file);
      return code === null ? '' : code + '\n//# sourceURL=' + prefix + ext.id + '/' + file + '\n';
    }).join(';\n');
    try {
      const fn = native.run('(function (chrome, browser) {\n' + body + '\n})', prefix + ext.id + '/content-scripts.js');
      const api = apiFor(ext);
      fn.call(globalThis, api, api);
    } catch (e) {
      console.error('[' + ext.name + '] content script:', e);
    }
  };
  const run = (moment) => { for (const { ext, cs } of later[moment]) { if (moment === 'document_start') css(ext, cs); js(ext, cs); } };
  for (const { ext, cs } of later.document_end.concat(later.document_idle)) css(ext, cs);

  run('document_start');
  const ready = () => {
    run('document_end');
    setTimeout(() => run('document_idle'), 0);
  };
  if (later.document_end.length || later.document_idle.length) {
    if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', ready, { once: true });
    else ready();
  }

  // ---- match patterns -----------------------------------------------------
  function matchesAny(patterns, href) { return (patterns || []).some((p) => matches(p, href)); }
  function matches(pattern, href) {
    if (pattern === '<all_urls>') return /^(https?|file|ftp|ws|wss):/.test(href);
    const m = /^(\*|https?|file|ftp|wss?):\/\/(\*|\*\.[^/*]+|[^/*]*)(\/.*)$/.exec(pattern);
    if (!m) return false;
    let u;
    try { u = new URL(href); } catch (e) { return false; }
    const scheme = u.protocol.slice(0, -1);
    if (m[1] === '*' ? !(scheme === 'http' || scheme === 'https') : m[1] !== scheme) return false;
    const host = m[2];
    if (host !== '*' && scheme !== 'file') {
      if (host.startsWith('*.')) {
        const base = host.slice(2);
        if (u.hostname !== base && !u.hostname.endsWith('.' + base)) return false;
      } else if (u.hostname !== host) return false;
    }
    return glob(m[3], u.pathname + u.search);
  }
  function glob(g, text) {
    const re = new RegExp('^' + g.replace(/[.+^${}()|[\]\\]/g, '\\$&').replace(/\*/g, '.*').replace(/\?/g, '.') + '$');
    return re.test(text);
  }
  function localize(text, ext) {
    return text.replace(/__MSG_(\w+)__/g, (all, key) => {
      if (key === '@@extension_id') return ext.id;
      const m = ext.messages && ext.messages[key.toLowerCase()];
      return m ? m.message : all;
    });
  }
});
