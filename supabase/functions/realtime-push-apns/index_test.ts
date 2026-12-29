// deno test --allow-env supabase/functions/realtime-push-apns/

// index.ts serves on import, as a deployed function must.
Object.defineProperty(Deno, "serve", { value: () => ({}) });
const { handle } = await import("./index.ts");

function check(condition: unknown, message: string): asserts condition {
  if (!condition) throw new Error(message);
}

const encoder = new TextEncoder();
const fromBase64url = (text: string) =>
  Uint8Array.from(atob(text.replace(/-/g, "+").replace(/_/g, "/")), (c) => c.charCodeAt(0));

const keys = await crypto.subtle.generateKey({ name: "ECDSA", namedCurve: "P-256" }, true, ["sign", "verify"]);
const pkcs8 = btoa(String.fromCharCode(...new Uint8Array(await crypto.subtle.exportKey("pkcs8", keys.privateKey))));
Deno.env.set("REALTIME_PUSH_SECRET", "s3cret");
// As a .p8 file reads, with one newline written as \n on the way into the secret.
const edge = (word: string) => `-----${word} PRIVATE KEY-----`;
Deno.env.set("APNS_PRIVATE_KEY", `${edge("BEGIN")}\n${pkcs8.replace(/.{64}/g, "$&\n")}\\n${edge("END")}\n`);
Deno.env.set("APNS_KEY_ID", "KEY1234567");
Deno.env.set("APNS_TEAM_ID", "TEAM123456");
Deno.env.set("SUPABASE_URL", "https://ref.supabase.co");
Deno.env.set("SUPABASE_SERVICE_ROLE_KEY", "sb_secret_x");

const call = (body: unknown, secret?: string) =>
  new Request("http://localhost/", {
    method: "POST",
    headers: secret === undefined ? {} : { "X-Realtime-Push-Secret": secret },
    body: JSON.stringify(body),
  });

const phone = (token: string, notifications: unknown[] = [], extra = {}) => ({
  topic: `topic-${token}`,
  subscription: { token, env: "production", bundle: "dev.example.app" },
  badge: 2,
  notifications,
  ...extra,
});

const APNS = /^https:\/\/api(\.sandbox)?\.push\.apple\.com\/3\/device\//;

// Answers the take with `devices`, and Apple's calls by token: dead 410, bad 400, busy 503, offline fails, 200 otherwise.
function services(devices: unknown[]) {
  const requests: Request[] = [];
  const send = ((url: string, init?: RequestInit) => {
    requests.push(new Request(url, init));
    if (url.endsWith("/realtime_push_apns_take")) return Promise.resolve(Response.json(devices));
    if (url.endsWith("/realtime_push_apns_result")) return Promise.resolve(new Response(null, { status: 204 }));
    if (url.endsWith("/dead")) return Promise.resolve(Response.json({ reason: "Unregistered", timestamp: 1 }, { status: 410 }));
    if (url.endsWith("/bad")) return Promise.resolve(Response.json({ reason: "BadDeviceToken" }, { status: 400 }));
    if (url.endsWith("/busy")) return Promise.resolve(Response.json({ reason: "ServiceUnavailable" }, { status: 503 }));
    if (url.endsWith("/offline")) return Promise.reject(new TypeError("connection refused"));
    return Promise.resolve(new Response(null, { status: 200 }));
  }) as typeof fetch;
  return {
    send,
    requests,
    pushes: () => requests.filter((r) => APNS.test(r.url)),
    result: () => requests.find((r) => r.url === "https://ref.supabase.co/rest/v1/rpc/realtime_push_apns_result")?.json(),
  };
}

async function payloadOf(entry: unknown, extra = {}) {
  const apns = services([phone("a", [entry], extra)]);
  await handle(call({ topics: ["topic-a"] }, "s3cret"), apns.send);
  const [request] = apns.pushes();
  const text = await request.text();
  return { request, text, payload: JSON.parse(text) };
}

Deno.test("a wrong or missing secret is refused, and nothing is taken or sent", async () => {
  const { requests, send } = services([]);
  check((await handle(call({ topics: ["t"] }, "nope"), send)).status === 403, "wrong secret");
  check((await handle(call({ topics: ["t"] }), send)).status === 403, "no secret");
  check((await handle(call({ topics: 7 }, "s3cret"), send)).status === 400, "no topics");
  check(requests.length === 0, "nothing sent");
});

Deno.test("an entry becomes an alert, signed with the team's key", async () => {
  const { request, payload } = await payloadOf({
    id: "chat:42",
    revision: 1017,
    title: "Ana",
    body: "See you at 3",
    reply: true,
    markRead: true,
    group: "chats",
    expiresAt: 1796137200999,
    data: { route: "/chat/42" },
  });

  check(request.url === "https://api.push.apple.com/3/device/a", request.url);
  check(request.headers.get("apns-push-type") === "alert" && request.headers.get("apns-priority") === "10", "an alert");
  check(request.headers.get("apns-topic") === "dev.example.app", "the app");
  check(request.headers.get("apns-expiration") === "1796137200", "Apple drops it once expired");
  check(
    JSON.stringify(payload) ===
      JSON.stringify({
        aps: {
          alert: { title: "Ana", body: "See you at 3" },
          badge: 2,
          sound: "default",
          category: "supabase_realtime_push.reply.read",
          "thread-id": "chats",
          "content-available": 1,
        },
        supabase_realtime_push: { id: "chat:42", data: { route: "/chat/42" } },
      }),
    JSON.stringify(payload),
  );

  const [header, claims, signature] = request.headers.get("authorization")!.replace(/^bearer /, "").split(".");
  const { iss, iat, ...rest } = JSON.parse(new TextDecoder().decode(fromBase64url(claims)));
  check(iss === "TEAM123456" && Object.keys(rest).length === 0, "the team only");
  check(iat <= Date.now() / 1000 && iat > Date.now() / 1000 - 1801 && iat % 1800 === 0, "dated by the half hour");
  const { alg, kid } = JSON.parse(new TextDecoder().decode(fromBase64url(header)));
  check(alg === "ES256" && kid === "KEY1234567", "the key");
  check(
    await crypto.subtle.verify(
      { name: "ECDSA", hash: "SHA-256" },
      keys.publicKey,
      fromBase64url(signature),
      encoder.encode(`${header}.${claims}`),
    ),
    "a signature the public key verifies",
  );
});

Deno.test("the token is kept between calls: Apple refuses one that changes too often", async () => {
  const token = async () => (await payloadOf({ id: "a", revision: 1, title: "T" })).request.headers.get("authorization");
  // ES256 signs differently each time, so the same text means the same token.
  check((await token()) === (await token()), "one token");
});

Deno.test("a hidden or redacted entry sends its publicTitle only", async () => {
  for (const lockScreen of ["redacted", "hidden", "a typo"]) {
    const entry = { id: "exam:1", revision: 1, title: "Blood test", body: "positive", group: "exams", data: { result: "positive" }, lockScreen };
    const { text, payload } = await payloadOf({ ...entry, publicTitle: "New result" });
    check(payload.aps.alert.title === "New result", text);
    check(!/Blood|positive|exams/.test(text), `nothing else goes through Apple: ${text}`);
    check(payload.supabase_realtime_push.id === "exam:1" && payload.supabase_realtime_push.locked === true, text);
    check((await payloadOf(entry)).payload.aps.alert.title === "New notification", "without one, no text of its own");
  }
  check((await payloadOf({ id: "a", revision: 1, title: "T", lockScreen: null })).payload.aps.alert.title === "T", "null hides nothing");
});

Deno.test("silent has no sound, and a badge that is no number is left out", async () => {
  const { payload } = await payloadOf({ id: "a", revision: 1, title: "T", silent: true }, { badge: null });
  check(!("sound" in payload.aps) && payload.aps["interruption-level"] === "passive", "quiet");
  check(!("badge" in payload.aps), "no badge");
});

Deno.test("a payload stays within Apple's 4 KB: data goes first, then the end of the text", async () => {
  const size = (text: string) => encoder.encode(text).length;
  const data = await payloadOf({ id: "a", revision: 1, title: "T", body: "B", data: { x: "x".repeat(4090) } });
  check(size(data.text) <= 4096 && data.payload.aps.alert.body === "B" && !("data" in data.payload.supabase_realtime_push), data.text);
  const body = await payloadOf({ id: "a", revision: 1, title: "T", body: "🔔".repeat(3000) });
  check(size(body.text) <= 4096 && /^(🔔){500,}$/u.test(body.payload.aps.alert.body), "whole characters only");
  // An id has no fixed length either: its header is hashed.
  const id = await payloadOf({ id: "é".repeat(100), revision: 1, title: "T" });
  check(id.request.headers.get("apns-collapse-id")!.length <= 64, "64 bytes at most");
});

Deno.test("a device with nothing new and a deleted one get a background push, in the token's environment", async () => {
  const apns = services([phone("a")]);
  await handle(call({ topics: ["topic-a"], deleted: [{ token: "b", env: "sandbox", bundle: "dev.example.app" }] }, "s3cret"), apns.send);
  const pushes = apns.pushes();
  check(
    pushes.map((r) => r.url).sort().join() ===
      "https://api.push.apple.com/3/device/a,https://api.sandbox.push.apple.com/3/device/b",
    pushes.map((r) => r.url).join(),
  );
  for (const request of pushes) {
    check(request.headers.get("apns-push-type") === "background" && request.headers.get("apns-priority") === "5", "as Apple asks");
    check((await request.text()) === '{"aps":{"content-available":1},"supabase_realtime_push":{}}', "and nothing to show");
  }
  check(apns.result() === undefined, "nothing to give back");

  const none = services([]);
  await handle(call({ topics: [], deleted: [] }, "s3cret"), none.send);
  check(none.requests.length === 0, "no topics, no take");
});

Deno.test("the newest is sent last, and what Apple did not take goes back", async () => {
  const entries = () => [{ id: "new", revision: 2, title: "New" }, { id: "old", revision: 1, title: "Old" }];
  const apns = services([
    phone("fine", entries()),
    phone("dead", entries()),
    phone("bad", entries()),
    phone("busy", entries()),
    phone("offline", entries()),
  ]);
  check((await handle(call({ topics: ["t"] }, "s3cret"), apns.send)).status === 204, "answered");

  const to = (token: string) => apns.pushes().filter((r) => r.url.endsWith(`/${token}`));
  const titles = await Promise.all(to("fine").map(async (r) => (await r.json()).aps.alert.title));
  check(titles.join() === "Old,New", titles.join());
  check(to("dead").length === 1 && to("offline").length === 1, "a gone token or no answer ends that device's sends");
  check(to("busy").length === 2, "a refused alert does not hold the next one");

  const { p_gone, p_failed } = await apns.result();
  check(p_gone.sort().join() === "bad,dead", p_gone.join());
  const failed = p_failed.map((f: { topic: string; id: string; revision: number }) => `${f.topic}/${f.id}/${f.revision}`).sort();
  check(
    failed.join() ===
      ["bad", "busy", "dead", "offline"].flatMap((t) => [`topic-${t}/new/2`, `topic-${t}/old/1`]).join(),
    failed.join(),
  );
});
