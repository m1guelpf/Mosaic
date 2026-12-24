  if (globalThis.__mosaicCompatInstalled) return;
  globalThis.__mosaicCompatInstalled = true;

  const targets = [globalThis.browser, globalThis.chrome].filter((ns, i, a) => ns && typeof ns === 'object' && a.indexOf(ns) === i);
  if (!targets.length) return;
  const runtime = targets[0].runtime;

  const defineProp = (obj, key, value) => {
    try { obj[key] = value; if (obj[key] === value) return true; } catch {}
    try { Object.defineProperty(obj, key, { value, writable: true, configurable: true, enumerable: true }); return obj[key] === value; }
    catch { return false; }
  };
  const chromeRuntime = globalThis.chrome?.runtime;
  if (chromeRuntime?.getURL) defineProp(chromeRuntime, 'getURL', chromeRuntime.getURL.bind(chromeRuntime));

  // Keep patched WebKit wrapper objects strongly reachable so JSC GC cannot drop expando properties.
  const pinnedWrappers = [];
  try { Object.defineProperty(globalThis, '__mosaicCompatPinned', { value: pinnedWrappers }); } catch {}

  const pinOwnProp = (obj, key, value) => {
    pinnedWrappers.push(value);
    try { Object.defineProperty(obj, key, { value, writable: true, configurable: true, enumerable: true }); return obj[key] === value; }
    catch { return defineProp(obj, key, value); }
  };

  const installAPI = (name, api, subKey) => {
    for (const ns of targets) {
      if (!ns[name]) defineProp(ns, name, api);
      else if (subKey && !ns[name][subKey]) defineProp(ns[name], subKey, api[subKey]);
    }
  };

  const proxyOverrides = (target, overrides) => new Proxy(target, {
    get(t, p) {
      if (Object.hasOwn(overrides, p) && overrides[p] !== undefined) return overrides[p];
      const v = Reflect.get(t, p, t);
      return typeof v === 'function' ? v.bind(t) : v;
    },
  });

  function patchObj(parent, key, target, overrides, seen) {
    seen?.add(target);
    let ok = true;
    for (const [k, v] of Object.entries(overrides)) {
      if (v !== undefined && !defineProp(target, k, v)) ok = false;
    }
    if (ok) { pinOwnProp(parent, key, target); return true; }
    const proxied = proxyOverrides(target, overrides);
    seen?.add(proxied);
    pinnedWrappers.push(target);
    return pinOwnProp(parent, key, proxied) ? true : proxied;
  }

  function patchSubEvent(ns, apiName, eventName, eventObj, createIfMissing = false) {
    const existing = ns[apiName];
    if (!existing) { if (createIfMissing) pinOwnProp(ns, apiName, { [eventName]: eventObj }); return; }
    if (patchObj(ns, apiName, existing, { [eventName]: eventObj }) !== true && existing[eventName]) {
      pinnedWrappers.push(existing[eventName]);
      for (const m of ['addListener', 'removeListener', 'hasListener', 'hasListeners']) defineProp(existing[eventName], m, eventObj[m]);
    }
  }

  // Unified wire protocol: RPC { id, method, params } <-> { replyTo, result?, error? }; events { event, args }
  const eventHandlers = new Map(), portBackedEvents = [], activeSockets = new Map(), pending = new Map();
  let nextReqId = 1, nextWsId = 1, port = null, authEvent = null;

  const post = msg => { try { ensurePort().postMessage(msg); return true; } catch { return false; } };
  const emitPort = (event, ...args) => post({ event, args });

  function makeEvent({ portBacked = false, mapEntry = fn => fn, onChange } = {}) {
    const entries = new Map();
    const api = {
      addListener(fn, ...extra) {
        if (typeof fn !== 'function') return;
        if (!entries.has(fn)) { entries.set(fn, mapEntry(fn, ...extra)); onChange?.(entries.size); }
        if (portBacked) try { ensurePort(); } catch {}
      },
      removeListener(fn) { if (entries.delete(fn)) onChange?.(entries.size); },
      hasListener: fn => entries.has(fn),
      hasListeners: () => entries.size > 0,
    };
    if (portBacked) portBackedEvents.push(entries);
    return {
      api, entries,
      emit(...args) { for (const fn of Array.from(entries.keys())) { try { fn(...args); } catch (err) { console.error('[Mosaic compat]', err); } } },
    };
  }

  const createBridgeEvent = name => { const ev = makeEvent({ portBacked: true }); eventHandlers.set(name, ev.emit); return ev.api; };
  const notifyAuthState = () => {
    if (port && CAPS.webRequestAuthProvider) try { port.postMessage({ event: 'webRequest.onAuthRequired.listening', args: [Boolean(authEvent?.entries.size)] }); } catch {}
  };

  function ensurePort() {
    if (port) return port;
    if (!runtime || typeof runtime.connectNative !== 'function') throw new Error('Mosaic compat bridge unavailable (missing connectNative).');
    const p = runtime.connectNative(PORT_ID);
    port = p;
    p.onMessage.addListener(handleMessage);
    p.onDisconnect.addListener(() => {
      if (port === p) port = null;
      for (const entry of pending.values()) entry.reject(new Error('Compat bridge disconnected.'));
      pending.clear();
      for (const ws of Array.from(activeSockets.values())) ws._handleClose(1006, '', false);
      activeSockets.clear();
      if (portBackedEvents.some(m => m.size > 0)) setTimeout(() => { try { ensurePort(); } catch {} }, 50);
    });
    notifyAuthState();
    return p;
  }

  const rpc = (method, params) => new Promise((resolve, reject) => {
    let p;
    try { p = ensurePort(); } catch (err) { reject(err); return; }
    const id = nextReqId++;
    pending.set(id, { resolve, reject });
    try { p.postMessage({ id, method, params: params ?? {} }); } catch (err) { pending.delete(id); reject(err); }
  });
  const settlePromise = (promise, cb) => typeof cb === 'function' ? void promise.then(res => cb(res), () => cb(undefined)) : promise;
  const callAPI = (method, params, cb) => settlePromise(rpc(method, params), cb);
  const settleLocal = (value, cb) => typeof cb === 'function' ? void queueMicrotask(() => cb(value)) : Promise.resolve(value);
  const optArg = (arg, cb, fallback = {}) => typeof arg === 'function' ? [fallback, arg] : [arg ?? fallback, cb];

  function matchesPattern(url, pattern) {
    if (pattern === '<all_urls>') return /^(https?|wss?|ftp|file):\/\//.test(url);
    const m = /^(\*|https?|wss?|ftp|file):\/\/([^/]*)(\/.*)$/.exec(pattern);
    if (!m) return false;
    let parsed;
    try { parsed = new URL(url); } catch { return false; }
    const [, scheme, host, path] = m;
    const uScheme = parsed.protocol.slice(0, -1).toLowerCase();
    if (scheme === '*' ? (uScheme !== 'http' && uScheme !== 'https') : uScheme !== scheme.toLowerCase()) return false;
    const uHost = parsed.hostname.toLowerCase();
    if (host && host !== '*') {
      const h = host.toLowerCase();
      if (h.startsWith('*.')) { const s = h.slice(2); if (uHost !== s && !uHost.endsWith('.' + s)) return false; }
      else if (uHost !== h) return false;
    }
    return new RegExp('^' + path.replace(/[.*+?^${}()|[\]\\]/g, '\\$&').replace(/\\\*/g, '.*') + '$').test(parsed.pathname + parsed.search);
  }

  const matchesFilter = (url, type, filter) =>
    !filter
    || ((!Array.isArray(filter.types) || !filter.types.length || filter.types.includes(type))
      && (!Array.isArray(filter.urls) || !filter.urls.length || filter.urls.some(p => matchesPattern(url, p))));

  const URL_OPS = [['Equals', (v, t) => v === t], ['Contains', (v, t) => v.includes(t)], ['Prefix', (v, t) => v.startsWith(t)], ['Suffix', (v, t) => v.endsWith(t)]];
  function compileUrlFilters(filter) {
    if (!filter || !Array.isArray(filter.url)) return filter || null;
    return {
      ...filter,
      url: filter.url.map(f => {
        if (!f || typeof f !== 'object') return f;
        const compiled = { ...f };
        if (f.urlMatches !== undefined) try { compiled._urlRe = new RegExp(f.urlMatches); } catch { compiled._urlRe = false; }
        if (f.originAndPathMatches !== undefined) try { compiled._originPathRe = new RegExp(f.originAndPathMatches); } catch { compiled._originPathRe = false; }
        return compiled;
      }),
    };
  }
  function matchesUrlFilter(url, f) {
    if (!f || typeof f !== 'object') return true;
    let parsed;
    try { parsed = new URL(url); } catch { return false; }
    const scheme = parsed.protocol.slice(0, -1).toLowerCase();
    const parts = { url, host: parsed.hostname.toLowerCase(), path: parsed.pathname, query: parsed.search.replace(/^\?/, '') };
    for (const [field, val] of Object.entries(parts)) {
      for (const [suffix, test] of URL_OPS) {
        const exp = f[field + suffix];
        if (exp !== undefined && !test(val, field === 'host' ? String(exp).toLowerCase() : exp)) return false;
      }
    }
    if (f._urlRe !== undefined && (!f._urlRe || !f._urlRe.test(url))) return false;
    if (f._originPathRe !== undefined && (!f._originPathRe || !f._originPathRe.test(parsed.origin + parsed.pathname))) return false;
    if (Array.isArray(f.schemes) && !f.schemes.includes(scheme)) return false;
    if (Array.isArray(f.ports)) {
      const portNum = parsed.port ? Number(parsed.port) : (scheme === 'https' ? 443 : scheme === 'http' ? 80 : 0);
      if (!f.ports.some(p => Array.isArray(p) ? (portNum >= p[0] && portNum <= p[1]) : portNum === p)) return false;
    }
    return true;
  }

  const callWebExt = (obj, method, arg) => typeof obj?.[method] !== 'function' ? Promise.resolve(null) : new Promise(resolve => {
    let settled = false;
    const done = v => { if (!settled) { settled = true; resolve(v); } };
    try {
      const maybe = obj[method](arg, done);
      if (maybe && typeof maybe.then === 'function') maybe.then(done, () => done(null));
    } catch { done(null); }
  });

  async function resolveTabId(meta, preloadedWins) {
    if (!meta) return -1;
    const pick = list => {
      if (!Array.isArray(list)) return -1;
      const byIdx = typeof meta.tabIndex === 'number' && meta.tabIndex >= 0 ? list.find(t => t.index === meta.tabIndex) : null;
      if (typeof byIdx?.id === 'number') return byIdx.id;
      const active = meta.isActive ? list.find(t => t.active) : null;
      return typeof active?.id === 'number' ? active.id : -1;
    };
    try {
      const allWins = preloadedWins !== undefined ? preloadedWins : await callWebExt(targets[0].windows, 'getAll', { populate: true });
      if (Array.isArray(allWins) && allWins.length) {
        const scoped = meta.incognito !== undefined ? allWins.filter(w => Boolean(w.incognito) === Boolean(meta.incognito)) : allWins;
        const wins = scoped.length ? scoped : allWins;
        if (meta.isPopup) {
          const popups = wins.filter(w => w.type === 'popup');
          const chosen = (meta.url && popups.find(w => w.tabs?.some(t => t.url === meta.url || t.pendingUrl === meta.url)))
            || popups[typeof meta.popupIndex === 'number' ? meta.popupIndex : popups.length - 1]
            || popups[popups.length - 1];
          return typeof chosen?.tabs?.[0]?.id === 'number' ? chosen.tabs[0].id : -1;
        }
        const found = pick((wins.find(w => w.type === 'normal') || wins[0])?.tabs);
        if (found >= 0) return found;
      }
      return pick(await callWebExt(targets[0].tabs, 'query', {}));
    } catch { return -1; }
  }

  async function handleAuthCall(callId, params) {
    let result = {};
    try {
      if (authEvent?.entries.size) {
        const details = params.details || {};
        details.tabId = await resolveTabId(params.tabMeta);
        for (const entry of Array.from(authEvent.entries.values())) {
          if (!matchesFilter(details.url || '', details.type || 'other', entry.filter)) continue;
          const isAsync = entry.extra.includes('asyncBlocking');
          const res = await new Promise(resolve => {
            let settled = false;
            const done = val => { if (!settled) { settled = true; resolve(val && typeof val === 'object' ? val : {}); } };
            try {
              const ret = isAsync ? entry.fn(details, done) : entry.fn(details);
              if (ret && typeof ret.then === 'function') ret.then(done, () => done({}));
              else if (!isAsync || (ret && typeof ret === 'object')) done(ret);
            } catch { done({}); }
          });
          if (res.cancel === true || res.authCredentials) { result = res; break; }
        }
      }
    } catch {}
    post({ replyTo: callId, result });
  }

  function handleMessage(msg) {
    if (!msg || typeof msg !== 'object') return;
    if (msg.replyTo !== undefined) {
      const entry = pending.get(msg.replyTo);
      if (!entry) return;
      pending.delete(msg.replyTo);
      if (msg.error) entry.reject(new Error(String(msg.error))); else entry.resolve(msg.result);
      return;
    }
    if (msg.id !== undefined && msg.method === 'webRequest.onAuthRequired') { void handleAuthCall(msg.id, msg.params || {}); return; }
    if (msg.event) {
      const args = Array.isArray(msg.args) ? msg.args : [];
      if (msg.event.startsWith('ws.')) activeSockets.get(args[0])?._handleBridgeEvent(msg.event.slice(3), args);
      else eventHandlers.get(msg.event)?.(...args);
    }
  }

  const toBase64 = bytes => bytes.toBase64();
  const fromBase64 = b64 => Uint8Array.fromBase64(b64);
  const viewToBase64 = data => ArrayBuffer.isView(data)
    ? toBase64(new Uint8Array(data.buffer, data.byteOffset, data.byteLength))
    : data instanceof ArrayBuffer ? toBase64(new Uint8Array(data)) : null;

  async function blobURLToDataURL(url) {
    const blob = await (await fetch(url)).blob();
    if (blob.size > 64 * 1024 * 1024) throw new Error('Blob download exceeds 64 MB limit.');
    return `data:${blob.type || 'application/octet-stream'};base64,${toBase64(new Uint8Array(await blob.arrayBuffer()))}`;
  }

  if (CAPS.notifications) {
    const api = {
      create(a, b, c) {
        const isID = typeof a === 'string';
        return callAPI('notifications.create', { id: isID ? a : '', options: (isID ? b : a) || {} }, isID ? c : b);
      },
      update: (id, options, cb) => callAPI('notifications.update', { id: String(id ?? ''), options: options || {} }, cb),
      clear: (id, cb) => callAPI('notifications.clear', { id: String(id ?? '') }, cb),
    };
    for (const k of ['getAll', 'getPermissionLevel']) api[k] = cb => callAPI('notifications.' + k, {}, cb);
    for (const ev of ['onClicked', 'onButtonClicked', 'onClosed']) api[ev] = createBridgeEvent('notifications.' + ev);
    installAPI('notifications', api);
  }

  if (CAPS.webRequestAuthProvider) {
    authEvent = makeEvent({
      portBacked: true,
      mapEntry: (fn, filter, extraInfoSpec) => ({ fn, filter: filter || null, extra: Array.isArray(extraInfoSpec) ? extraInfoSpec : [] }),
      onChange: () => notifyAuthState(),
    });
    for (const ns of targets) patchSubEvent(ns, 'webRequest', 'onAuthRequired', authEvent.api, true);
  }

  const RELAY_APIS = new Set(['declarativeNetRequest', 'cookies']);
  const FORBIDDEN_RELAY_KEYS = new Set(['__proto__', 'constructor', 'prototype']);
  const isRelayMsg = msg => Boolean(msg && typeof msg === 'object' && msg.__mosaicExtRelay === 1 && RELAY_APIS.has(msg.api) && typeof msg.method === 'string');
  const eventFilterStates = new Map(), wrappedStorageAreas = new WeakSet(), wrappedPermissions = new WeakSet();
  const stripOriginPort = p => typeof p === 'string'
    ? p.replace(/^(\*|https?|wss?|ftp):\/\/(\[[^\]]+\]|[^/:]+):\d+(\/.*)?$/i, '$1://$2$3')
    : p;

  function wrapEventFilter(ns, apiName, eventName, predicate) {
    const api = ns[apiName], ev = api?.[eventName], stateKey = `${apiName}.${eventName}`;
    let state = eventFilterStates.get(stateKey);
    if (!state) { state = { wrapped: new WeakSet(), listeners: new WeakMap() }; eventFilterStates.set(stateKey, state); }
    if (!ev || typeof ev.addListener !== 'function' || state.wrapped.has(ev)) return;
    const origAdd = ev.addListener.bind(ev);
    const origRemove = typeof ev.removeListener === 'function' ? ev.removeListener.bind(ev) : null;
    const origHas = typeof ev.hasListener === 'function' ? ev.hasListener.bind(ev) : null;
    const overrides = {
      addListener(fn, ...rest) {
        if (typeof fn !== 'function') return;
        let wrapped = state.listeners.get(fn);
        if (!wrapped) { wrapped = (...args) => (predicate(...args) ? fn(...args) : undefined); state.listeners.set(fn, wrapped); }
        return origAdd(wrapped, ...rest);
      },
      removeListener: origRemove ? (fn, ...rest) => origRemove(state.listeners.get(fn) || fn, ...rest) : undefined,
      hasListener: origHas ? (fn, ...rest) => origHas(state.listeners.get(fn) || fn, ...rest) : undefined,
    };
    const res = patchObj(api, eventName, ev, overrides, state.wrapped);
    if (res === true) pinOwnProp(ns, apiName, api); else patchSubEvent(ns, apiName, eventName, res);
  }

  // Relay declarativeNetRequest and cookies calls from embedded chrome-extension:// subframes
  // running in regular tab WebContent processes (WebKit 27 terminates non-extension processes on these IPCs).
  const isServiceWorker = typeof ServiceWorkerGlobalScope !== 'undefined' && globalThis instanceof ServiceWorkerGlobalScope;
  if (isServiceWorker && typeof runtime?.onMessage?.addListener === 'function') {
    const extensionBaseURL = typeof runtime.getURL === 'function' ? runtime.getURL('/') : '';
    runtime.onMessage.addListener((msg, sender, sendResponse) => {
      if (!isRelayMsg(msg)) return false;
      if (!extensionBaseURL || sender?.id !== runtime.id || typeof sender?.url !== 'string' || !sender.url.startsWith(extensionBaseURL)) {
        sendResponse({ ok: false, error: 'Unauthorized embedded extension relay sender.' });
        return false;
      }
      const apiObj = targets[0][msg.api], method = msg.method;
      if (!apiObj || FORBIDDEN_RELAY_KEYS.has(method) || method.startsWith('on') || typeof apiObj[method] !== 'function') {
        sendResponse({ ok: false, error: `${msg.api}.${method} is unavailable.` });
        return false;
      }
      Promise.resolve()
        .then(() => apiObj[method](...(Array.isArray(msg.args) ? msg.args : [])))
        .then(value => sendResponse({ ok: true, value }), err => sendResponse({ ok: false, error: err?.message || String(err) }));
      return true;
    });
    for (const ns of targets) wrapEventFilter(ns, 'runtime', 'onMessage', msg => !isRelayMsg(msg));
  }

  const nativePatchers = [];
  const updateAvailable = makeEvent().api;
  nativePatchers.push(() => {
    for (const ns of targets) {
      if (ns.runtime && !ns.runtime.onUpdateAvailable) patchSubEvent(ns, 'runtime', 'onUpdateAvailable', updateAvailable);
      // WebKit fires runtime.onInstalled({ reason: 'install' }) whenever load() runs >5s after controller init;
      // drop spurious wake-up/reload installs while preserving real first installs and version updates.
      if (CAPS.suppressInstall) wrapEventFilter(ns, 'runtime', 'onInstalled', details => details?.reason !== 'install');
      // WebKit 27 bug: cookies.onChanged invokes listeners with zero arguments (changeInfo === undefined).
      wrapEventFilter(ns, 'cookies', 'onChanged', changeInfo => Boolean(changeInfo?.cookie));
      // Chrome ignores :port in permissions match patterns; WebKit rejects them as invalid patterns.
      const perms = ns.permissions;
      if (perms && !wrappedPermissions.has(perms)) {
        const overrides = {};
        for (const method of ['contains', 'request', 'remove']) {
          if (typeof perms[method] !== 'function') continue;
          const orig = perms[method].bind(perms);
          overrides[method] = (details, ...rest) => {
            if (details && Array.isArray(details.origins)) {
              const origins = details.origins.map(stripOriginPort);
              if (origins.some((o, i) => o !== details.origins[i])) {
                return orig({ ...details, origins: Array.from(new Set(origins)) }, ...rest);
              }
            }
            return orig(details, ...rest);
          };
        }
        if (Object.keys(overrides).length) patchObj(ns, 'permissions', perms, overrides, wrappedPermissions);
      }
      const storage = ns.storage;
      if (!storage) continue;
      // WebKit 27 bug: storage.{local,sync,session}.remove([]) fires onChanged with { oldValue } for every key.
      let wrappedAny = false;
      for (const areaName of ['local', 'sync', 'session']) {
        const area = storage[areaName];
        if (!area || typeof area.remove !== 'function' || wrappedStorageAreas.has(area)) continue;
        const origRemove = area.remove.bind(area);
        wrappedAny = true;
        patchObj(storage, areaName, area, {
          remove: (...args) => Array.isArray(args[0]) && args[0].length === 0 ? settleLocal(undefined, args[1]) : origRemove(...args),
        }, wrappedStorageAreas);
      }
      if (wrappedAny) pinOwnProp(ns, 'storage', storage);
    }
  });

  function dispatchUrlFiltered(entries, url, details, label) {
    for (const entry of Array.from(entries.values())) {
      const urls = entry.filter?.url;
      if (Array.isArray(urls) && urls.length && !urls.some(f => { try { return matchesUrlFilter(url, f); } catch { return false; } })) continue;
      try { entry.fn({ ...details }); } catch (err) { console.error(`[Mosaic compat] ${label}`, err); }
    }
  }

  if (CAPS.webNavigation) {
    const mapFilter = (fn, filter) => ({ fn, filter: compileUrlFilters(filter) });
    const navTarget = makeEvent({ portBacked: true, mapEntry: mapFilter });
    const lastTabURL = new Map();
    let historyHooked = false;
    const hookHistory = () => {
      if (historyHooked || !targets[0].tabs?.onUpdated) return;
      historyHooked = true;
      const ns = targets[0];
      ns.webNavigation?.onCommitted?.addListener(d => { if (d.frameId === 0 && typeof d.url === 'string') lastTabURL.set(d.tabId, d.url); });
      ns.tabs.onRemoved?.addListener(tabId => lastTabURL.delete(tabId));
      ns.tabs.onUpdated.addListener((tabId, changeInfo) => {
        const url = changeInfo?.url;
        if (!url) return;
        const prev = lastTabURL.get(tabId);
        lastTabURL.set(tabId, url);
        if (!prev || !historyUpdated.entries.size || prev.split('#')[0] === url.split('#')[0]) return;
        try { if (new URL(prev).origin !== new URL(url).origin) return; } catch { return; }
        dispatchUrlFiltered(historyUpdated.entries, url, { tabId, frameId: 0, parentFrameId: -1, url, timeStamp: Date.now() }, 'onHistoryStateUpdated');
      });
    };
    const historyUpdated = makeEvent({ mapEntry: mapFilter, onChange: size => { if (size > 0) hookHistory(); } });
    eventHandlers.set('webNavigation.onCreatedNavigationTarget', async (details = {}, sourceTabMeta, targetTabMeta) => {
      if (!navTarget.entries.size) return;
      try {
        const allWins = await callWebExt(targets[0].windows, 'getAll', { populate: true });
        details.sourceTabId = await resolveTabId(sourceTabMeta, allWins);
        details.tabId = await resolveTabId(targetTabMeta, allWins);
        if (details.tabId >= 0) dispatchUrlFiltered(navTarget.entries, details.url || '', details, 'onCreatedNavigationTarget');
      } catch {}
    });
    nativePatchers.push(() => {
      for (const ns of targets) {
        if (!ns.webNavigation) continue;
        if (!ns.webNavigation.onCreatedNavigationTarget) patchSubEvent(ns, 'webNavigation', 'onCreatedNavigationTarget', navTarget.api);
        if (!ns.webNavigation.onHistoryStateUpdated) patchSubEvent(ns, 'webNavigation', 'onHistoryStateUpdated', historyUpdated.api);
      }
    });
  }

  if (CAPS['storage.managed']) {
    const managedArea = {
      get: (keys, cb) => { const [k, fn] = optArg(keys, cb, null); return settleLocal(k && typeof k === 'object' && !Array.isArray(k) ? { ...k } : {}, fn); },
      getKeys: cb => settleLocal([], cb),
      getBytesInUse: (keys, cb) => settleLocal(0, optArg(keys, cb)[1]),
      onChanged: makeEvent().api,
    };
    nativePatchers.push(() => {
      for (const ns of targets) if (ns.storage && !ns.storage.managed) patchSubEvent(ns, 'storage', 'managed', managedArea);
    });
  }

  if (nativePatchers.length) {
    const apply = () => nativePatchers.forEach(fn => fn());
    apply();
    try { targets[0].permissions?.onAdded?.addListener(apply); } catch {}
  }

  if (CAPS.privacy) {
    const makeSetting = (initial = false) => {
      let value = initial, controlled = false;
      const change = makeEvent();
      const snap = () => ({ value, levelOfControl: controlled ? 'controlled_by_this_extension' : 'controllable_by_this_extension' });
      const set = (next, ctrl, cb) => {
        if (next !== value || ctrl !== controlled) { value = next; controlled = ctrl; change.emit(snap()); }
        return settleLocal(undefined, cb);
      };
      return {
        get: (d, cb) => settleLocal(snap(), optArg(d, cb)[1]),
        set: (d, cb) => set(Boolean(d?.value), true, cb),
        clear: (d, cb) => set(initial, false, optArg(d, cb)[1]),
        onChange: change.api,
      };
    };
    installAPI('privacy', {
      services: Object.fromEntries(['passwordSavingEnabled', 'autofillEnabled', 'autofillCreditCardEnabled', 'autofillAddressEnabled'].map(k => [k, makeSetting()])),
    }, 'services');
  }

  if (CAPS.downloads) {
    const api = {
      download(options, cb) {
        const opts = { ...(options || {}) };
        const p = typeof opts.url === 'string' && opts.url.startsWith('blob:')
          ? blobURLToDataURL(opts.url).then(url => rpc('downloads.download', { ...opts, url }))
          : rpc('downloads.download', opts);
        return settlePromise(p, cb);
      },
      showDefaultFolder() { void rpc('downloads.showDefaultFolder', {}).catch(() => {}); },
    };
    for (const k of ['search', 'erase']) api[k] = (q, cb) => { const [a, fn] = optArg(q, cb); return callAPI('downloads.' + k, a, fn); };
    for (const k of ['cancel', 'open', 'show', 'removeFile']) api[k] = (id, cb) => callAPI('downloads.' + k, { id }, cb);
    for (const ev of ['onCreated', 'onChanged', 'onErased']) api[ev] = createBridgeEvent('downloads.' + ev);
    installAPI('downloads', api);
  }

  // WebKit on macOS 27 synchronously deadlocks WKWebExtension Service Workers inside `new WebSocket(...)`.
  if (isServiceWorker && typeof globalThis.WebSocket === 'function') {
    const READY_STATES = { CONNECTING: 0, OPEN: 1, CLOSING: 2, CLOSED: 3 };
    class MosaicWebSocket extends EventTarget {
      protocol = ''; extensions = ''; bufferedAmount = 0; binaryType = 'blob'; readyState = 0;
      constructor(url, protocols) {
        super();
        let parsed;
        try { parsed = new URL(String(url)); } catch { throw new DOMException("Failed to construct 'WebSocket': The URL is invalid.", 'SyntaxError'); }
        if ((parsed.protocol !== 'ws:' && parsed.protocol !== 'wss:') || parsed.hash) throw new DOMException("Failed to construct 'WebSocket': Invalid WebSocket URL.", 'SyntaxError');
        const protoList = protocols === undefined ? [] : (Array.isArray(protocols) ? protocols.map(String) : [String(protocols)]);
        if (new Set(protoList).size !== protoList.length) throw new DOMException("Failed to construct 'WebSocket': Duplicate subprotocol.", 'SyntaxError');
        this._id = nextWsId++; this._origin = parsed.origin; this._handlers = Object.create(null); this.url = parsed.href;
        activeSockets.set(this._id, this);
        if (!emitPort('ws.open', this._id, parsed.href, protoList)) queueMicrotask(() => { this._handleError(); this._handleClose(1006, '', false); });
      }
      send(data) {
        if (this.readyState === 0) throw new DOMException("Failed to execute 'send' on 'WebSocket': Still in CONNECTING state.", 'InvalidStateError');
        if (this.readyState !== 1) return;
        if (typeof data === 'string') return void emitPort('ws.send', this._id, data, false);
        if (typeof Blob !== 'undefined' && data instanceof Blob) {
          return void data.arrayBuffer().then(buf => { if (this.readyState === 1) emitPort('ws.send', this._id, toBase64(new Uint8Array(buf)), true); });
        }
        const b64 = viewToBase64(data);
        emitPort('ws.send', this._id, b64 !== null ? b64 : String(data), b64 !== null);
      }
      close(code, reason = '') {
        if (code !== undefined && code !== 1000 && (code < 3000 || code > 4999)) throw new DOMException("Failed to execute 'close' on 'WebSocket': Invalid close code.", 'InvalidAccessError');
        if (this.readyState >= 2) return;
        this.readyState = 2;
        emitPort('ws.close', this._id, code ?? 1000, String(reason));
      }
      _handleBridgeEvent(kind, args) {
        if (kind === 'open' && this.readyState === 0) {
          this.readyState = 1; this.protocol = typeof args[1] === 'string' ? args[1] : ''; this.dispatchEvent(new Event('open'));
        } else if (kind === 'message' && this.readyState === 1) {
          const payload = args[2] ? (b => this.binaryType === 'arraybuffer' ? b.buffer : new Blob([b]))(fromBase64(String(args[1] || ''))) : args[1];
          this.dispatchEvent(new MessageEvent('message', { data: payload, origin: this._origin }));
        } else if (kind === 'error') { this._handleError(); }
        else if (kind === 'close') { this._handleClose(typeof args[1] === 'number' ? args[1] : 1006, String(args[2] || ''), Boolean(args[3])); }
      }
      _handleError() { if (this.readyState !== 3) this.dispatchEvent(new Event('error')); }
      _handleClose(code, reason, wasClean) {
        if (this.readyState === 3) return;
        this.readyState = 3; activeSockets.delete(this._id); this.dispatchEvent(new CloseEvent('close', { code, reason, wasClean }));
      }
    }
    Object.assign(MosaicWebSocket, READY_STATES);
    Object.assign(MosaicWebSocket.prototype, READY_STATES);
    for (const type of ['open', 'message', 'error', 'close']) {
      Object.defineProperty(MosaicWebSocket.prototype, 'on' + type, {
        configurable: true, enumerable: true,
        get() { return this._handlers[type] ?? null; },
        set(fn) {
          if (this._handlers[type]) this.removeEventListener(type, this._handlers[type]);
          this._handlers[type] = typeof fn === 'function' ? fn : null;
          if (this._handlers[type]) this.addEventListener(type, this._handlers[type]);
        },
      });
    }
    defineProp(globalThis, 'WebSocket', MosaicWebSocket);
  }

  // Relay cross-origin MV3 SW `fetch(..., { credentials: 'include' })` through the host bridge (gated by granted host access)
  // because WebKit 27 ITP strips third-party cookies for extension SW origins.
  if (isServiceWorker && typeof globalThis.fetch === 'function') {
    const origFetch = globalThis.fetch.bind(globalThis);
    const NULL_BODY_STATUSES = new Set([101, 204, 205, 304]);
    const makeAbortError = () => new DOMException('The operation was aborted.', 'AbortError');
    const buildResponse = res => {
      if (res.opaqueRedirect) {
        return {
          type: 'opaqueredirect', url: String(res.url || ''), redirected: false, status: 0, ok: false, statusText: '',
          headers: new Headers(), body: null, bodyUsed: false, clone: () => buildResponse(res),
          text: async () => '', json: async () => { throw new SyntaxError('Unexpected end of JSON input'); },
          arrayBuffer: async () => new ArrayBuffer(0), bytes: async () => new Uint8Array(0), blob: async () => new Blob([]),
        };
      }
      const status = typeof res.status === 'number' ? res.status : 200;
      const bodyBytes = NULL_BODY_STATUSES.has(status) ? null : (res.bodyBase64 ? fromBase64(res.bodyBase64) : new Uint8Array(0));
      const resp = new Response(bodyBytes, { status, statusText: typeof res.statusText === 'string' ? res.statusText : '', headers: Array.isArray(res.headers) ? res.headers : [] });
      try { Object.defineProperty(resp, 'url', { value: String(res.url || ''), configurable: true }); } catch {}
      try { Object.defineProperty(resp, 'redirected', { value: Boolean(res.redirected), configurable: true }); } catch {}
      return resp;
    };
    const mosaicFetch = async (input, init) => {
      const isReq = typeof Request !== 'undefined' && input instanceof Request;
      if ((init?.credentials ?? (isReq ? input.credentials : undefined)) !== 'include') return origFetch(input, init);
      if (typeof ReadableStream !== 'undefined' && init?.body instanceof ReadableStream) return origFetch(input, init);
      let req, parsed;
      try {
        req = new Request(isReq ? input.clone() : input, init);
        parsed = new URL(req.url, globalThis.location?.href);
      } catch { return origFetch(input, init); }
      if (parsed.protocol !== 'http:' && parsed.protocol !== 'https:') return origFetch(input, init);
      const signal = init?.signal ?? (isReq ? input.signal : null);
      if (signal?.aborted) throw makeAbortError();

      const headersObj = new Headers(isReq ? input.headers : undefined);
      if (init?.headers) new Headers(init.headers).forEach((v, k) => headersObj.set(k, v));
      const ct = req.headers.get('content-type');
      if (ct && !headersObj.has('content-type')) headersObj.set('content-type', ct);
      let bodyBase64 = null;
      if (req.method !== 'GET' && req.method !== 'HEAD') {
        try {
          const buf = await req.arrayBuffer();
          if (buf.byteLength) bodyBase64 = toBase64(new Uint8Array(buf));
        } catch { return origFetch(input, init); }
      }
      const headersList = [];
      headersObj.forEach((v, k) => headersList.push([k, v]));
      const rpcPromise = rpc('fetch.send', { url: parsed.href, method: req.method, headers: headersList, bodyBase64, redirect: req.redirect });
      let res;
      try {
        res = signal ? await new Promise((resolve, reject) => {
          const onAbort = () => reject(makeAbortError());
          signal.addEventListener('abort', onAbort, { once: true });
          rpcPromise.then(v => { signal.removeEventListener('abort', onAbort); resolve(v); }, e => { signal.removeEventListener('abort', onAbort); reject(e); });
        }) : await rpcPromise;
      } catch (err) {
        if (err?.name === 'AbortError') throw err;
        if (String(err?.message || '').includes('Compat bridge')) return origFetch(input, init);
        throw new TypeError('Load failed');
      }
      return res?.fallback ? origFetch(input, init) : buildResponse(res || {});
    };
    defineProp(globalThis, 'fetch', mosaicFetch);
  }
