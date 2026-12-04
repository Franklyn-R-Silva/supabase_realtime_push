// supabase_realtime_push: wakes web devices (README "Web").
//
// realtime_push_signal posts {"endpoints": [...]} here through pg_net, with
// the secret of realtime_push_web_config in X-Realtime-Push-Secret. Each
// endpoint gets an empty push signed with the project's VAPID key (RFC 8292):
// no payload, so nothing to encrypt, and the service worker it wakes reads
// the snapshot itself. An endpoint its push service calls gone (404, 410)
// loses its subscription through realtime_push_web_gone.
//
// Secrets (`supabase secrets set`): REALTIME_PUSH_SECRET, VAPID_PUBLIC_KEY and
// VAPID_PRIVATE_KEY (base64url, as `npx web-push generate-vapid-keys` prints
// them) and VAPID_SUBJECT (`mailto:you@example.com` or an https URL, for the
// push services to reach you). Supabase sets SUPABASE_URL and
// SUPABASE_SERVICE_ROLE_KEY. Deploy with --no-verify-jwt: the caller is the
// database, with the secret instead of a JWT.

const encoder = new TextEncoder();

const base64url = (bytes: Uint8Array) =>
  btoa(String.fromCharCode(...bytes)).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");

const fromBase64url = (text: string) =>
  Uint8Array.from(atob(text.replace(/-/g, "+").replace(/_/g, "/")), (c) => c.charCodeAt(0));

// Compares digests, so the time taken says nothing about the secret.
async function sameSecret(given: string, expected: string) {
  const digest = async (text: string) => new Uint8Array(await crypto.subtle.digest("SHA-256", encoder.encode(text)));
  const [a, b] = await Promise.all([digest(given), digest(expected)]);
  return expected !== "" && a.every((byte, i) => byte === b[i]);
}

// The JWT of RFC 8292 for one push service, valid 12 hours.
async function vapidToken(audience: string, key: CryptoKey, subject: string) {
  const part = (value: object) => base64url(encoder.encode(JSON.stringify(value)));
  const claims = { aud: audience, exp: Math.floor(Date.now() / 1000) + 12 * 3600, sub: subject };
  const unsigned = `${part({ typ: "JWT", alg: "ES256" })}.${part(claims)}`;
  const signature = await crypto.subtle.sign({ name: "ECDSA", hash: "SHA-256" }, key, encoder.encode(unsigned));
  return `${unsigned}.${base64url(new Uint8Array(signature))}`;
}

export async function handle(request: Request, send: typeof fetch = fetch): Promise<Response> {
  const env = (name: string) => Deno.env.get(name) ?? "";
  if (!(await sameSecret(request.headers.get("x-realtime-push-secret") ?? "", env("REALTIME_PUSH_SECRET")))) {
    return new Response("forbidden", { status: 403 });
  }
  const { endpoints } = await request.json().catch(() => ({}));
  if (!Array.isArray(endpoints)) return new Response('expected {"endpoints": [...]}', { status: 400 });

  // Web Crypto imports a P-256 private key as a JWK: the raw public key is 0x04, x, then y.
  const publicKey = env("VAPID_PUBLIC_KEY");
  const point = fromBase64url(publicKey);
  const key = await crypto.subtle.importKey(
    "jwk",
    {
      kty: "EC",
      crv: "P-256",
      x: base64url(point.slice(1, 33)),
      y: base64url(point.slice(33, 65)),
      d: env("VAPID_PRIVATE_KEY"),
    },
    { name: "ECDSA", namedCurve: "P-256" },
    false,
    ["sign"],
  );
  const tokens = new Map<string, Promise<string>>();
  const gone: string[] = [];
  // shortcut: every endpoint at once; send them in batches once one signal wakes thousands of browsers.
  await Promise.all(
    endpoints
      .filter((endpoint): endpoint is string => typeof endpoint === "string" && endpoint.startsWith("https://"))
      .map(async (endpoint) => {
        const audience = new URL(endpoint).origin;
        if (!tokens.has(audience)) tokens.set(audience, vapidToken(audience, key, env("VAPID_SUBJECT")));
        try {
          const response = await send(endpoint, {
            method: "POST",
            headers: {
              Authorization: `vapid t=${await tokens.get(audience)}, k=${publicKey}`,
              // A push only says "go look": the newest is all a browser needs, until it is back online.
              TTL: "2419200",
              Topic: "changed",
              Urgency: "high",
            },
            // fetch has no timeout of its own: one stalled push service would hold the batch and the gone call below.
            signal: AbortSignal.timeout(10_000),
          });
          await response.body?.cancel();
          if (response.status === 404 || response.status === 410) gone.push(endpoint);
          else if (!response.ok) console.warn(`push failed: HTTP ${response.status} from ${audience}`);
        } catch (error) {
          console.warn(`push failed: ${error} from ${audience}`);
        }
      }),
  );

  if (gone.length > 0) {
    const serviceKey = env("SUPABASE_SERVICE_ROLE_KEY");
    const response = await send(`${env("SUPABASE_URL")}/rest/v1/rpc/realtime_push_web_gone`, {
      method: "POST",
      headers: {
        apikey: serviceKey,
        // A legacy key is a JWT and goes as the bearer too; a new sb_secret_ key is not one.
        ...(serviceKey.startsWith("eyJ") ? { Authorization: `Bearer ${serviceKey}` } : {}),
        "Content-Type": "application/json",
        "Content-Profile": "public",
      },
      body: JSON.stringify({ p_endpoints: gone }),
    });
    await response.body?.cancel();
    if (!response.ok) console.warn(`realtime_push_web_gone failed: HTTP ${response.status}`);
  }
  return new Response(null, { status: 204 });
}

Deno.serve((request) => handle(request));
