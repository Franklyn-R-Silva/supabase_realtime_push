// deno test tool/loadtest/
//
// phoenix.js against phoenix_cases.json, which PhoenixTest checks Phoenix.kt
// against: the load test sends the service's frames and waits its delays.
import * as phoenix from './phoenix.js';
import cases from './phoenix_cases.json' with { type: 'json' };

function check(condition, message) {
  if (!condition) throw new Error(message);
}

// Key order aside: the JVM's org.json does not keep it.
const canonical = (value) =>
  JSON.stringify(value, (_, v) =>
    v && typeof v === 'object' && !Array.isArray(v) ? Object.fromEntries(Object.entries(v).sort()) : v,
  );

Deno.test('phoenix.js returns what Phoenix.kt returns', () => {
  for (const [name, list] of Object.entries(cases)) {
    const f = phoenix[name];
    check(f !== undefined, `phoenix.js has no ${name}`);
    for (const [args, expected] of list) {
      let actual = typeof f === 'function' ? f(...args) : f;
      if (name === 'join' || name === 'heartbeat') actual = JSON.parse(actual);
      if (name === 'parse' && actual) actual = [actual.topic, actual.event, actual.ref, actual.status];
      check(
        canonical(actual) === canonical(expected),
        `${name}(${JSON.stringify(args)}) is ${JSON.stringify(actual)}, not ${JSON.stringify(expected)}`,
      );
    }
  }
});

Deno.test('receive() acts on the frames PhoenixSocket.receive acts on', () => {
  const topic = 'realtime:push:abc';
  const frame = (event, more) => phoenix.parse(JSON.stringify({ topic, event, payload: {}, ref: null, ...more }));
  const other = { topic: 'realtime:push:other' };
  const expectations = [
    [frame('phx_reply', { ref: '1', payload: { status: 'ok', response: {} } }), 'joined'],
    [frame('phx_reply', { ref: '1', payload: { status: 'error', response: { reason: 'Too many joins per second' } } }), 'refused'],
    [frame('phx_reply', { topic: 'phoenix', ref: '2', payload: { status: 'ok' } }), 'heartbeat'],
    [frame('phx_reply', { ref: '9', payload: { status: 'ok' } }), null],
    [frame('phx_reply', { payload: { status: 'ok' } }), null],
    [frame('broadcast', { payload: { event: 'changed', payload: {} } }), 'changed'],
    [frame('broadcast', { payload: { event: 'renamed' } }), 'changed'],
    [frame('broadcast', other), null],
    [frame('phx_close'), 'ended'],
    [frame('phx_error'), 'ended'],
    [frame('phx_close', other), null],
    [frame('phx_error', other), null],
    [frame('presence_state'), null],
    [frame('system', { payload: { status: 'error', message: 'Too many messages per second' } }), null],
  ];
  for (const [f, expected] of expectations) {
    const actual = phoenix.receive(f, topic, '1', '2');
    check(actual === expected, `${JSON.stringify(f)}: ${actual}, not ${expected}`);
  }
});
