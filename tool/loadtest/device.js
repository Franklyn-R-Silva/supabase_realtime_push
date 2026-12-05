// Simulated phones for k6 (run.sh starts it). Each device does what RealtimePushService
// and PhoenixSocket do with the screen on, with phoenix.js's frames and delays: one
// WebSocket joined to push:<topic>, a heartbeat every 25 s, a snapshot read on join, on
// each signal and on the 5-minute watch, the same backoff and retries. PER_VU devices
// share one VU's event loop, so 10,000 devices take 200 VUs, not 10,000.
//
// Tests pin phoenix.js to the Kotlin; this file's logic (connect, fail, watch, the read
// funnel and its retries) is copied by hand from PhoenixSocket and RealtimePushService.
// Change it with them.
//
// Each event is a console line: device,event,t_ms,ms,detail. With --log-format raw
// --console-output events.csv that file is the CSV.
//   join      ms: from connect to the join's ok
//   refused   ms: 0; detail: why (a refused join, or a failed WebSocket handshake)
//   drop      ms: how long it had been joined; detail: why
//   signal    a broadcast on its topic
//   snapshot  ms: the read's latency; detail: HTTP status and PostgREST's code, or 0 and k6's error code
//   system    detail: an error Realtime sent on the channel (a quota, for instance)
import http from 'k6/http';
import { WebSocket } from 'k6/websockets';
import { SharedArray } from 'k6/data';
import * as phoenix from './phoenix.js';

const supabaseUrl = __ENV.SUPABASE_URL;
const key = __ENV.KEY;
// topic,secret with a header line, as seed.sql writes it.
const devices = new SharedArray('devices', () =>
  open(__ENV.DEVICES_CSV)
    .trim()
    .split('\n')
    .slice(1)
    .map((line) => line.split(',')),
);
const perVu = Number(__ENV.PER_VU || 50);
const rampMs = Number(__ENV.RAMP_S || 10) * 1000;
const handshake429 = Boolean(__ENV.HANDSHAKE_429);
// start(privateChannel:), off by default as in the app.
const privateChannel = Boolean(__ENV.PRIVATE_CHANNEL);
const watchMs = __ENV.WATCH_S ? Number(__ENV.WATCH_S) * 1000 : phoenix.WATCH_INTERVAL_MS;
const { OPEN_TIMEOUT_MS, JOIN_TIMEOUT_MS, CHECK_TIMEOUT_MS, REFUSALS_BEFORE_WAIT, SNAPSHOT_RETRIES } = phoenix;

const snapshotUrl = `${supabaseUrl.replace(/\/+$/, '')}/rest/v1/rpc/realtime_push_snapshot`;
// Snapshot.kt's rpcRequest, and its client's 10 s call timeout.
const snapshotParams = {
  headers: {
    apikey: key,
    'Content-Profile': 'public',
    Accept: 'application/json',
    'Content-Type': 'application/json; charset=utf-8',
  },
  timeout: '10s',
};

export const options = {
  scenarios: {
    devices: {
      executor: 'per-vu-iterations',
      vus: Math.max(1, Math.ceil(devices.length / perVu)),
      iterations: 1,
      // A device never stops by itself: run.sh stops k6, or this does.
      maxDuration: `${__ENV.DURATION_S || 120}s`,
      gracefulStop: '0s',
    },
  },
};

export function setup() {
  console.log('device,event,t_ms,ms,detail');
}

export default function () {
  const first = (__VU - 1) * perVu;
  for (let n = first; n < Math.min(first + perVu, devices.length); n++) {
    setTimeout(() => device(n), Math.random() * rampMs);
  }
}

function device(n) {
  const [topic, secret] = devices[n];
  const channel = phoenix.channelTopic(topic);
  const log = (event, ms, detail) =>
    console.log(`${n},${event},${Date.now()},${ms === undefined ? '' : ms},${String(detail || '').replace(/[,\n"]/g, ' ')}`);

  // PhoenixSocket's state.
  let socket = null;
  let generation = 0;
  let nextRef = 1;
  let joinRef = null;
  let pendingHeartbeat = null;
  let joined = false;
  let joinedAt = 0;
  let connectedAt = 0;
  let beat = null;
  // RealtimePushService's.
  let attempt = 0;
  let refusals = 0;
  let reconnect = null;
  let reading = false;
  let queued = false;
  let retries = 0;
  let retry = null;

  const newRef = () => String(nextRef++);

  function connect() {
    closeSocket();
    const current = ++generation;
    connectedAt = Date.now();
    socket = new WebSocket(phoenix.websocketUrl(supabaseUrl, key));
    socket.onopen = () => current === generation && join();
    socket.onmessage = (e) => current === generation && receive(e.data);
    socket.onclose = (e) => current === generation && fail(`socket closed (${e.code})`);
    // shortcut: k6 does not give the script a failed handshake's HTTP status. The service counts only
    // a 429 (Realtime's connection limit) as refused, so with HANDSHAKE_429 every failed handshake does,
    // and without it none does (the gateway's 503 while Realtime restarts, in b). A run that can get
    // both needs a client that exposes the status.
    socket.onerror = (e) => current === generation && fail(`socket failed: ${e.error}`, handshake429 && /bad handshake/.test(e.error));
    setTimeout(() => current === generation && !joined && joinRef === null && fail('open unanswered'), OPEN_TIMEOUT_MS);
  }

  function send(frame) {
    try {
      socket.send(frame);
    } catch (e) {
      // Not open any more: its close event follows. PhoenixSocket only logs this too.
    }
  }

  function join() {
    const ref = newRef();
    joinRef = ref;
    send(phoenix.join(channel, ref, key, privateChannel));
    const current = generation;
    setTimeout(() => current === generation && joinRef === ref && fail('join unanswered'), JOIN_TIMEOUT_MS);
  }

  function receive(text) {
    const frame = phoenix.parse(text);
    if (frame === null) return;
    switch (phoenix.receive(frame, channel, joinRef, pendingHeartbeat)) {
      case 'heartbeat':
        pendingHeartbeat = null;
        break;
      case 'joined':
        joinRef = null;
        joined = true;
        joinedAt = Date.now();
        clearTimeout(beat);
        beat = setTimeout(heartbeat, phoenix.HEARTBEAT_MS);
        log('join', joinedAt - connectedAt);
        refusals = 0;
        requestSnapshot();
        break;
      case 'refused':
        joinRef = null;
        fail(`join refused (${frame.status} ${reason(text)})`, true);
        break;
      case 'changed':
        log('signal');
        requestSnapshot();
        break;
      case 'ended':
        fail(`channel ended (${frame.event} ${reason(text)})`);
        break;
      default:
        // Ignored by the service, but it says which quota was hit.
        if (frame.event === 'system' && frame.status === 'error') log('system', 0, reason(text));
    }
  }

  // The server's words for a refusal or an error, for the CSV only.
  function reason(text) {
    const payload = JSON.parse(text).payload || {};
    return (payload.response && payload.response.reason) || payload.message || payload.reason || '';
  }

  function heartbeat() {
    if (!joined || !sendHeartbeat()) return;
    beat = setTimeout(heartbeat, phoenix.HEARTBEAT_MS);
  }

  function sendHeartbeat() {
    if (pendingHeartbeat !== null) {
      fail('heartbeat unanswered');
      return false;
    }
    pendingHeartbeat = newRef();
    send(phoenix.heartbeat(pendingHeartbeat));
    return true;
  }

  // PhoenixSocket.check, which the watch calls.
  function check() {
    if (!joined) return;
    if (pendingHeartbeat === null) {
      clearTimeout(beat);
      if (!sendHeartbeat()) return;
      beat = setTimeout(heartbeat, phoenix.HEARTBEAT_MS);
    }
    const ref = pendingHeartbeat;
    const current = generation;
    setTimeout(() => current === generation && pendingHeartbeat === ref && fail('heartbeat unanswered on check'), CHECK_TIMEOUT_MS);
  }

  function fail(why, refused) {
    if (socket === null) return;
    const joinedFor = joined ? Date.now() - joinedAt : 0;
    generation++;
    closeSocket();
    log(refused ? 'refused' : 'drop', joinedFor, why);
    // RealtimePushService.onDropped, screen on.
    refusals = refused ? refusals + 1 : 0;
    const delay = refusals >= REFUSALS_BEFORE_WAIT ? watchMs : phoenix.reconnectDelayMs(attempt, joinedFor);
    attempt = phoenix.nextAttempt(attempt, joinedFor);
    clearTimeout(reconnect);
    reconnect = setTimeout(connect, delay);
  }

  function closeSocket() {
    clearTimeout(beat);
    joined = false;
    joinRef = null;
    pendingHeartbeat = null;
    if (socket !== null) socket.close();
    socket = null;
  }

  // RealtimePushService.watch, screen on.
  function watch() {
    if (refusals >= REFUSALS_BEFORE_WAIT) {
      requestSnapshot();
    } else if (socket === null) {
      attempt = 0;
      clearTimeout(reconnect);
      connect();
    } else {
      check();
      requestSnapshot();
    }
  }

  function requestSnapshot() {
    clearTimeout(retry);
    retries = 0;
    fetch();
  }

  // FetchFunnel: one read running, one waiting.
  async function fetch() {
    if (reading) {
      queued = true;
      return;
    }
    reading = true;
    let result;
    do {
      queued = false;
      result = await read();
    } while (queued);
    reading = false;
    // RealtimePushService.onRead.
    if (result.ok) {
      clearTimeout(retry);
      retries = 0;
    } else if (result.retry && retries < SNAPSHOT_RETRIES && refusals < REFUSALS_BEFORE_WAIT) {
      clearTimeout(retry);
      retry = setTimeout(fetch, phoenix.snapshotRetryDelayMs(retries++));
    }
  }

  async function read() {
    const started = Date.now();
    let res;
    try {
      res = await http.asyncRequest('POST', snapshotUrl, JSON.stringify({ p_topic: topic, p_secret: secret }), snapshotParams);
    } catch (e) {
      log('snapshot', Date.now() - started, `0 ${e}`);
      return { ok: false, retry: true };
    }
    const ms = Date.now() - started;
    if (res.status >= 200 && res.status < 300) {
      // null: the server does not know the pair, which only a broken seed causes. The service would stop here.
      log('snapshot', ms, res.body === 'null' ? `${res.status} rejected` : res.status);
      return { ok: true };
    }
    // Snapshot.kt's failureReason; status 0 is a network error or the timeout (an IOException there).
    const code = /"code"\s*:\s*"([A-Z0-9]{5,8})"/.exec(res.body || '');
    log('snapshot', ms, `${res.status} ${code ? code[1] : res.error_code || ''}`);
    return { ok: false, retry: res.status === 0 || phoenix.snapshotRetryable(res.status) };
  }

  connect();
  setTimeout(() => {
    watch();
    setInterval(watch, watchMs);
  }, Math.random() * watchMs);
}
