// deno test --allow-env supabase/functions/realtime-push-web/

// index.ts serves on import, as a deployed function must.
Object.defineProperty(Deno, "serve", { value: () => ({}) });
const { handle } = await import("./index.ts");

function check(condition: unknown, message: string): asserts condition {
  if (!condition) throw new Error(message);
}

const encoder = new TextEncoder();
const base64url = (bytes: Uint8Array) =>
  btoa(String.fromCharCode(...bytes)).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
const fromBase64url = (text: string) =>
  Uint8Array.from(atob(text.replace(/-/g, "+").replace(/_/g, "/")), (c) => c.charCodeAt(0));

const keys = await crypto.subtle.generateKey({ name: "ECDSA", namedCurve: "P-256" }, true, ["sign", "verify"]);
const publicKey = base64url(new Uint8Array(await crypto.subtle.exportKey("raw", keys.publicKey)));
Deno.env.set("REALTIME_PUSH_SECRET", "s3cret");
Deno.env.set("VAPID_PUBLIC_KEY", publicKey);
Deno.env.set("VAPID_PRIVATE_KEY", (await crypto.subtle.exportKey("jwk", keys.privateKey)).d!);
Deno.env.set("VAPID_SUBJECT", "mailto:ops@example.com");
Deno.env.set("SUPABASE_URL", "https://ref.supabase.co");
Deno.env.set("SUPABASE_SERVICE_ROLE_KEY", "sb_secret_x");

const call = (body: unknown, secret?: string) =>
  new Request("http://localhost/", {
    method: "POST",
    headers: secret === undefined ? {} : { "X-Realtime-Push-Secret": secret },
    body: JSON.stringify(body),
  });

// Answers 410 for an endpoint ending in /gone, 404 for /missing, 201 otherwise.
function pushService() {
  const requests: Request[] = [];
  const send = ((url: string, init?: RequestInit) => {
    requests.push(new Request(url, init));
    const status = url.endsWith("/gone") ? 410 : url.endsWith("/missing") ? 404 : 201;
    return Promise.resolve(new Response(null, { status }));
  }) as typeof fetch;
  return { requests, send };
}

Deno.test("a wrong or missing secret is refused, and nothing is sent", async () => {
  const { requests, send } = pushService();
  check((await handle(call({ endpoints: ["https://push.example/a"] }, "nope"), send)).status === 403, "wrong secret");
  check((await handle(call({ endpoints: ["https://push.example/a"] }), send)).status === 403, "no secret");
  check(requests.length === 0, "nothing sent");
});

Deno.test("each https endpoint gets an empty push signed for its push service", async () => {
  const { requests, send } = pushService();
  const response = await handle(
    call({ endpoints: ["https://fcm.example/a", "https://fcm.example/b", "http://plain.example/x", 7] }, "s3cret"),
    send,
  );

  check(response.status === 204, `status ${response.status}`);
  check(requests.map((r) => r.url).sort().join() === "https://fcm.example/a,https://fcm.example/b", "https only");
  const now = Date.now() / 1000;
  for (const request of requests) {
    check(request.method === "POST" && (await request.arrayBuffer()).byteLength === 0, "an empty POST");
    check(request.headers.get("TTL") === "2419200", "a TTL");
    const [, token, k] = request.headers.get("Authorization")!.match(/^vapid t=(.+), k=(.+)$/)!;
    check(k === publicKey, "the public key");
    const [header, claims, signature] = token.split(".");
    const { aud, exp, sub } = JSON.parse(atob(claims.replace(/-/g, "+").replace(/_/g, "/")));
    check(aud === "https://fcm.example" && sub === "mailto:ops@example.com", "audience and subject");
    check(exp > now && exp <= now + 24 * 3600, "expires within a day, as RFC 8292 asks");
    check(JSON.parse(atob(header)).alg === "ES256", "ES256");
    check(
      await crypto.subtle.verify(
        { name: "ECDSA", hash: "SHA-256" },
        keys.publicKey,
        fromBase64url(signature),
        encoder.encode(`${header}.${claims}`),
      ),
      "a signature the public key verifies",
    );
  }
});

Deno.test("endpoints answered 404 or 410 go to realtime_push_web_gone, as service_role", async () => {
  const { requests, send } = pushService();
  await handle(
    call({ endpoints: ["https://fcm.example/a", "https://fcm.example/gone", "https://moz.example/missing"] }, "s3cret"),
    send,
  );

  const gone = requests.filter((r) => r.url === "https://ref.supabase.co/rest/v1/rpc/realtime_push_web_gone");
  check(gone.length === 1, "one call");
  check(gone[0].headers.get("apikey") === "sb_secret_x", "the service key");
  check(!gone[0].headers.has("Authorization"), "a new key is not a JWT, so no bearer");
  const { p_endpoints } = await gone[0].json();
  check(p_endpoints.sort().join() === "https://fcm.example/gone,https://moz.example/missing", "only the gone ones");

  const live = pushService();
  await handle(call({ endpoints: ["https://fcm.example/a"] }, "s3cret"), live.send);
  check(live.requests.length === 1, "no call when none is gone");
});

Deno.test("one push service that never answers does not hold the batch or the gone call", async () => {
  const requests: Request[] = [];
  const send = ((url: string, init?: RequestInit) => {
    requests.push(new Request(url, init));
    if (url.endsWith("/silent")) {
      // A stalled connection: it ends only if the caller gives up on it.
      return new Promise((_, reject) => init?.signal?.addEventListener("abort", () => reject(init.signal!.reason)));
    }
    return Promise.resolve(new Response(null, { status: url.endsWith("/gone") ? 410 : 201 }));
  }) as typeof fetch;

  let timer = 0;
  const outcome = await Promise.race([
    handle(call({ endpoints: ["https://fcm.example/silent", "https://fcm.example/gone"] }, "s3cret"), send).then((r) => r.status),
    new Promise((resolve) => (timer = setTimeout(() => resolve("still waiting after 20 s"), 20_000))),
  ]);
  clearTimeout(timer);

  check(outcome === 204, `answered, got ${outcome}`);
  // A push that timed out failed, it is not gone: its subscription may well be live.
  const gone = await requests.find((r) => r.url.endsWith("/rpc/realtime_push_web_gone"))?.json();
  check(JSON.stringify(gone?.p_endpoints) === '["https://fcm.example/gone"]', `only the 410 endpoint is gone, got ${JSON.stringify(gone)}`);
});
