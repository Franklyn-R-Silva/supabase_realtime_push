// deno test web/
//
// Runs the service worker against in-memory stand-ins for IndexedDB, the
// worker's registration and fetch.

function check(condition, message) {
  if (!condition) throw new Error(message);
}

// IndexedDB: one store, every request answered in a later task, as a browser does.
const db = new Map();
const answer = (run) => {
  const request = {};
  setTimeout(() => {
    request.result = run();
    request.onsuccess?.();
  });
  return request;
};
globalThis.indexedDB = {
  open: () =>
    answer(() => ({
      transaction: () => ({
        objectStore: () => ({
          get: (key) => answer(() => structuredClone(db.get(key))),
          put: (value, key) => answer(() => void db.set(key, structuredClone(value))),
          delete: (key) => answer(() => void db.delete(key)),
        }),
      }),
    })),
};

// The worker's notifications, by tag.
const shown = new Map();
globalThis.registration = {
  getNotifications: () => Promise.resolve([...shown.values()]),
  showNotification: (title, options) => {
    shown.set(options.tag, { ...options, title, close: () => shown.delete(options.tag) });
    return Promise.resolve();
  },
  pushManager: { getSubscription: () => Promise.resolve(null) },
};

await import("./realtime_push_sw.js");

// Dispatches a worker event and resolves once what it handed to waitUntil settles.
function dispatch(type, fields = {}) {
  let done = Promise.resolve();
  dispatchEvent(Object.assign(new Event(type), fields, { waitUntil: (promise) => (done = promise) }));
  return done;
}
const push = () => dispatch("push");
const call = (message) => dispatch("message", { data: message, ports: [{ postMessage() {} }] });
const until = async (condition) => {
  while (!condition()) await new Promise((resolve) => setTimeout(resolve));
};

function running() {
  db.clear();
  shown.clear();
  db.set("state", {
    topic: "t",
    secret: "s",
    status: "running",
    supabaseUrl: "https://ref.supabase.co",
    publishableKey: "k",
    snapshotFunction: "realtime_push_snapshot",
  });
}

Deno.test("a push read before stop(forgetDevice: true) shows and keeps nothing after it", async () => {
  for (const snapshot of [{ notifications: [{ id: "a", revision: 1, title: "the previous user's" }] }, null]) {
    running();
    let reply;
    globalThis.fetch = () => new Promise((resolve) => (reply = resolve));
    const woken = push();
    await until(() => reply);
    const stopped = call({ method: "stop", forgetDevice: true });
    reply(Response.json(snapshot));
    await Promise.all([woken, stopped]);

    check(shown.size === 0, `nothing shown after stop, got ${[...shown.keys()]}`);
    check(db.size === 0, `nothing kept after forgetDevice, got ${[...db.keys()]}`);
  }
});

Deno.test("an older snapshot never lands after a newer one", async () => {
  running();
  // The first read is the slower one, and the second sees the notification read since.
  let reads = 0;
  globalThis.fetch = () => {
    const first = ++reads === 1;
    const snapshot = { notifications: first ? [{ id: "x", revision: 1, title: "read since" }] : [] };
    return new Promise((resolve) => setTimeout(() => resolve(Response.json(snapshot)), first ? 50 : 0));
  };
  await Promise.all([push(), push()]);

  check(reads === 2, `two reads, got ${reads}`);
  check(shown.size === 0, `the newer snapshot is what shows, got ${[...shown.keys()]}`);
});
