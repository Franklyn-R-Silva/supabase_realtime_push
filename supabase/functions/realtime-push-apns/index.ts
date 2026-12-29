// supabase_realtime_push: sends to iOS devices through APNs (README "iOS").
//
// realtime_push_signal posts {"topics": [...], "deleted": [...]} here through
// pg_net, with the secret of realtime_push_apns_config in
// X-Realtime-Push-Secret. A visible push runs no app code on an iPhone, so
// this builds each alert from what realtime_push_apns_take says is new for a
// device. A device with nothing new, and each deleted one, gets a background
// push instead: its app, if iOS wakes it, reads the snapshot and removes what
// it no longer lists. What Apple did not take goes back through
// realtime_push_apns_result, and so does a token it calls gone.
//
// Secrets (`supabase secrets set`): REALTIME_PUSH_SECRET (the one the
// realtime-push-web function checks too), and from an APNs key of your Apple
// Developer account APNS_PRIVATE_KEY (the text of the .p8 file), APNS_KEY_ID
// and APNS_TEAM_ID. Supabase sets SUPABASE_URL and SUPABASE_SERVICE_ROLE_KEY.
// Deploy with --no-verify-jwt: the caller is the database, with the secret
// instead of a JWT.

type Subscription = { token: string; env: string; bundle: string };
type Entry = Record<string, unknown> & { id: string; revision: number; title: string };
type Device = { topic: string; subscription: Subscription; badge: unknown; notifications: Entry[] };

// Apple refuses a longer payload.
const MAX_PAYLOAD = 4096;

const env = (name: string) => Deno.env.get(name) ?? "";

const encoder = new TextEncoder();

const base64url = (bytes: Uint8Array) =>
  btoa(String.fromCharCode(...bytes)).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");

const digest = async (text: string) => new Uint8Array(await crypto.subtle.digest("SHA-256", encoder.encode(text)));

// Compares digests, so the time taken says nothing about the secret.
async function sameSecret(given: string, expected: string) {
  const [a, b] = await Promise.all([digest(given), digest(expected)]);
  return expected !== "" && a.every((byte, i) => byte === b[i]);
}

// Apple's provider token: refused once over an hour old, and 429
// TooManyProviderTokenUpdates when it changes more often than every 20 minutes.
// So it is kept between calls, and dated by the half hour, the same for every
// instance of this function.
let cached: { iat: number; token: Promise<string> } | undefined;

function providerToken() {
  const iat = Math.floor(Date.now() / 1_800_000) * 1800;
  if (cached?.iat !== iat) cached = { iat, token: signToken(iat) };
  return cached.token;
}

async function signToken(iat: number) {
  // The .p8 file's text, its newlines kept, lost or written as \n on the way into the secret.
  const pem = env("APNS_PRIVATE_KEY").replace(/-----[^-]+-----|\\n|\s/g, "");
  const key = await crypto.subtle.importKey(
    "pkcs8",
    Uint8Array.from(atob(pem), (c) => c.charCodeAt(0)),
    { name: "ECDSA", namedCurve: "P-256" },
    false,
    ["sign"],
  );
  const part = (value: object) => base64url(encoder.encode(JSON.stringify(value)));
  const unsigned = `${part({ alg: "ES256", kid: env("APNS_KEY_ID") })}.${part({ iss: env("APNS_TEAM_ID"), iat })}`;
  const signature = await crypto.subtle.sign({ name: "ECDSA", hash: "SHA-256" }, key, encoder.encode(unsigned));
  return `${unsigned}.${base64url(new Uint8Array(signature))}`;
}

// The payload of one snapshot entry (doc/contract.md section 12).
function alertPayload(entry: Entry, badge: unknown) {
  // Any lockScreen value but null keeps the text off the lock screen: only publicTitle passes through Apple.
  const locked = (entry.lockScreen ?? null) !== null;
  const text = (value: unknown) => (typeof value === "string" ? value : "");
  const alert = locked
    ? { title: text(entry.publicTitle) || "New notification", body: "" }
    : { title: entry.title, body: text(entry.body) };
  const own: Record<string, unknown> = locked
    ? { id: entry.id, locked: true }
    : { id: entry.id, data: entry.data ?? undefined };
  const buttons = (entry.reply === true ? ".reply" : "") + (entry.markRead === true ? ".read" : "");
  const payload = {
    aps: {
      alert,
      ...(typeof badge === "number" ? { badge: Math.max(0, Math.trunc(badge)) } : {}),
      ...(entry.silent === true ? { "interruption-level": "passive" } : { sound: "default" }),
      ...(buttons ? { category: `supabase_realtime_push${buttons}` } : {}),
      ...(!locked && text(entry.group) ? { "thread-id": entry.group } : {}),
      // Also wakes the app, when iOS lets it, to remove what the snapshot no longer lists.
      "content-available": 1,
    },
    supabase_realtime_push: own,
  };
  const tooLong = () => encoder.encode(JSON.stringify(payload)).length > MAX_PAYLOAD;
  if (tooLong()) delete own.data;
  while (tooLong() && alert.title + alert.body !== "") {
    const longest = alert.body.length > alert.title.length ? "body" : "title";
    const characters = [...alert[longest]];
    alert[longest] = characters.slice(0, Math.floor(characters.length * 0.9)).join("");
  }
  return payload;
}

// The empty key tells the package's pushes from another provider's.
const BACKGROUND = { aps: { "content-available": 1 }, supabase_realtime_push: {} };

export async function handle(request: Request, send: typeof fetch = fetch): Promise<Response> {
  if (!(await sameSecret(request.headers.get("x-realtime-push-secret") ?? "", env("REALTIME_PUSH_SECRET")))) {
    return new Response("forbidden", { status: 403 });
  }
  const { topics, deleted = [] } = await request.json().catch(() => ({}));
  if (!Array.isArray(topics) || !Array.isArray(deleted)) {
    return new Response('expected {"topics": [...], "deleted": [...]}', { status: 400 });
  }

  async function rpc(name: string, body: object) {
    const serviceKey = env("SUPABASE_SERVICE_ROLE_KEY");
    const response = await send(`${env("SUPABASE_URL")}/rest/v1/rpc/${name}`, {
      method: "POST",
      headers: {
        apikey: serviceKey,
        // A legacy key is a JWT and goes as the bearer too; a new sb_secret_ key is not one.
        ...(serviceKey.startsWith("eyJ") ? { Authorization: `Bearer ${serviceKey}` } : {}),
        "Content-Type": "application/json",
        "Content-Profile": "public",
      },
      body: JSON.stringify(body),
    });
    const text = await response.text();
    if (!response.ok) throw new Error(`${name} failed: HTTP ${response.status}`);
    return text ? JSON.parse(text) : null;
  }

  // Before the take, which counts what it returns as sent: a bad key must lose nothing.
  const token = await providerToken();
  const gone: string[] = [];
  const failed: { topic: string; id: string; revision: number }[] = [];

  // Whether Apple took it. Throws when it did not answer.
  async function push(to: Subscription, headers: Record<string, string>, payload: object) {
    const host = to.env === "sandbox" ? "api.sandbox.push.apple.com" : "api.push.apple.com";
    const response = await send(`https://${host}/3/device/${to.token}`, {
      method: "POST",
      headers: { authorization: `bearer ${token}`, "apns-topic": to.bundle, ...headers },
      body: JSON.stringify(payload),
      // fetch has no timeout of its own: one stalled connection would hold the result call below.
      signal: AbortSignal.timeout(10_000),
    });
    const answer = await response.text();
    if (response.ok) return true;
    const reason = answer.match(/"reason"\s*:\s*"(\w+)"/)?.[1] ?? "";
    if (response.status === 410 || reason === "BadDeviceToken") gone.push(to.token);
    console.warn(`push failed: HTTP ${response.status} ${reason}`);
    return false;
  }

  const wake = (to: Subscription) =>
    push(to, { "apns-push-type": "background", "apns-priority": "5", "apns-collapse-id": "changed" }, BACKGROUND)
      .catch((error) => console.warn(`push failed: ${error}`));

  async function deliver({ topic, subscription, badge, notifications }: Device) {
    if (notifications.length === 0) return await wake(subscription);
    // One at a time, the newest last, so it ends up on top.
    const waiting = notifications.reverse();
    while (waiting.length > 0 && !gone.includes(subscription.token)) {
      const entry = waiting[0];
      try {
        const taken = await push(
          subscription,
          {
            "apns-push-type": "alert",
            "apns-priority": "10",
            // The same id replaces the notification in place. Hashed: Apple takes 64 bytes at most.
            "apns-collapse-id": base64url(await digest(entry.id)),
            ...(typeof entry.expiresAt === "number" ? { "apns-expiration": `${Math.floor(entry.expiresAt / 1000)}` } : {}),
          },
          alertPayload(entry, badge),
        );
        if (!taken) failed.push({ topic, id: entry.id, revision: entry.revision });
      } catch (error) {
        console.warn(`push failed: ${error}`);
        break;
      }
      waiting.shift();
    }
    failed.push(...waiting.map(({ id, revision }) => ({ topic, id, revision })));
  }

  // shortcut: every device at once; take and send them in batches once one signal wakes thousands of iPhones.
  const devices: Device[] = topics.length > 0 ? await rpc("realtime_push_apns_take", { p_topics: topics }) : [];
  await Promise.all([...devices.map(deliver), ...deleted.map(wake)]);
  if (gone.length + failed.length > 0) await rpc("realtime_push_apns_result", { p_gone: gone, p_failed: failed });
  return new Response(null, { status: 204 });
}

Deno.serve((request) => handle(request));
