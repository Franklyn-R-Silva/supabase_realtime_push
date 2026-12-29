// supabase_realtime_push on the web: the service worker (doc/contract.md §6).
//
// The browser's push service wakes it with an empty push. It reads the
// snapshot with the device's topic and secret, as the Android service does,
// and makes the shown notifications match it. The plugin registers it from the
// package's assets and talks to it with postMessage. What it keeps is in
// IndexedDB, the one storage both can read.

const STORE = 'kv';
let opened;

// Pushes and the page's calls run one at a time: a snapshot read before
// stop(forgetDevice: true) must not show or store anything after it, and an
// older snapshot must not land after a newer one.
let queue = Promise.resolve();
function serial(task) {
  const run = queue.then(task);
  queue = run.catch(() => {});
  return run;
}

// One get(key), put(value, key) or delete(key) on the store.
async function idb(method, ...args) {
  opened ??= new Promise((resolve, reject) => {
    const open = indexedDB.open('supabase_realtime_push', 1);
    open.onupgradeneeded = () => open.result.createObjectStore(STORE);
    open.onsuccess = () => resolve(open.result);
    open.onerror = () => reject(open.error);
  });
  const store = (await opened).transaction(STORE, method === 'get' ? 'readonly' : 'readwrite').objectStore(STORE);
  return new Promise((resolve, reject) => {
    const request = store[method](...args);
    request.onsuccess = () => resolve(request.result);
    request.onerror = () => reject(request.error);
  });
}

// 32 random bytes, base64url without padding (doc/contract.md §1).
function token() {
  const bytes = crypto.getRandomValues(new Uint8Array(32));
  return btoa(String.fromCharCode(...bytes)).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
}

// As the Android service: the key in apikey only, never as a bearer (doc/contract.md §3).
function rpc(state, name, params) {
  return fetch(`${state.supabaseUrl}/rest/v1/rpc/${name}`, {
    method: 'POST',
    headers: {
      apikey: state.publishableKey,
      'Content-Type': 'application/json',
      'Content-Profile': 'public',
      Accept: 'application/json',
    },
    body: JSON.stringify({ p_topic: state.topic, p_secret: state.secret, ...params }),
    // Android's 10 s: a read that hangs must not hold up the calls queued behind it.
    signal: AbortSignal.timeout(10000),
  });
}

async function unsubscribe() {
  await (await self.registration.pushManager.getSubscription())?.unsubscribe();
}

// Every window of the app: its pages are outside the worker's scope.
const windows = () => self.clients.matchAll({ type: 'window', includeUncontrolled: true });

// To the plugin in each window (lib/src/web.dart): the applied snapshot, or null once it is gone.
async function post(snapshot) {
  for (const client of await windows()) client.postMessage({ supabaseRealtimePushSnapshot: snapshot });
}

// What lastError() returns, worded as on Android: never a key, the secret or what a notification says.
const failed = (reason) => idb('put', { reason, at: Date.now() }, 'lastError');

async function closeAll() {
  for (const n of await self.registration.getNotifications()) n.close();
  await setBadge(0);
  await post(null);
}

// The installed app's icon badge (Badging API), where the browser has one. It never fails the apply.
async function setBadge(count) {
  try {
    await (count > 0 ? navigator.setAppBadge?.(count) : navigator.clearAppBadge?.());
  } catch {}
}

// The plugin's Android strings, in the browser's language.
const WORDS = {
  en: { read: 'Mark as read', unsent: 'Not sent' },
  pt: { read: 'Marcar como lida', unsent: 'Não enviada' },
  es: { read: 'Marcar como leída', unsent: 'No enviada' },
  fr: { read: 'Marquer comme lu', unsent: 'Non envoyée' },
  de: { read: 'Als gelesen markieren', unsent: 'Nicht gesendet' },
  it: { read: 'Segna come letto', unsent: 'Non inviata' },
};
const words = () => WORDS[navigator.language?.split('-')[0]] ?? WORDS.en;

// Android's buttons without Reply (doc/contract.md §11): the snapshot's in order, skipping one without a
// non-empty id and title or with a repeated id, 3 at most, then "Mark as read". Past the browser's
// maxActions (none where it shows no buttons), "Mark as read" goes first, then the last buttons.
function buttons(e) {
  const list = [];
  for (const a of Array.isArray(e.actions) ? e.actions : []) {
    if (typeof a?.id !== 'string' || !a.id || typeof a.title !== 'string' || !a.title) continue;
    if (!list.some((b) => b.action === `action:${a.id}`)) list.push({ action: `action:${a.id}`, title: a.title });
  }
  if (e.markRead === true) list.splice(3, Infinity, { action: 'read', title: words().read });
  return list.slice(0, Math.min(3, self.Notification?.maxActions ?? 0));
}

// Entry e in the browser's notifications, tag = id; a note ("Not sent") goes above its body.
function show(e, alert, note) {
  const https = (url) => (typeof url === 'string' && url.startsWith('https://') ? url : undefined);
  return self.registration.showNotification(e.title, {
    tag: e.id,
    body: [note, typeof e.body === 'string' ? e.body : ''].filter(Boolean).join('\n'),
    timestamp: typeof e.time === 'number' ? e.time : undefined,
    icon: https(e.largeIcon),
    image: https(e.image),
    silent: !alert,
    renotify: alert,
    actions: buttons(e),
    data: { id: e.id, revision: e.revision, data: e.data ?? {}, key: JSON.stringify(e) },
  });
}

// Keeps the listed ids and the 200 others with the highest revisions (doc/contract.md §4).
function prune(revisions, listed) {
  const others = Object.keys(revisions).filter((id) => !listed.has(id));
  others.sort((a, b) => revisions[b] - revisions[a]);
  for (const id of others.slice(200)) delete revisions[id];
}

// True when the read failed in a way a retry seconds later may fix, as on Android: a
// network error, the timeout, HTTP 5xx, 408 or 429. The shade stays as it is.
async function sync() {
  const state = await idb('get', 'state');
  if (state?.status !== 'running') return;
  const response = await rpc(state, state.snapshotFunction, {}).catch((error) => error);
  if (!(response instanceof Response)) {
    // TypeError offline, TimeoutError past the 10 s.
    await failed(`snapshot failed: ${response.name}`);
    return true;
  }
  if (!response.ok) {
    // PostgREST's error code, as Android adds it.
    const code = /"code"\s*:\s*"([A-Z0-9]{5,8})"/.exec(await response.text().catch(() => ''))?.[1];
    await failed(`snapshot failed: HTTP ${response.status}${code ? ` (${code})` : ''}`);
    return response.status >= 500 || response.status === 408 || response.status === 429;
  }
  const snapshot = await response.json().catch((error) => error);
  if (snapshot instanceof Error) {
    // A 200 that is not JSON, from a proxy say: SyntaxError.
    await failed(`snapshot failed: ${snapshot.name}`);
    return;
  }
  if (snapshot === null) {
    // Not registered: clear, and stop until the next start.
    await closeAll();
    await idb('put', { ...state, status: 'rejected' }, 'state');
    // As on Android: the next user, registered again with this pair, must not get these revisions.
    await idb('delete', 'memory');
    await unsubscribe().catch(() => {});
    return;
  }

  // What Android skips: an entry without a non-empty id, a revision or a
  // title, and a repeated id. It keeps the first 50.
  const entries = [];
  const listed = new Set();
  for (const e of Array.isArray(snapshot.notifications) ? snapshot.notifications : []) {
    if (entries.length === 50) break;
    if (typeof e?.id !== 'string' || !e.id || listed.has(e.id)) continue;
    if (typeof e.revision !== 'number' || typeof e.title !== 'string') continue;
    listed.add(e.id);
    entries.push(e);
  }

  // setFocus: the entry the user looks at in a focused window stays out, as on Android.
  const focus = await idb('get', 'focus');
  const looked = (await windows()).some((w) => w.focused && w.id === focus?.client) ? focus.id : undefined;
  const memory = (await idb('get', 'memory')) ?? { alerted: {}, dismissed: {} };
  // Woken by a push, so granted, unless the user blocked it since and the browser kept the subscription:
  // showNotification would throw, so nothing shows, and the rest goes on, as on Android.
  const granted = (self.Notification?.permission ?? 'granted') === 'granted';
  const shown = await self.registration.getNotifications();
  for (const n of shown) if (!listed.has(n.tag)) n.close();
  for (const e of entries) {
    const old = shown.find((n) => n.tag === e.id);
    if (e.revision > (memory.dismissed[e.id] ?? -Infinity)) delete memory.dismissed[e.id];
    // Swiped or tapped at this revision, or expired (on this browser's clock): left out.
    if (e.id in memory.dismissed || (typeof e.expiresAt === 'number' && e.expiresAt <= Date.now())) {
      old?.close();
      continue;
    }
    if (e.id === looked) {
      old?.close();
      // Seen on screen: it comes back without ringing once the window loses focus.
      memory.alerted[e.id] = Math.max(e.revision, memory.alerted[e.id] ?? e.revision);
      continue;
    }
    if (old?.data?.key === JSON.stringify(e)) continue;
    const alert = !e.silent && e.revision > (memory.alerted[e.id] ?? -Infinity);
    memory.alerted[e.id] = Math.max(e.revision, memory.alerted[e.id] ?? e.revision);
    if (granted) await show(e, alert);
  }
  prune(memory.alerted, listed);
  prune(memory.dismissed, listed);
  await idb('put', memory, 'memory');
  const badge = typeof snapshot.badge === 'number' ? Math.max(0, Math.trunc(snapshot.badge)) : null;
  await setBadge(badge ?? 0);
  await idb('delete', 'lastError');
  // In memory only on the page, as on Android: it is what the notifications say.
  await post({
    badge,
    notifications: entries.map((e) => ({
      id: e.id,
      revision: e.revision,
      title: e.title,
      body: typeof e.body === 'string' ? e.body : null,
      data: JSON.stringify(e.data ?? {}),
      silent: e.silent === true,
    })),
  });
  await report(state, granted).catch(() => {});
}

// What the browser tells device health (doc/contract.md §7), sent when it differs from the last one
// sent: a network error, 5xx, 408 or 429 tries again after the next snapshot, any other answer counts.
async function report(state, notifications) {
  const info = { notifications, locale: navigator.language, timeZone: Intl.DateTimeFormat().resolvedOptions().timeZone };
  const key = JSON.stringify(info);
  if ((await idb('get', 'reported')) === key) return;
  const { status } = await rpc(state, 'realtime_push_report', { p_info: info });
  if (status < 500 && status !== 408 && status !== 429) await idb('put', key, 'reported');
}

// A swipe or a tap hides the notification until its revision grows (doc/contract.md §4).
async function dismiss({ id, revision }) {
  // After stop(forgetDevice: true): the memory to come is the next user's.
  if (!(await idb('get', 'state'))) return;
  const memory = (await idb('get', 'memory')) ?? { alerted: {}, dismissed: {} };
  memory.dismissed[id] = revision;
  await idb('put', memory, 'memory');
}

// "Mark as read" or one of the snapshot's buttons (doc/contract.md §10, §11), without opening the app.
// Dismissed at once, as a tap: a push the call itself causes must not bring it back while it is in flight.
async function act(data, action) {
  await serial(() => dismiss(data));
  const state = await idb('get', 'state');
  // Missing only after stop(forgetDevice: true): no device left to send it for.
  if (!state) return;
  const response = await (action === 'read'
    ? rpc(state, 'realtime_push_read', { p_id: data.id })
    : rpc(state, 'realtime_push_action', { p_id: data.id, p_action: action.slice('action:'.length) })
  ).catch(() => null);
  // A failed read stays dismissed, as a swipe. A button counts as sent only on true, as on Android.
  if (action === 'read' || (response?.ok && (await response.text().catch(() => '')).trim() === 'true')) return;
  await serial(() => notSent(JSON.parse(data.key), state.topic));
}

// A button whose call failed: back, alerting, with "Not sent" and its buttons to try again, until the
// snapshot changes or removes it. Not after a stop, which cleared the notifications, nor once expired,
// nor for the pair a sign-out forgot meanwhile: the next user's start must not get the previous user's.
async function notSent(e, topic) {
  const state = await idb('get', 'state');
  if (state?.status !== 'running' || state.topic !== topic) return;
  if (typeof e.expiresAt === 'number' && e.expiresAt <= Date.now()) return;
  const memory = (await idb('get', 'memory')) ?? { alerted: {}, dismissed: {} };
  // Undoes the click's dismissal, or the same snapshot would close it again.
  if (memory.dismissed[e.id] === e.revision) delete memory.dismissed[e.id];
  await idb('put', memory, 'memory');
  await show(e, true, words().unsent);
}

// The page's calls (lib/src/web.dart); the reply goes back on the port.
async function command(message, source) {
  const state = await idb('get', 'state');
  switch (message.method) {
    case 'device':
      if (state) return { topic: state.topic, secret: state.secret };
      await idb('put', { topic: token(), secret: token(), status: 'unregistered' }, 'state');
      return command(message);
    case 'status':
      return state ? state.status : 'unregistered';
    case 'start': {
      if (!state) throw new Error('no device: call device() first');
      const next = {
        ...state,
        status: 'running',
        supabaseUrl: message.supabaseUrl.replace(/\/+$/, ''),
        publishableKey: message.publishableKey,
        snapshotFunction: message.snapshotFunction,
        appUrl: message.appUrl,
      };
      // The row may be new (registered again after rejected): the first report after start always goes.
      await idb('delete', 'reported');
      if (!message.notifications) {
        // Refused in the page: device health says "notifications off" for this browser.
        await report(next, false).catch(() => {});
        throw new Error('notification permission not granted');
      }
      await idb('put', next, 'state');
      const options = {
        userVisibleOnly: true,
        applicationServerKey: Uint8Array.from(
          atob(message.webPushPublicKey.replace(/-/g, '+').replace(/_/g, '/')),
          (c) => c.charCodeAt(0),
        ),
      };
      let subscription;
      try {
        subscription = await self.registration.pushManager.subscribe(options);
      } catch (error) {
        // Subscribed with another key before: that subscription has to go first.
        await unsubscribe();
        subscription = await self.registration.pushManager.subscribe(options);
      }
      const response = await rpc(next, 'realtime_push_subscribe', { p_subscription: subscription.toJSON() });
      if (!response.ok) {
        const reason = `subscribe failed: HTTP ${response.status}`;
        await failed(reason);
        throw new Error(reason);
      }
      // As a join does on Android: whatever was missed shows now, and an unknown device is rejected.
      await sync();
      return null;
    }
    case 'stop':
      // The state first: a push service that errs must not keep the pair, or fail a sign-out.
      // A subscription left behind wakes a worker that is stopped, which shows nothing.
      if (message.forgetDevice) {
        for (const key of ['state', 'memory', 'launchTap', 'reported', 'lastError', 'focus']) await idb('delete', key);
        // And the tap each tab keeps for its launchTap (lib/src/web.dart): the previous user's too.
        for (const client of await windows()) client.postMessage({ supabaseRealtimePushForget: true });
      } else if (state) {
        await idb('put', { ...state, status: 'stopped' }, 'state');
      }
      await closeAll();
      await unsubscribe().catch(() => {});
      return null;
    case 'launchTap': {
      const tap = await idb('get', 'launchTap');
      await idb('delete', 'launchTap');
      return tap ?? null;
    }
    case 'lastError':
      return (await idb('get', 'lastError')) ?? null;
    case 'setFocus':
      // After stop(forgetDevice: true), as dismiss(): the id is the previous user's.
      if (message.id == null || !state) {
        await idb('delete', 'focus');
        return null;
      }
      // The last call wins, as Android's one focus; it counts only while that window is focused.
      await idb('put', { client: source?.id, id: message.id }, 'focus');
      if (source?.focused) for (const n of await self.registration.getNotifications()) if (n.tag === message.id) n.close();
      return null;
  }
  return null;
}

self.addEventListener('install', () => self.skipWaiting());

self.addEventListener('message', (event) => {
  const [port] = event.ports;
  if (!port) return;
  event.waitUntil(
    serial(() => command(event.data, event.source)).then(
      (value) => port.postMessage({ value }),
      (error) => port.postMessage({ error: String(error?.message ?? error) }),
    ),
  );
});

// Up to 3 more reads, 1 to 3 s apart at random (a send to the whole fleet wakes every browser in
// the same second), none starting 10 s past the push: with the read's own 10 s, it ends well before
// the 30 s or so a browser may give a push event. Each read queues alone: a stop() is not held up.
async function pushed() {
  const deadline = Date.now() + 10000;
  for (let retry = 0; (await serial(sync)) && retry < 3; retry++) {
    const wait = 1000 + 2000 * Math.random();
    if (Date.now() + wait > deadline) return;
    await new Promise((resolve) => setTimeout(resolve, wait));
  }
}

self.addEventListener('push', (event) => event.waitUntil(pushed()));

self.addEventListener('notificationclose', (event) => {
  // In the queue: a push in flight writes back the whole memory it read, which would undo it.
  if (event.notification.data) event.waitUntil(serial(() => dismiss(event.notification.data)));
});

// Hands {id, data} to Dart as Android does: to an open window of the app, or
// through launchTap to the one it opens.
self.addEventListener('notificationclick', (event) => {
  const { data } = event.notification;
  event.notification.close();
  if (!data) return;
  if (event.action) return event.waitUntil(act(data, event.action));
  const tap = { id: data.id, data: JSON.stringify(data.data) };
  // allSettled: a failed dismissal must not end the click, and with it the right to open a window, early.
  event.waitUntil(Promise.allSettled([
    // In the queue, as a close, but not before the window: browsers allow focus()
    // and openWindow() only shortly after the click, and a push can hold the queue for seconds.
    serial(() => dismiss(data)),
    (async () => {
      const [client] = await windows();
      if (client) {
        client.postMessage({ supabaseRealtimePushTap: tap });
        await client.focus().catch(() => {});
        return;
      }
      // In the queue too, so it never lands after a forget, yet before the opened window's own launchTap().
      const stored = serial(async () => {
        if (await idb('get', 'state')) await idb('put', tap, 'launchTap');
      });
      await self.clients.openWindow((await idb('get', 'state'))?.appUrl ?? '/');
      await stored;
    })(),
  ]));
});
