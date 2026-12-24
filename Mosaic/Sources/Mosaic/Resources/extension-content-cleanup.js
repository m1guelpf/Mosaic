(() => {
  if (globalThis.__mosaicContentCleanupInstalled) return;
  globalThis.__mosaicContentCleanupInstalled = true;

  const targets = [globalThis.browser, globalThis.chrome].filter(
    (ns, i, a) => ns && typeof ns === 'object' && a.indexOf(ns) === i
  );
  if (!targets.length) return;

  const tracked = new Map();
  let discarded = false;

  const defineProp = (obj, key, value) => {
    try { obj[key] = value; if (obj[key] === value) return true; } catch {}
    try { Object.defineProperty(obj, key, { value, writable: true, configurable: true, enumerable: true }); return obj[key] === value; }
    catch { return false; }
  };
  const chromeRuntime = globalThis.chrome?.runtime;
  if (chromeRuntime?.getURL) defineProp(chromeRuntime, 'getURL', chromeRuntime.getURL.bind(chromeRuntime));

  const patched = new Set();
  const wrap = host => {
    if (!host || typeof host.addListener !== 'function' || typeof host.removeListener !== 'function') return false;
    if (patched.has(host)) return true;
    const { addListener: origAdd, removeListener: origRemove } = host;
    const addListener = function (fn, ...rest) {
      if (discarded) return;
      const res = origAdd.call(this, fn, ...rest);
      if (typeof fn === 'function') {
        let listeners = tracked.get(this);
        if (!listeners) {
          if (tracked.size >= 16) {
            for (const [ev] of tracked) {
              try { if (ev.hasListeners?.() === false) tracked.delete(ev); } catch {}
            }
          }
          tracked.set(this, listeners = new Set());
        }
        listeners.add(fn);
      }
      return res;
    };
    const removeListener = function (fn, ...rest) {
      const res = origRemove.call(this, fn, ...rest);
      if (!discarded && typeof fn === 'function') {
        for (const [ev, listeners] of tracked) {
          if (!listeners.has(fn)) continue;
          let gone = ev === this;
          if (!gone) try { gone = typeof ev.hasListener === 'function' && !ev.hasListener(fn); } catch {}
          if (gone && listeners.delete(fn) && !listeners.size) tracked.delete(ev);
        }
      }
      return res;
    };
    if (!defineProp(host, 'addListener', addListener) || !defineProp(host, 'removeListener', removeListener)) {
      defineProp(host, 'addListener', origAdd);
      return false;
    }
    patched.add(host);
    return true;
  };

  const patchProto = ev => {
    const proto = Object.getPrototypeOf(ev);
    return Boolean(
      proto && proto !== Object.prototype
      && !Object.hasOwn(ev, 'addListener') && !Object.hasOwn(ev, 'removeListener')
      && wrap(proto)
    );
  };

  const probes = [
    ns => ns.runtime?.onMessage,
    ns => ns.runtime?.onConnect,
    ns => ns.storage?.onChanged,
    ns => ns.storage?.local?.onChanged,
    ns => ns.storage?.sync?.onChanged,
    ns => ns.storage?.session?.onChanged,
  ];
  for (const ns of targets) {
    for (const probe of probes) {
      let ev;
      try { ev = probe(ns); } catch { continue; }
      if (!ev || typeof ev !== 'object') continue;
      if (patchProto(ev)) break;
      wrap(ev);
    }
  }

  globalThis.addEventListener?.('pagehide', event => {
    if (event.persisted) return;
    discarded = true;
    const entries = Array.from(tracked);
    tracked.clear();
    for (const [ev, listeners] of entries) {
      for (const fn of listeners) {
        try { ev.removeListener(fn); } catch {}
      }
    }
  }, { capture: true });
})();
