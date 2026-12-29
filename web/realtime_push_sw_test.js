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

// The app's windows, as clients.matchAll() returns them; each keeps what the worker posts it.
const windows = [];
globalThis.clients = { matchAll: () => Promise.resolve(windows) };
function tab(id) {
  const posted = [];
  windows.push({ id, focused: true, posted, postMessage: (message) => posted.push(message) });
  return windows.at(-1);
}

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
  windows.length = 0;
  db.set("state", {
    topic: "t",
    secret: "s",
    status: "running",
    supabaseUrl: "https://ref.supabase.co",
    publishableKey: "k",
    snapshotFunction: "realtime_push_snapshot",
  });
  // Reported already, so only the snapshot reads go out.
  db.set("reported", JSON.stringify(info(true)));
}

// What the worker reports in this runtime.
function info(notifications) {
  return { notifications, locale: navigator.language, timeZone: Intl.DateTimeFormat().resolvedOptions().timeZone };
}

Deno.test("a device never started is unregistered, so the app registers it again after a failure; a stopped one is not", async () => {
  db.clear();
  await call({ method: "device" });
  check(db.get("state").status === "unregistered", "no start yet");
  await call({ method: "stop" });
  check(db.get("state").status === "stopped", "turned off");
});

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

Deno.test("the snapshot's badge sets the app badge, and nothing failing there fails the apply", async () => {
  let badge;
  navigator.setAppBadge = (count) => Promise.resolve((badge = count));
  navigator.clearAppBadge = () => Promise.resolve((badge = "cleared"));
  const snapshot = (value) => () => Promise.resolve(Response.json(value));

  running();
  globalThis.fetch = snapshot({ badge: 3, notifications: [] });
  await push();
  check(badge === 3, `set to 3, got ${badge}`);

  // A badge Android ignores, and a null snapshot (signed out), clear it.
  for (const value of [{ badge: 0 }, {}, { badge: "3" }, null]) {
    running();
    badge = 3;
    globalThis.fetch = snapshot(value);
    await push();
    check(badge === "cleared", `${JSON.stringify(value)} clears it, got ${badge}`);
  }

  running();
  badge = 3;
  await call({ method: "stop" });
  check(badge === "cleared", `stop clears it, got ${badge}`);

  // Refused (no notification permission), or no Badging API at all.
  for (const setAppBadge of [() => Promise.reject(new Error("NotAllowedError")), undefined]) {
    running();
    navigator.setAppBadge = setAppBadge;
    globalThis.fetch = snapshot({ badge: 2, notifications: [{ id: "a", revision: 1, title: "shown" }] });
    await push();
    check(shown.has("a"), "the notification shows anyway");
    check(db.get("memory")?.alerted.a === 1, "and the apply is kept");
  }
  delete navigator.setAppBadge;
  delete navigator.clearAppBadge;
});

Deno.test("the browser reports its language, time zone and permission when they change, and a refusal at start", async () => {
  let reports;
  let answer;
  globalThis.fetch = (url, init) => {
    if (!url.endsWith("/realtime_push_report")) return Promise.resolve(Response.json({ notifications: [] }));
    reports.push(JSON.parse(init.body));
    return Promise.resolve(new Response("true", { status: answer }));
  };
  const pushes = async (count, status) => {
    reports = [];
    answer = status;
    for (let i = 0; i < count; i++) await push();
    return reports;
  };

  running();
  db.delete("reported");
  const sent = await pushes(2, 200);
  check(sent.length === 1, `reported once, got ${sent.length}`);
  check(JSON.stringify(sent[0]) === JSON.stringify({ p_topic: "t", p_secret: "s", p_info: info(true) }), JSON.stringify(sent[0]));

  // 503 may work later: again after the next snapshot. 404 (an older script) counts as sent.
  db.delete("reported");
  check((await pushes(2, 503)).length === 2, "503: tried again");
  db.delete("reported");
  check((await pushes(2, 404)).length === 1, "404: not again");

  // A refused permission: reported, the call fails, and nothing starts.
  running();
  db.set("state", { topic: "t", secret: "s", status: "stopped" });
  reports = [];
  answer = 200;
  let reply;
  await dispatch("message", {
    data: { method: "start", notifications: false, supabaseUrl: "https://ref.supabase.co/", publishableKey: "k", snapshotFunction: "f" },
    ports: [{ postMessage: (message) => (reply = message) }],
  });
  check(reply?.error === "notification permission not granted", JSON.stringify(reply));
  check(JSON.stringify(reports.map((r) => r.p_info)) === JSON.stringify([info(false)]), JSON.stringify(reports));
  check(db.get("state").status === "stopped", "still stopped");
});

Deno.test("a push tries a read that may work again up to 3 more times, while it has time", async () => {
  const { setTimeout: wait, Date: { now } } = globalThis;
  // The 1 to 3 s between reads, at once.
  globalThis.setTimeout = (run, ms, ...rest) => wait(run, ms >= 1000 ? 0 : ms, ...rest);
  let reads;
  const failing = (answer) => () => {
    reads++;
    return answer === "offline" ? Promise.reject(new TypeError("offline")) : Promise.resolve(new Response(null, { status: answer }));
  };
  try {
    for (const [answer, expected] of [[503, 4], [408, 4], [429, 4], ["offline", 4], [404, 1], [401, 1]]) {
      running();
      reads = 0;
      globalThis.fetch = failing(answer);
      await push();
      check(reads === expected, `${answer}: ${expected} reads, got ${reads}`);
      const reason = answer === "offline" ? "snapshot failed: TypeError" : `snapshot failed: HTTP ${answer}`;
      check(db.get("lastError")?.reason === reason, `${answer}: ${JSON.stringify(db.get("lastError"))}`);
    }

    running();
    reads = 0;
    globalThis.fetch = () =>
      Promise.resolve(++reads < 3 ? new Response(null, { status: 503 }) : Response.json({ notifications: [{ id: "a", revision: 1, title: "late" }] }));
    await push();
    check(reads === 3 && shown.has("a"), `the third read shows it, got ${reads} reads and ${[...shown.keys()]}`);

    // A read that takes 9 s leaves no time for another.
    running();
    reads = 0;
    let clock = now();
    Date.now = () => clock;
    globalThis.fetch = () => {
      clock += 9000;
      return failing(503)();
    };
    await push();
    check(reads === 1, `one read, got ${reads}`);
  } finally {
    globalThis.setTimeout = wait;
    Date.now = now;
  }
});

Deno.test("a stop between a push's reads ends them, and nothing is read or kept after it", async () => {
  const { setTimeout: wait } = globalThis;
  globalThis.setTimeout = (run, ms, ...rest) => wait(run, ms >= 1000 ? 0 : ms, ...rest);
  try {
    running();
    let reads = 0;
    let stopped;
    globalThis.fetch = () => {
      // The user signs out while the first read is in flight.
      if (++reads === 1) stopped = call({ method: "stop", forgetDevice: true });
      return Promise.resolve(new Response(null, { status: 503 }));
    };
    await push();
    await stopped;
    check(reads === 1, `no read after the stop, got ${reads}`);
    check(db.size === 0, `nothing kept after it, got ${[...db.keys()]}`);
  } finally {
    globalThis.setTimeout = wait;
  }
});

Deno.test("stop(forgetDevice: true) forgets the pair even when the push service errs", async () => {
  running();
  db.set("memory", { alerted: { a: 1 }, dismissed: {} });
  const getSubscription = registration.pushManager.getSubscription;
  // The Push API lets getSubscription() reject with an AbortError.
  registration.pushManager.getSubscription = () =>
    Promise.reject(new DOMException("Error retrieving push subscription.", "AbortError"));
  let reply;
  await dispatch("message", { data: { method: "stop", forgetDevice: true }, ports: [{ postMessage: (m) => (reply = m) }] });
  registration.pushManager.getSubscription = getSubscription;

  check(!db.has("state"), `the pair is gone, got ${JSON.stringify(db.get("state"))}`);
  check(!db.has("memory"), "and the memory");
  check(reply && !("error" in reply), `stop answered without an error, got ${JSON.stringify(reply)}`);
});

// Chrome resolves showNotification once the notification is up, after fetching
// its image: a push that brings A, then B with an image, holds the queue while
// B's image downloads. Resolves once A shows, with the push and B's release.
async function pushHeldOnB() {
  running();
  globalThis.fetch = () =>
    Promise.resolve(Response.json({
      notifications: [
        { id: "a", revision: 1, title: "A" },
        { id: "b", revision: 1, title: "B", image: "https://example.com/b.png" },
      ],
    }));
  const show = registration.showNotification;
  let release;
  registration.showNotification = (title, options) =>
    options.tag === "b"
      ? new Promise((resolve) => (release = () => {
        registration.showNotification = show;
        resolve(show(title, options));
      }))
      : show(title, options);
  const woken = push();
  await until(() => release);
  return { woken, release };
}

Deno.test("a close while a push is still showing others stays dismissed", async () => {
  const { woken, release } = await pushHeldOnB();

  // The user closes A while B's image downloads.
  const a = shown.get("a");
  a.close();
  const closed = dispatch("notificationclose", { notification: a });
  await new Promise((resolve) => setTimeout(resolve, 20));
  release();
  await Promise.all([woken, closed]);

  check(db.get("memory").dismissed.a === 1, `A's close is remembered, got ${JSON.stringify(db.get("memory"))}`);
  check(db.get("memory").alerted.b === 1, "and the push's alerted B");
  await push();
  check(!shown.has("a"), "A stays closed on the next push");
});

Deno.test("a click while a push is still showing others opens the app at once and stays dismissed", async () => {
  const { woken, release } = await pushHeldOnB();
  let opened = false;
  clients.openWindow = () => Promise.resolve(void (opened = true));

  const a = shown.get("a");
  const clicked = dispatch("notificationclick", { notification: a });
  await new Promise((resolve) => setTimeout(resolve, 50));
  // A browser allows openWindow only for a short time after the click.
  check(opened, "the app opens without waiting for the push");
  release();
  await Promise.all([woken, clicked]);
  delete clients.openWindow;

  check(db.get("memory").dismissed.a === 1, `A's click is remembered, got ${JSON.stringify(db.get("memory"))}`);
  await push();
  check(!shown.has("a"), "A stays away on the next push");
});

Deno.test("a click whose dismissal fails still opens the app while the click lasts", async () => {
  running();
  db.set("memory", {}); // No dismissed map: the dismissal throws.
  let opened = false;
  clients.openWindow = () => Promise.resolve(void (opened = true));

  // Chrome lets a click open a window only until what it handed to waitUntil settles.
  await dispatch("notificationclick", { notification: { data: { id: "a", revision: 1, data: {} }, close() {} } });
  delete clients.openWindow;
  check(opened, "the app opened before the click ended");
});

Deno.test("a rejected device forgets the memory, as on Android: the next user's entry shows and rings", async () => {
  running();
  db.set("memory", { alerted: { a: 5 }, dismissed: { a: 5 } });
  globalThis.fetch = () => Promise.resolve(Response.json(null));
  await push();
  check(db.get("state").status === "rejected", JSON.stringify(db.get("state")));
  check(!db.has("memory"), `no memory, got ${JSON.stringify(db.get("memory"))}`);

  // The next user registers and starts again with the same pair.
  db.set("state", { ...db.get("state"), status: "running" });
  globalThis.fetch = () => Promise.resolve(Response.json({ notifications: [{ id: "a", revision: 3, title: "the next user's" }] }));
  await push();
  check(shown.get("a")?.silent === false, `shown, ringing, got ${JSON.stringify(shown.get("a"))}`);
});

Deno.test("what goes wrong after a 200 fails no push: not JSON, a push service that errs, notifications blocked", async () => {
  // A 200 that is not JSON, from a proxy say.
  running();
  globalThis.fetch = () => Promise.resolve(new Response("<html>"));
  await push();
  check(db.get("lastError")?.reason === "snapshot failed: SyntaxError", JSON.stringify(db.get("lastError")));

  // A rejected device whose push service errs while unsubscribing.
  running();
  const getSubscription = registration.pushManager.getSubscription;
  registration.pushManager.getSubscription = () =>
    Promise.reject(new DOMException("Error retrieving push subscription.", "AbortError"));
  globalThis.fetch = () => Promise.resolve(Response.json(null));
  await push();
  registration.pushManager.getSubscription = getSubscription;
  check(db.get("state").status === "rejected", JSON.stringify(db.get("state")));

  // Blocked since the browser kept the subscription: showNotification rejects, as in Chrome.
  running();
  const reports = [];
  globalThis.fetch = (url, init) => {
    if (!url.endsWith("/realtime_push_report")) return Promise.resolve(Response.json({ notifications: [{ id: "a", revision: 1, title: "A" }] }));
    reports.push(JSON.parse(init.body).p_info);
    return Promise.resolve(new Response("true"));
  };
  const showNotification = registration.showNotification;
  registration.showNotification = () => Promise.reject(new TypeError("No notification permission has been granted for this origin."));
  globalThis.Notification = { permission: "denied" };
  try {
    await push();
  } finally {
    registration.showNotification = showNotification;
    delete globalThis.Notification;
  }
  check(JSON.stringify(reports) === JSON.stringify([info(false)]), `notifications off reported, got ${JSON.stringify(reports)}`);
  check(db.get("memory")?.alerted.a === 1, "and the apply is kept");
});

Deno.test("stop(forgetDevice: true) tells every window to forget the tap it keeps", async () => {
  running();
  const tabs = [tab("a"), tab("b")];
  await call({ method: "stop" });
  for (const { posted } of tabs) check(!posted.some((m) => m.supabaseRealtimePushForget), `stop keeps it: ${JSON.stringify(posted)}`);
  await call({ method: "stop", forgetDevice: true });
  for (const { posted } of tabs) check(posted.some((m) => m.supabaseRealtimePushForget === true), JSON.stringify(posted));
});

// A close or click the browser hands the worker once stop(forgetDevice: true) has
// forgotten the pair: the user acted on a notification while stop ran.
Deno.test("a close or click after stop(forgetDevice: true) leaves nothing for the next user", async () => {
  running();
  globalThis.fetch = () => Promise.resolve(Response.json({ notifications: [{ id: "a", revision: 1, title: "A" }] }));
  await push();
  const a = shown.get("a");
  clients.openWindow = () => Promise.resolve(null);

  await call({ method: "stop", forgetDevice: true });
  await dispatch("notificationclose", { notification: a });
  await dispatch("notificationclick", { notification: a });
  delete clients.openWindow;

  // A dismissed "a" at revision 1 would hide the next user's "a" at revision 1.
  check(!db.has("memory"), `no memory after the forget, got ${JSON.stringify(db.get("memory"))}`);
  let tap;
  await dispatch("message", { data: { method: "launchTap" }, ports: [{ postMessage: (m) => (tap = m) }] });
  check(tap?.value === null, `the next user's launchTap is null, got ${JSON.stringify(tap)}`);
});

Deno.test("the window a click opens gets its tap from launchTap, even while a push holds the queue", async () => {
  const { woken, release } = await pushHeldOnB();
  let asked;
  // The opened window's own launchTap(), at the earliest it can come.
  clients.openWindow = () => {
    asked = new Promise((resolve) =>
      dispatch("message", { data: { method: "launchTap" }, ports: [{ postMessage: resolve }] })
    );
    return Promise.resolve(null);
  };

  const clicked = dispatch("notificationclick", { notification: shown.get("a") });
  await until(() => asked);
  release();
  await Promise.all([woken, clicked]);
  delete clients.openWindow;

  const tap = await asked;
  check(tap?.value?.id === "a", `the opened window gets A's tap, got ${JSON.stringify(tap)}`);
});

// A page's call, and what the worker answers it.
async function ask(message, source) {
  let reply;
  await dispatch("message", { data: message, source, ports: [{ postMessage: (m) => (reply = m) }] });
  return reply;
}

Deno.test("every window gets the snapshot applied, and null once a stop or a rejected device clears it", async () => {
  running();
  const tabs = [tab("a"), tab("b")];
  globalThis.fetch = () =>
    Promise.resolve(Response.json({
      badge: 2,
      notifications: [{ id: "x", revision: 1, title: "X", data: { chat: 7 } }, { id: "y", title: "no revision" }],
    }));
  await push();
  const applied = { badge: 2, notifications: [{ id: "x", revision: 1, title: "X", body: null, data: '{"chat":7}', silent: false }] };
  for (const { posted } of tabs) {
    check(JSON.stringify(posted) === JSON.stringify([{ supabaseRealtimePushSnapshot: applied }]), JSON.stringify(posted));
  }

  await call({ method: "stop" });
  for (const { posted } of tabs) check(posted.at(-1)?.supabaseRealtimePushSnapshot === null, `stop: ${JSON.stringify(posted)}`);

  running();
  const { posted } = tab("c");
  globalThis.fetch = () => Promise.resolve(Response.json(null));
  await push();
  check(JSON.stringify(posted) === '[{"supabaseRealtimePushSnapshot":null}]', `rejected: ${JSON.stringify(posted)}`);
});

Deno.test("lastError keeps the last failure, worded as on Android, until a read works", async () => {
  running();
  globalThis.fetch = () => Promise.resolve(Response.json({ code: "PGRST202", message: "not found" }, { status: 404 }));
  await push();
  const { value } = await ask({ method: "lastError" });
  check(value?.reason === "snapshot failed: HTTP 404 (PGRST202)" && typeof value.at === "number", JSON.stringify(value));

  // Kept across stop and start.
  await call({ method: "stop" });
  check((await ask({ method: "lastError" })).value?.reason === value.reason, "kept after stop");
  db.set("state", { ...db.get("state"), status: "running" });
  globalThis.fetch = () => Promise.resolve(Response.json({ notifications: [] }));
  await push();
  check((await ask({ method: "lastError" })).value === null, "null after a read that works");

  // A subscription the database refused at start, which also fails the call.
  registration.pushManager.subscribe = () => Promise.resolve({ toJSON: () => ({}) });
  globalThis.fetch = () => Promise.resolve(new Response(null, { status: 400 }));
  const started = await ask({
    method: "start",
    notifications: true,
    supabaseUrl: "https://ref.supabase.co",
    publishableKey: "k",
    snapshotFunction: "f",
    webPushPublicKey: "BA",
  });
  delete registration.pushManager.subscribe;
  check(started.error === "subscribe failed: HTTP 400", JSON.stringify(started));
  check((await ask({ method: "lastError" })).value?.reason === started.error, "kept for lastError");
});

Deno.test("setFocus keeps that entry out while the tab that set it is focused, and it comes back quietly", async () => {
  running();
  const me = tab("me");
  const snapshot = (revision) => () => Promise.resolve(Response.json({ notifications: [{ id: "chat", revision, title: "Hi" }] }));
  const focus = (id) => ask({ method: "setFocus", id }, me);
  globalThis.fetch = snapshot(1);
  await push();
  await focus("chat");
  check(!shown.has("chat"), "closed at once");

  globalThis.fetch = snapshot(2);
  await push();
  check(!shown.has("chat"), "a new revision stays out");

  // The user went to another tab or app.
  me.focused = false;
  await push();
  check(shown.get("chat")?.silent === true, "back without ringing for what was seen");

  me.focused = true;
  await focus(null);
  globalThis.fetch = snapshot(3);
  await push();
  check(shown.get("chat")?.silent === false, "rings for a new revision once cleared");

  // stop(forgetDevice: true) deletes it, and a call after it keeps nothing.
  await focus("chat");
  await call({ method: "stop", forgetDevice: true });
  await focus("chat");
  check(db.size === 0, `nothing kept after the forget, got ${[...db.keys()]}`);
});

// The browser's language (WorkerNavigator.language) and how many buttons it shows (Notification.maxActions).
function browser(language, maxActions) {
  Object.defineProperty(navigator, "language", { value: language, configurable: true });
  globalThis.Notification = maxActions === undefined ? undefined : { maxActions };
}

Deno.test("buttons and Mark as read keep Android's rules, cut to what the browser shows", async () => {
  const snapshot = {
    notifications: [
      {
        id: "a",
        revision: 1,
        title: "A",
        markRead: true,
        actions: [
          { id: "approve", title: "Approve" },
          { id: "", title: "no id" },
          { id: "x" },
          "junk",
          { id: "approve", title: "a repeated id" },
          { id: "decline", title: "Decline" },
          { id: "later", title: "Later" },
          { id: "never", title: "Never" },
        ],
      },
      { id: "b", revision: 1, title: "B", markRead: true, actions: [{ id: "ok", title: "OK" }] },
      { id: "c", revision: 1, title: "C", markRead: "yes" },
    ],
  };
  const titles = (id) => shown.get(id).actions.map((a) => a.title).join();
  try {
    for (const [language, max, a, b] of [
      ["en-US", 2, "Approve,Decline", "OK,Mark as read"],
      // 3 at most, as on Android: Mark as read goes first, then the last buttons.
      ["pt-BR", 4, "Approve,Decline,Later", "OK,Marcar como lida"],
      // No buttons where the browser shows none (Safari, Firefox before 152).
      ["en-US", undefined, "", ""],
    ]) {
      running();
      browser(language, max);
      globalThis.fetch = () => Promise.resolve(Response.json(snapshot));
      await push();
      check(titles("a") === a, `${max}: ${titles("a")}`);
      check(titles("b") === b, `${max}: ${titles("b")}`);
      check(titles("c") === "", `markRead must be true: ${titles("c")}`);
    }
  } finally {
    delete navigator.language;
    delete globalThis.Notification;
  }
});

Deno.test("a button calls realtime_push_action without opening the app, and anything but true says Not sent", async () => {
  const entry = { id: "leave:7", revision: 3, title: "Ana asks for Friday off", body: "Friday", actions: [{ id: "approve", title: "Approve" }] };
  let opened = false;
  clients.openWindow = () => Promise.resolve(void (opened = true));
  browser("en-US", 2);
  try {
    for (const answer of ["true", "null", 400, "offline", "stop", "switch"]) {
      running();
      const window = tab("w");
      let sent;
      let reply;
      globalThis.fetch = (url, init) => {
        if (!url.endsWith("/realtime_push_action")) return Promise.resolve(Response.json({ notifications: [entry] }));
        sent = JSON.parse(init.body);
        return new Promise((resolve) => (reply = resolve));
      };
      await push();
      const n = shown.get("leave:7");
      const clicked = dispatch("notificationclick", { notification: n, action: n.actions[0].action });
      await until(() => reply);
      // The user signs out while the call is in flight.
      if (answer === "stop") await call({ method: "stop" });
      // Or signs out, and the next user signs in and starts, with a pair of their own.
      if (answer === "switch") {
        const state = db.get("state");
        await call({ method: "stop", forgetDevice: true });
        db.set("state", { ...state, topic: "u", secret: "v" });
      }
      reply(
        answer === "offline"
          ? Promise.reject(new TypeError("offline"))
          : new Response(typeof answer === "number" ? "{}" : answer === "stop" || answer === "switch" ? "null" : answer, { status: typeof answer === "number" ? answer : 200 }),
      );
      await clicked;

      check(JSON.stringify(sent) === '{"p_topic":"t","p_secret":"s","p_id":"leave:7","p_action":"approve"}', JSON.stringify(sent));
      check(!opened && !window.posted.some((m) => m.supabaseRealtimePushTap), `${answer}: the app is not opened`);
      if (answer === "true" || answer === "stop" || answer === "switch") {
        check(!shown.has("leave:7"), `${answer}: removed`);
        if (answer === "true") await push();
        check(!shown.has("leave:7"), `${answer}: and it stays away`);
        continue;
      }
      const again = shown.get("leave:7");
      check(again?.body === "Not sent\nFriday" && again.silent === false, `${answer}: ${JSON.stringify(again)}`);
      check(again.actions[0].title === "Approve", `${answer}: with its button to try again`);
      await push();
      check(shown.get("leave:7")?.body === "Not sent\nFriday", `${answer}: until the snapshot changes it`);
    }
  } finally {
    delete clients.openWindow;
    delete navigator.language;
    delete globalThis.Notification;
  }
});

Deno.test("Mark as read calls realtime_push_read, and stays dismissed even when that fails", async () => {
  browser("en-US", 2);
  try {
    for (const status of [200, 500]) {
      running();
      let sent;
      globalThis.fetch = (url, init) => {
        if (!url.endsWith("/realtime_push_read")) {
          return Promise.resolve(Response.json({ notifications: [{ id: "a", revision: 1, title: "A", markRead: true }] }));
        }
        sent = JSON.parse(init.body);
        return Promise.resolve(new Response(status === 200 ? "true" : "{}", { status }));
      };
      await push();
      const n = shown.get("a");
      await dispatch("notificationclick", { notification: n, action: n.actions[0].action });

      check(JSON.stringify(sent) === '{"p_topic":"t","p_secret":"s","p_id":"a"}', JSON.stringify(sent));
      await push();
      check(!shown.has("a"), `${status}: dismissed, as a swipe`);
    }
  } finally {
    delete navigator.language;
    delete globalThis.Notification;
  }
});
