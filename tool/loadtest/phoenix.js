// The frames and delays of android/.../Phoenix.kt, and the timeouts and limits of
// PhoenixSocket and RealtimePushService, for device.js. phoenix_test.js and
// PhoenixTest check both against phoenix_cases.json: change all of them together.

export const HEARTBEAT_MS = 25000;
export const OPEN_TIMEOUT_MS = 60000;
export const JOIN_TIMEOUT_MS = 15000;
export const CHECK_TIMEOUT_MS = 10000;
export const WATCH_INTERVAL_MS = 300000;
export const REFUSALS_BEFORE_WAIT = 3;
export const SNAPSHOT_RETRIES = 3;
const BACKOFF_MS = [1000, 2000, 5000, 10000, 30000];
const LONG_SESSION_MS = 60000;
const SOON_MS = 5000;

export const backoffMs = (attempt) => BACKOFF_MS[Math.min(Math.max(attempt, 0), BACKOFF_MS.length - 1)];

export const reconnectDelayMs = (attempt, joinedForMs, unit = Math.random()) =>
  Math.trunc(joinedForMs >= LONG_SESSION_MS ? SOON_MS * unit : backoffMs(attempt) * (0.5 + unit));

export const nextAttempt = (attempt, joinedForMs) => (joinedForMs >= LONG_SESSION_MS ? 0 : attempt + 1);

export const snapshotRetryable = (status) => status >= 500 || status === 408 || status === 429;

export const snapshotRetryDelayMs = (retry, unit = Math.random()) => Math.trunc((2000 << retry) * (0.5 + unit));

// java.net.URLEncoder: encodeURIComponent leaves !'()~ alone and writes a space as %20.
const urlEncode = (s) =>
  encodeURIComponent(s)
    .replace(/[!'()~]/g, (c) => `%${c.charCodeAt(0).toString(16).toUpperCase()}`)
    .replace(/%20/g, '+');

export function websocketUrl(supabaseUrl, key) {
  const base = supabaseUrl.replace(/\/+$/, '').replace(/^https:\/\//i, 'wss://').replace(/^http:\/\//i, 'ws://');
  return `${base}/realtime/v1/websocket?apikey=${urlEncode(key)}&vsn=1.0.0`;
}

export const channelTopic = (deviceTopic) => `realtime:push:${deviceTopic}`;

export const isJwt = (key) => key.startsWith('eyJ') && key.split('.').length === 3;

export function join(topic, ref, key, privateChannel = false) {
  const payload = { config: { broadcast: { self: false }, presence: { key: '' }, private: privateChannel } };
  if (isJwt(key)) payload.access_token = key;
  return JSON.stringify({ topic, event: 'phx_join', payload, ref, join_ref: ref });
}

export const heartbeat = (ref) => JSON.stringify({ topic: 'phoenix', event: 'heartbeat', payload: {}, ref });

const isObject = (v) => typeof v === 'object' && v !== null && !Array.isArray(v);
// JSONObject.optString: a number comes back as its text.
const string = (v) => (v == null ? null : String(v));

/** `null` when [text] is not a JSON object. */
export function parse(text) {
  let json;
  try {
    json = JSON.parse(text);
  } catch (e) {
    return null;
  }
  if (!isObject(json)) return null;
  return {
    topic: string(json.topic),
    event: string(json.event),
    ref: string(json.ref),
    status: isObject(json.payload) ? string(json.payload.status) : null,
  };
}

/**
 * What PhoenixSocket.receive does with [frame]: 'heartbeat' (the pending one answered),
 * 'joined', 'refused', 'changed', 'ended' (drop), or null (ignored).
 */
export function receive(frame, topic, joinRef, pendingHeartbeat) {
  const ours = frame.topic === topic;
  switch (frame.event) {
    case 'phx_reply':
      if (frame.ref == null) return null;
      if (frame.ref === pendingHeartbeat) return 'heartbeat';
      if (frame.ref === joinRef) return frame.status === 'ok' ? 'joined' : 'refused';
      return null;
    // Any event name counts, so the server can rename the signal without silencing old clients.
    case 'broadcast':
      return ours ? 'changed' : null;
    case 'phx_error':
    case 'phx_close':
      return ours ? 'ended' : null;
    default:
      return null;
  }
}
