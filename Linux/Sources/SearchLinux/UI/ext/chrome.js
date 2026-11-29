// The chrome.* API for one extension in one context, on top of one
// channel to Search (LinuxExtensions.swift). loader.js evaluates this file
// and calls the function it yields with:
//   ext        the extension: id, root, name, version, manifest, messages
//   role       'background', 'popup', 'page' (its other pages) or 'content'
//   transport  post(message) and receive(fn)
//
// Every call is a request with an id; Search answers it with a reply.
// Events come from Search as {t: 'event', name, args}. A content script gets
// what Chrome gives one: runtime messaging, storage, i18n and getURL.
(function make(options) {
  'use strict';
  const { ext, role, transport, url } = options;
  // Taken now, before any page script has run: a page that later replaces
  // JSON or Object.assign can't read or rewrite what's sent to Search.
  const { stringify, parse } = JSON;
  const assign = Object.assign;
  const content = role === 'content';
  const manifest = ext.manifest || {};
  let nextID = 1;
  const pending = new Map();
  const events = new Map();
  const ports = new Map();
  let lastError = null;

  // ---- the channel ------------------------------------------------------
  transport.receive((m) => {
    if (m.t === 'reply') {
      const p = pending.get(m.id);
      if (!p) return;
      pending.delete(m.id);
      if (m.error) p.reject(new Error(m.error));
      else p.resolve(m.result);
    } else if (m.t === 'event') {
      deliver(m);
    } else if (m.t === 'port.message') {
      const port = ports.get(m.port);
      if (port) port.onMessage._fire(m.message, port);
    } else if (m.t === 'port.disconnect') {
      const port = ports.get(m.port);
      if (port) { ports.delete(m.port); port.onDisconnect._fire(port); }
    }
  });

  function call(api, args) {
    return new Promise((resolve, reject) => {
      const id = nextID++;
      pending.set(id, { resolve, reject });
      transport.post({ t: 'call', id, api, args: clean(args), role, url });
    });
  }
  // JSON only: functions and undefined don't cross.
  function clean(value) { return value === undefined ? null : parse(stringify(value, (k, v) => (typeof v === 'function' ? undefined : v)) ?? 'null'); }

  // A method that answers a promise, or calls back when given a callback
  // last, setting runtime.lastError for that callback as Chrome does.
  function method(api, shape) {
    return function (...args) {
      let callback = null;
      if (args.length && typeof args[args.length - 1] === 'function') callback = args.pop();
      const ready = shape ? shape(...args) : args;
      const promise = (ready && typeof ready.then === 'function') ? ready : call(api, ready);
      if (!callback) return promise;
      promise.then(
        (result) => { try { callback(result); } catch (e) { console.error(e); } },
        (error) => {
          lastError = { message: error.message };
          try { callback(); } finally { lastError = null; }
        });
    };
  }

  // ---- events -----------------------------------------------------------
  class Event {
    constructor(name) { this._name = name; this._listeners = []; if (name) events.set(name, this); }
    addListener(fn) { if (!this._listeners.includes(fn)) this._listeners.push(fn); if (this._name) transport.post({ t: 'listen', name: this._name, role }); }
    removeListener(fn) { this._listeners = this._listeners.filter((f) => f !== fn); }
    hasListener(fn) { return this._listeners.includes(fn); }
    hasListeners() { return this._listeners.length > 0; }
    _fire(...args) {
      let result;
      for (const fn of this._listeners.slice()) {
        try { const r = fn(...args); if (r !== undefined && result === undefined) result = r; } catch (e) { console.error(e); }
      }
      return result;
    }
  }
  const event = (name) => new Event(name);

  function deliver(m) {
    if (m.name === 'runtime.onMessage' || m.name === 'runtime.onMessageExternal') {
      const target = events.get(m.name);
      if (!target || !target.hasListeners()) return transport.post({ t: 'respond', reply: m.reply, none: true });
      let answered = false;
      const sendResponse = (value) => {
        if (answered) return;
        answered = true;
        transport.post({ t: 'respond', reply: m.reply, result: clean(value) });
      };
      let keep = false;
      for (const fn of target._listeners.slice()) {
        let r;
        try { r = fn(m.args[0], m.args[1], sendResponse); } catch (e) { console.error(e); }
        if (r === true) keep = true;
        else if (r && typeof r.then === 'function') { keep = true; r.then(sendResponse, (e) => sendResponse(undefined)); }
      }
      if (!keep && !answered) transport.post({ t: 'respond', reply: m.reply, none: true });
      return;
    }
    if (m.name === 'runtime.onConnect') {
      const port = makePort(m.args[0].id, m.args[0].name, m.args[0].sender);
      return events.get('runtime.onConnect')?._fire(port);
    }
    if (m.name === 'storage.onChanged') {
      const [changes, area] = m.args;
      events.get('storage.onChanged')?._fire(changes, area);
      events.get('storage.' + area + '.onChanged')?._fire(changes);
      return;
    }
    if (m.name === 'alarms.fire') return; // alarms run here, see below
    events.get(m.name)?._fire(...(m.args || []));
  }

  // ---- ports ------------------------------------------------------------
  function makePort(id, name, sender) {
    const port = {
      name: name || '',
      sender,
      onMessage: event(null),
      onDisconnect: event(null),
      postMessage(message) { transport.post({ t: 'port.post', port: id, message: clean(message) }); },
      disconnect() { ports.delete(id); transport.post({ t: 'port.disconnect', port: id }); },
    };
    ports.set(id, port);
    return port;
  }
  function connect(target, info) {
    const id = ext.id + ':' + Math.random().toString(36).slice(2) + ':' + Date.now();
    const port = makePort(id, info && info.name, undefined);
    transport.post({ t: 'port.connect', port: id, name: port.name, target });
    return port;
  }

  // ---- i18n -------------------------------------------------------------
  function getMessage(key, substitutions) {
    if (key === '@@extension_id') return ext.id;
    if (key === '@@ui_locale') return (navigator.language || 'en').replace('-', '_');
    if (key === '@@bidi_dir') return 'ltr';
    if (key === '@@bidi_reversed_dir') return 'rtl';
    if (key === '@@bidi_start_edge') return 'left';
    if (key === '@@bidi_end_edge') return 'right';
    const entry = ext.messages && ext.messages[String(key).toLowerCase()];
    if (!entry) return '';
    const subs = substitutions == null ? [] : Array.isArray(substitutions) ? substitutions.map(String) : [String(substitutions)];
    let text = entry.message;
    const placeholders = entry.placeholders || {};
    text = text.replace(/\$(\w+)\$/g, (all, name) => {
      const p = placeholders[name.toLowerCase()];
      return p ? p.content : all;
    });
    return text.replace(/\$(\d)/g, (all, n) => subs[Number(n) - 1] ?? '').replace(/\$\$/g, '$');
  }

  // ---- storage ------------------------------------------------------------
  function area(name) {
    return {
      get: method('storage.get', (keys) => call('storage.get', [name, keys === undefined ? null : keys])),
      set: method('storage.set', (items) => call('storage.set', [name, items])),
      remove: method('storage.remove', (keys) => call('storage.remove', [name, keys])),
      clear: method('storage.clear', () => call('storage.clear', [name])),
      getBytesInUse: method('storage.getBytesInUse', (keys) => call('storage.getBytesInUse', [name, keys === undefined ? null : keys])),
      getKeys: method('storage.getKeys', () => call('storage.get', [name, null]).then((all) => Object.keys(all))),
      setAccessLevel: method('storage.setAccessLevel', () => Promise.resolve()),
      onChanged: event('storage.' + name + '.onChanged'),
      QUOTA_BYTES: name === 'sync' ? 102400 : 10485760,
      QUOTA_BYTES_PER_ITEM: 8192,
      MAX_ITEMS: 512,
      MAX_WRITE_OPERATIONS_PER_HOUR: 1800,
      MAX_WRITE_OPERATIONS_PER_MINUTE: 120,
    };
  }
  const storage = { local: area('local'), sync: area('sync'), session: area('session'), managed: area('managed'), onChanged: event('storage.onChanged') };

  // ---- runtime ------------------------------------------------------------
  const runtime = {
    id: ext.id,
    get lastError() { return lastError || undefined; },
    getURL: (path) => 'search-extension://' + ext.id + '/' + String(path || '').replace(/^\//, ''),
    getManifest: () => parse(stringify(manifest)),
    sendMessage: method('runtime.sendMessage', (...args) => {
      // (extensionId?, message, options?)
      let target = null, message;
      if (args.length >= 2 && (typeof args[0] === 'string' || args[0] === null) && (args.length === 3 || typeof args[1] !== 'object' || args[1] === null || !('includeTlsChannelId' in args[1]))) { target = args[0]; message = args[1]; }
      else message = args[0];
      return call('runtime.sendMessage', [target, message === undefined ? null : message]);
    }),
    connect: (a, b) => connect(typeof a === 'string' ? a : null, typeof a === 'string' ? b : a),
    onMessage: event('runtime.onMessage'),
    onMessageExternal: event('runtime.onMessageExternal'),
    onConnect: event('runtime.onConnect'),
    onConnectExternal: event('runtime.onConnectExternal'),
    onInstalled: event('runtime.onInstalled'),
    onStartup: event('runtime.onStartup'),
    onSuspend: event('runtime.onSuspend'),
    onUpdateAvailable: event('runtime.onUpdateAvailable'),
    getPlatformInfo: method('runtime.getPlatformInfo', () => Promise.resolve({ os: 'linux', arch: 'x86-64', nacl_arch: 'x86-64' })),
    getBrowserInfo: method('runtime.getBrowserInfo', () => Promise.resolve({ name: 'Search', vendor: 'Office Commun', version: '1', buildID: '1' })),
    PlatformOs: { MAC: 'mac', WIN: 'win', ANDROID: 'android', CROS: 'cros', LINUX: 'linux', OPENBSD: 'openbsd', FUCHSIA: 'fuchsia' },
    OnInstalledReason: { INSTALL: 'install', UPDATE: 'update', CHROME_UPDATE: 'chrome_update', SHARED_MODULE_UPDATE: 'shared_module_update' },
    ContextType: { TAB: 'TAB', POPUP: 'POPUP', BACKGROUND: 'BACKGROUND', OFFSCREEN_DOCUMENT: 'OFFSCREEN_DOCUMENT', SIDE_PANEL: 'SIDE_PANEL' },
  };
  if (!content) assign(runtime, {
    openOptionsPage: method('runtime.openOptionsPage'),
    reload: () => call('runtime.reload', []),
    setUninstallURL: method('runtime.setUninstallURL', () => Promise.resolve()),
    requestUpdateCheck: method('runtime.requestUpdateCheck', () => Promise.resolve({ status: 'no_update' })),
    sendNativeMessage: method('runtime.sendNativeMessage', () => Promise.reject(new Error('Native messaging is not supported.'))),
    connectNative: () => { throw new Error('Native messaging is not supported.'); },
    getContexts: method('runtime.getContexts'),
    getBackgroundPage: method('runtime.getBackgroundPage', () => Promise.resolve(role === 'background' ? globalThis : null)),
    restart: () => {},
  });

  const i18n = {
    getMessage,
    getUILanguage: () => navigator.language || 'en-US',
    getAcceptLanguages: method('i18n.getAcceptLanguages', () => Promise.resolve(navigator.languages ? [...navigator.languages] : ['en-US'])),
    detectLanguage: method('i18n.detectLanguage', () => Promise.resolve({ isReliable: false, languages: [] })),
  };

  const api = { runtime, storage, i18n };
  api.extension = {
    getURL: runtime.getURL,
    inIncognitoContext: false,
    isAllowedIncognitoAccess: method('extension.isAllowedIncognitoAccess', () => Promise.resolve(false)),
    isAllowedFileSchemeAccess: method('extension.isAllowedFileSchemeAccess', () => Promise.resolve(false)),
  };
  if (content) { transport.post({ t: 'hello', role, url }); return api; }

  // ---- the rest: extension pages only ------------------------------------
  const plain = (api) => method(api);
  const events_ = (prefix, names) => Object.fromEntries(names.map((n) => [n, event(prefix + '.' + n)]));

  api.tabs = assign({
    query: plain('tabs.query'),
    get: plain('tabs.get'),
    getCurrent: method('tabs.getCurrent', () => Promise.resolve(undefined)),
    create: plain('tabs.create'),
    update: method('tabs.update', (a, b) => call('tabs.update', typeof a === 'number' ? [a, b] : [null, a])),
    remove: method('tabs.remove', (ids) => call('tabs.remove', [Array.isArray(ids) ? ids : [ids]])),
    reload: method('tabs.reload', (a) => call('tabs.reload', [typeof a === 'number' ? a : null])),
    duplicate: plain('tabs.duplicate'),
    sendMessage: method('tabs.sendMessage', (tabId, message, options) => call('tabs.sendMessage', [tabId, message === undefined ? null : message, options || null])),
    connect: (tabId, info) => connect('tab:' + tabId, info),
    executeScript: method('tabs.executeScript', (a, b) => scripting.legacy(typeof a === 'number' ? a : null, typeof a === 'number' ? b : a)),
    insertCSS: method('tabs.insertCSS', (a, b) => call('scripting.insertCSS', [{ target: { tabId: typeof a === 'number' ? a : null }, css: (typeof a === 'number' ? b : a).code, files: (typeof a === 'number' ? b : a).file ? [(typeof a === 'number' ? b : a).file] : undefined }])),
    captureVisibleTab: method('tabs.captureVisibleTab'),
    detectLanguage: method('tabs.detectLanguage', () => Promise.resolve('und')),
    setZoom: plain('tabs.setZoom'),
    getZoom: method('tabs.getZoom', () => Promise.resolve(1)),
    group: method('tabs.group', () => Promise.resolve(-1)),
    ungroup: method('tabs.ungroup', () => Promise.resolve()),
    highlight: method('tabs.highlight', () => Promise.resolve({})),
    move: method('tabs.move', () => Promise.resolve([])),
    discard: method('tabs.discard', () => Promise.resolve()),
    TAB_ID_NONE: -1,
  }, events_('tabs', ['onCreated', 'onUpdated', 'onActivated', 'onRemoved', 'onReplaced', 'onMoved', 'onHighlighted', 'onAttached', 'onDetached', 'onZoomChange']));

  const scripting = {
    executeScript: plain('scripting.executeScript'),
    insertCSS: plain('scripting.insertCSS'),
    removeCSS: plain('scripting.removeCSS'),
    registerContentScripts: plain('scripting.registerContentScripts'),
    unregisterContentScripts: plain('scripting.unregisterContentScripts'),
    getRegisteredContentScripts: plain('scripting.getRegisteredContentScripts'),
    updateContentScripts: plain('scripting.registerContentScripts'),
    legacy: (tabId, details) => call('scripting.executeScript', [{ target: { tabId, allFrames: !!details.allFrames }, code: details.code, files: details.file ? [details.file] : undefined }]).then((r) => r.map((x) => x.result)),
    ExecutionWorld: { ISOLATED: 'ISOLATED', MAIN: 'MAIN' },
  };
  // Functions are sent as their source and called there with their args.
  scripting.executeScript = method('scripting.executeScript', (details) => call('scripting.executeScript', [assign({}, details, {
    func: details.func ? String(details.func) : (details.function ? String(details.function) : undefined),
    function: undefined,
  })]));
  api.scripting = scripting;

  const windowShape = { id: 1, focused: true, top: 0, left: 0, width: screen.width, height: screen.height, incognito: false, type: 'normal', state: 'normal', alwaysOnTop: false };
  api.windows = assign({
    get: method('windows.get', () => Promise.resolve(windowShape)),
    getCurrent: method('windows.getCurrent', () => Promise.resolve(windowShape)),
    getLastFocused: method('windows.getLastFocused', () => Promise.resolve(windowShape)),
    getAll: method('windows.getAll', () => Promise.resolve([windowShape])),
    create: method('windows.create', (info) => call('tabs.create', [{ url: Array.isArray(info && info.url) ? info.url[0] : (info && info.url) }]).then(() => windowShape)),
    update: method('windows.update', () => Promise.resolve(windowShape)),
    remove: method('windows.remove', () => Promise.resolve()),
    WINDOW_ID_NONE: -1,
    WINDOW_ID_CURRENT: -2,
  }, events_('windows', ['onCreated', 'onRemoved', 'onFocusChanged', 'onBoundsChanged']));

  const action = assign({
    setBadgeText: plain('action.setBadgeText'),
    getBadgeText: plain('action.getBadgeText'),
    setBadgeBackgroundColor: plain('action.setBadgeBackgroundColor'),
    getBadgeBackgroundColor: method('action.getBadgeBackgroundColor', () => Promise.resolve([0, 0, 0, 0])),
    setBadgeTextColor: method('action.setBadgeTextColor', () => Promise.resolve()),
    setTitle: plain('action.setTitle'),
    getTitle: plain('action.getTitle'),
    setIcon: method('action.setIcon', (details) => call('action.setIcon', [details && details.path ? { path: details.path } : {}])),
    setPopup: plain('action.setPopup'),
    getPopup: plain('action.getPopup'),
    enable: method('action.enable', () => Promise.resolve()),
    disable: method('action.disable', () => Promise.resolve()),
    isEnabled: method('action.isEnabled', () => Promise.resolve(true)),
    openPopup: plain('action.openPopup'),
    getUserSettings: method('action.getUserSettings', () => Promise.resolve({ isOnToolbar: true })),
  }, events_('action', ['onClicked']));
  api.action = action;
  api.browserAction = action;
  api.pageAction = assign({}, action, { show: method('pageAction.show', () => Promise.resolve()), hide: method('pageAction.hide', () => Promise.resolve()) });

  api.declarativeNetRequest = assign({
    updateDynamicRules: plain('dnr.updateDynamicRules'),
    getDynamicRules: plain('dnr.getDynamicRules'),
    updateSessionRules: plain('dnr.updateSessionRules'),
    getSessionRules: plain('dnr.getSessionRules'),
    updateEnabledRulesets: plain('dnr.updateEnabledRulesets'),
    getEnabledRulesets: plain('dnr.getEnabledRulesets'),
    updateStaticRules: method('dnr.updateStaticRules', () => Promise.resolve()),
    getDisabledRuleIds: method('dnr.getDisabledRuleIds', () => Promise.resolve([])),
    isRegexSupported: method('dnr.isRegexSupported', (o) => { try { new RegExp(o.regex); return Promise.resolve({ isSupported: true }); } catch (e) { return Promise.resolve({ isSupported: false, reason: 'syntaxError' }); } }),
    getMatchedRules: method('dnr.getMatchedRules', () => Promise.resolve({ rulesMatchedInfo: [] })),
    setExtensionActionOptions: method('dnr.setExtensionActionOptions', () => Promise.resolve()),
    getAvailableStaticRuleCount: method('dnr.getAvailableStaticRuleCount', () => Promise.resolve(300000)),
    testMatchOutcome: method('dnr.testMatchOutcome', () => Promise.resolve({ matchedRules: [] })),
    MAX_NUMBER_OF_DYNAMIC_RULES: 30000,
    MAX_NUMBER_OF_SESSION_RULES: 5000,
    MAX_NUMBER_OF_REGEX_RULES: 1000,
    MAX_NUMBER_OF_STATIC_RULESETS: 100,
    MAX_NUMBER_OF_ENABLED_STATIC_RULESETS: 50,
    GUARANTEED_MINIMUM_STATIC_RULES: 30000,
    DYNAMIC_RULESET_ID: '_dynamic',
    SESSION_RULESET_ID: '_session',
    RuleActionType: { BLOCK: 'block', REDIRECT: 'redirect', ALLOW: 'allow', UPGRADE_SCHEME: 'upgradeScheme', MODIFY_HEADERS: 'modifyHeaders', ALLOW_ALL_REQUESTS: 'allowAllRequests' },
    ResourceType: { MAIN_FRAME: 'main_frame', SUB_FRAME: 'sub_frame', STYLESHEET: 'stylesheet', SCRIPT: 'script', IMAGE: 'image', FONT: 'font', OBJECT: 'object', XMLHTTPREQUEST: 'xmlhttprequest', PING: 'ping', CSP_REPORT: 'csp_report', MEDIA: 'media', WEBSOCKET: 'websocket', WEBTRANSPORT: 'webtransport', WEBBUNDLE: 'webbundle', OTHER: 'other' },
  }, events_('declarativeNetRequest', ['onRuleMatchedDebug']));

  api.permissions = assign({
    contains: plain('permissions.contains'),
    getAll: plain('permissions.getAll'),
    request: plain('permissions.request'),
    remove: method('permissions.remove', () => Promise.resolve(false)),
  }, events_('permissions', ['onAdded', 'onRemoved']));

  // Alarms: kept by the context that set them, which for an extension is its
  // background, alive as long as Search is.
  const alarms = new Map();
  const onAlarm = event('alarms.onAlarm');
  const fireAlarm = (name) => {
    const a = alarms.get(name);
    if (!a) return;
    onAlarm._fire({ name, scheduledTime: a.scheduledTime, periodInMinutes: a.periodInMinutes });
    if (a.periodInMinutes) {
      a.scheduledTime = Date.now() + a.periodInMinutes * 60000;
      a.timer = setTimeout(() => fireAlarm(name), a.periodInMinutes * 60000);
    } else alarms.delete(name);
  };
  api.alarms = {
    create: method('alarms.create', (a, b) => {
      const name = typeof a === 'string' ? a : '';
      const info = (typeof a === 'string' ? b : a) || {};
      const old = alarms.get(name);
      if (old) clearTimeout(old.timer);
      const delay = info.when ? info.when - Date.now() : (info.delayInMinutes ?? info.periodInMinutes ?? 0) * 60000;
      const alarm = { scheduledTime: Date.now() + Math.max(0, delay), periodInMinutes: info.periodInMinutes };
      alarm.timer = setTimeout(() => fireAlarm(name), Math.max(0, delay));
      alarms.set(name, alarm);
      return Promise.resolve();
    }),
    get: method('alarms.get', (name) => { const a = alarms.get(name || ''); return Promise.resolve(a ? { name: name || '', scheduledTime: a.scheduledTime, periodInMinutes: a.periodInMinutes } : undefined); }),
    getAll: method('alarms.getAll', () => Promise.resolve([...alarms].map(([name, a]) => ({ name, scheduledTime: a.scheduledTime, periodInMinutes: a.periodInMinutes })))),
    clear: method('alarms.clear', (name) => { const a = alarms.get(name || ''); if (a) clearTimeout(a.timer); return Promise.resolve(alarms.delete(name || '')); }),
    clearAll: method('alarms.clearAll', () => { for (const a of alarms.values()) clearTimeout(a.timer); alarms.clear(); return Promise.resolve(true); }),
    onAlarm,
  };

  api.contextMenus = assign({
    create: (props, cb) => { call('contextMenus.create', [props]); if (cb) setTimeout(cb); return props && props.id; },
    update: method('contextMenus.update', () => Promise.resolve()),
    remove: method('contextMenus.remove', () => Promise.resolve()),
    removeAll: method('contextMenus.removeAll', () => Promise.resolve()),
    ContextType: { ALL: 'all', PAGE: 'page', FRAME: 'frame', SELECTION: 'selection', LINK: 'link', EDITABLE: 'editable', IMAGE: 'image', VIDEO: 'video', AUDIO: 'audio', ACTION: 'action' },
  }, events_('contextMenus', ['onClicked']));
  api.menus = api.contextMenus;

  api.notifications = assign({
    create: method('notifications.create', (a, b) => call('notifications.create', typeof a === 'string' ? [a, b] : [null, a])),
    update: method('notifications.update', () => Promise.resolve(true)),
    clear: method('notifications.clear', () => Promise.resolve(true)),
    getAll: method('notifications.getAll', () => Promise.resolve({})),
    getPermissionLevel: method('notifications.getPermissionLevel', () => Promise.resolve('granted')),
  }, events_('notifications', ['onClicked', 'onClosed', 'onButtonClicked']));

  api.webNavigation = assign({
    getFrame: method('webNavigation.getFrame', () => Promise.resolve(null)),
    getAllFrames: plain('webNavigation.getAllFrames'),
  }, events_('webNavigation', ['onBeforeNavigate', 'onCommitted', 'onDOMContentLoaded', 'onCompleted', 'onErrorOccurred', 'onHistoryStateUpdated', 'onReferenceFragmentUpdated', 'onCreatedNavigationTarget', 'onTabReplaced']));

  api.management = assign({
    getSelf: method('management.getSelf', () => Promise.resolve({ id: ext.id, name: ext.name, version: ext.version, enabled: true, installType: 'normal', type: 'extension', mayDisable: true })),
    getAll: method('management.getAll', () => Promise.resolve([])),
  }, events_('management', ['onInstalled', 'onUninstalled', 'onEnabled', 'onDisabled']));

  api.commands = assign({ getAll: plain('commands.getAll') }, events_('commands', ['onCommand']));
  api.idle = assign({ queryState: method('idle.queryState', () => Promise.resolve('active')), setDetectionInterval: () => {} }, events_('idle', ['onStateChanged']));
  api.offscreen = {
    createDocument: plain('offscreen.createDocument'),
    closeDocument: plain('offscreen.closeDocument'),
    hasDocument: plain('offscreen.hasDocument'),
    Reason: new Proxy({}, { get: (_, k) => String(k) }),
  };
  api.sidePanel = { setOptions: method('sidePanel.setOptions', () => Promise.resolve()), setPanelBehavior: method('sidePanel.setPanelBehavior', () => Promise.resolve()), open: plain('sidePanel.open'), getOptions: method('sidePanel.getOptions', () => Promise.resolve({})) };
  api.cookies = assign({ get: plain('cookies.get'), getAll: plain('cookies.getAll'), set: plain('cookies.set'), remove: plain('cookies.remove'), getAllCookieStores: method('cookies.getAllCookieStores', () => Promise.resolve([{ id: '0', tabIds: [] }])) }, events_('cookies', ['onChanged']));
  api.history = assign({ search: method('history.search', () => Promise.resolve([])), getVisits: method('history.getVisits', () => Promise.resolve([])), addUrl: method('history.addUrl', () => Promise.resolve()), deleteUrl: method('history.deleteUrl', () => Promise.resolve()) }, events_('history', ['onVisited', 'onVisitRemoved']));
  api.bookmarks = assign({ getTree: method('bookmarks.getTree', () => Promise.resolve([{ id: '0', title: '', children: [] }])), search: method('bookmarks.search', () => Promise.resolve([])), create: method('bookmarks.create', (b) => Promise.resolve(assign({ id: String(Date.now()) }, b))) }, events_('bookmarks', ['onCreated', 'onRemoved', 'onChanged', 'onMoved']));
  api.downloads = assign({ download: plain('downloads.download'), search: method('downloads.search', () => Promise.resolve([])) }, events_('downloads', ['onCreated', 'onChanged', 'onErased']));
  api.fontSettings = { getFontList: method('fontSettings.getFontList', () => Promise.resolve([])) };
  api.tts = { speak: (text) => { try { speechSynthesis.speak(new SpeechSynthesisUtterance(text)); } catch (e) {} }, stop: () => { try { speechSynthesis.cancel(); } catch (e) {} }, getVoices: method('tts.getVoices', () => Promise.resolve([])) };
  api.privacy = { network: {}, services: {}, websites: {} };
  api.webRequest = events_('webRequest', ['onBeforeRequest', 'onBeforeSendHeaders', 'onSendHeaders', 'onHeadersReceived', 'onAuthRequired', 'onResponseStarted', 'onBeforeRedirect', 'onCompleted', 'onErrorOccurred']);
  api.webRequest.handlerBehaviorChanged = method('webRequest.handlerBehaviorChanged', () => Promise.resolve());

  // Tell Search this context exists, and (for the background) that it's
  // ready for the events that came before it was.
  transport.post({ t: 'hello', role, url });
  return api;
});
