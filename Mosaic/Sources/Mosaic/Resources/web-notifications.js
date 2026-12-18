(() => {
  if (typeof window === 'undefined' || window.top !== window) return;
  const proto = location.protocol;
  const host = location.hostname.toLowerCase();
  if (proto !== 'https:' && !(proto === 'http:' && (host === 'localhost' || host === '127.0.0.1' || host === '[::1]' || host === '::1'))) return;
  if (window.__mosaicNotificationsInstalled) return;
  const lockedDenied = window.__mosaicNotificationsDenied === true;
  try { delete window.__mosaicNotificationsDenied; } catch {}
  const handler = lockedDenied ? null : window.webkit?.messageHandlers?.mosaicNotifications;
  if (!lockedDenied && (!handler || typeof handler.postMessage !== 'function')) return;
  Object.defineProperty(window, '__mosaicNotificationsInstalled', { value: true });

  let currentPermission = lockedDenied ? 'denied' : 'default';
  const toAPIState = p => (p === 'granted' ? 'granted' : (p === 'denied' ? 'denied' : 'prompt'));
  const instances = new Map();
  const statusRefs = new Set();
  const MAX_INSTANCES = 200;
  let seq = 1;

  const fireEvent = (instance, kind) => {
    const ev = new Event(kind);
    instance.dispatchEvent(ev);
    const prop = instance['on' + kind];
    if (typeof prop === 'function') {
      try { prop.call(instance, ev); } catch (err) { console.error(err); }
    }
  };

  const updatePermission = next => {
    if (next !== 'default' && next !== 'granted' && next !== 'denied') return;
    if (next === currentPermission) return;
    currentPermission = next;
    const apiState = toAPIState(next);
    for (const ref of Array.from(statusRefs)) {
      const status = ref.deref();
      if (!status) statusRefs.delete(ref);
      else status._setState(apiState);
    }
  };

  if (!lockedDenied) {
    Object.defineProperty(window, '__mosaicSetNotificationPermission', { value: updatePermission, configurable: true });
    Object.defineProperty(window, '__mosaicNotificationEvent', {
      value: (id, kind) => {
        const inst = instances.get(String(id));
        if (!inst) return;
        if (kind === 'close' || kind === 'click') {
          instances.delete(String(id));
          inst._closed = true;
        }
        fireEvent(inst, kind);
      },
      configurable: true,
    });
  }

  class MosaicNotification extends EventTarget {
    static get permission() { return currentPermission; }
    static get maxActions() { return 0; }
    static requestPermission(callback) {
      if (lockedDenied) {
        if (typeof callback === 'function') queueMicrotask(() => { try { callback('denied'); } catch {} });
        return Promise.resolve('denied');
      }
      const promise = Promise.resolve(handler.postMessage({ type: 'requestPermission' }))
        .then(res => {
          const perm = (res && typeof res.permission === 'string') ? res.permission : currentPermission;
          updatePermission(perm);
          return currentPermission;
        })
        .catch(() => currentPermission);
      if (typeof callback === 'function') promise.then(p => { try { callback(p); } catch {} });
      return promise;
    }

    constructor(title, options = {}) {
      if (arguments.length < 1) throw new TypeError("Failed to construct 'Notification': 1 argument required.");
      super();
      const opts = (options && typeof options === 'object') ? options : {};
      this.title = String(title);
      this.body = opts.body == null ? '' : String(opts.body);
      this.tag = opts.tag == null ? '' : String(opts.tag);
      this.icon = opts.icon == null ? '' : String(opts.icon);
      this.badge = opts.badge == null ? '' : String(opts.badge);
      this.dir = opts.dir == null ? 'auto' : String(opts.dir);
      this.lang = opts.lang == null ? '' : String(opts.lang);
      this.silent = Boolean(opts.silent);
      this.requireInteraction = Boolean(opts.requireInteraction);
      this.data = 'data' in opts ? opts.data : null;
      this.timestamp = typeof opts.timestamp === 'number' ? opts.timestamp : Date.now();
      this.onclick = null;
      this.onshow = null;
      this.onclose = null;
      this.onerror = null;
      this._id = (typeof crypto?.randomUUID === 'function') ? crypto.randomUUID() : `${Date.now()}-${seq++}-${Math.random().toString(36).slice(2)}`;
      this._closed = false;

      if (currentPermission !== 'granted') {
        queueMicrotask(() => fireEvent(this, 'error'));
        return;
      }
      if (this.tag) {
        for (const [oldId, oldInst] of instances) {
          if (oldInst.tag === this.tag) { instances.delete(oldId); oldInst._closed = true; break; }
        }
      }
      instances.set(this._id, this);
      while (instances.size > MAX_INSTANCES) {
        const oldest = instances.keys().next().value;
        if (oldest === undefined) break;
        instances.delete(oldest);
      }
      Promise.resolve(handler.postMessage({
        type: 'show',
        id: this._id,
        title: this.title,
        body: this.body,
        tag: this.tag,
        silent: this.silent,
      })).then(res => {
        if (this._closed) return;
        if (res && res.ok) {
          fireEvent(this, 'show');
        } else {
          instances.delete(this._id);
          fireEvent(this, 'error');
        }
      }).catch(() => {
        instances.delete(this._id);
        if (!this._closed) fireEvent(this, 'error');
      });
    }

    close() {
      if (lockedDenied || this._closed) return;
      this._closed = true;
      instances.delete(this._id);
      Promise.resolve(handler.postMessage({ type: 'close', id: this._id })).catch(() => {});
      queueMicrotask(() => fireEvent(this, 'close'));
    }
  }

  try {
    Object.defineProperty(window, 'Notification', { value: MosaicNotification, writable: true, configurable: true });
  } catch {
    try { window.Notification = MosaicNotification; } catch {}
  }

  if (navigator.permissions && typeof navigator.permissions.query === 'function') {
    const origQuery = navigator.permissions.query.bind(navigator.permissions);
    class MosaicPermissionStatus extends EventTarget {
      constructor(state) {
        super();
        this.name = 'notifications';
        this._state = state;
        this.onchange = null;
      }
      get state() { return this._state; }
      _setState(next) {
        if (next === this._state) return;
        this._state = next;
        fireEvent(this, 'change');
      }
    }
    try {
      Object.defineProperty(navigator.permissions, 'query', {
        value: desc => {
          if (desc && desc.name === 'notifications') {
            const makeStatus = () => {
              const st = new MosaicPermissionStatus(toAPIState(currentPermission));
              statusRefs.add(new WeakRef(st));
              return st;
            };
            if (lockedDenied) return Promise.resolve(makeStatus());
            return Promise.resolve(handler.postMessage({ type: 'query' }))
              .then(res => { if (res && typeof res.permission === 'string') updatePermission(res.permission); return makeStatus(); })
              .catch(makeStatus);
          }
          return origQuery(desc);
        },
        writable: true,
        configurable: true,
      });
    } catch {}
  }
})();
