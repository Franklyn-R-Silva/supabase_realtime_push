// deno test tool/measure/
import { clockOffset, commitTimes, deliveries, idle, logLines, percentile, reads, report, snapshotBytes } from './parse.mjs';

function check(condition, message) {
  if (!condition) throw new Error(message);
}

const same = (actual, expected, what) =>
  check(JSON.stringify(actual) === JSON.stringify(expected), `${what}: ${JSON.stringify(actual)}, not ${JSON.stringify(expected)}`);

// The phone's clock 1001 ms ahead of the computer's. Three sends: the first posted by its signal's
// read, the second by a read without a timing line (a join or the watch), the third never.
const offsets = '1000000000 2000000\n1002000000 1000000\n';
const commits = '1700000000000 timing\n1700000020000 timing\n1700000040000 timing\n';
const log = `--------- beginning of main
  1700000001.301  4321  4400 D SupabaseRealtimePush: bytes changed=312
  1700000001.521  4321  4400 D SupabaseRealtimePush: shade: 1 posted, 0 removed
  1700000001.522  4321  4400 D SupabaseRealtimePush: timing signal→response=200ms response→posted=21ms
  1700000002.322  4321  4400 D SupabaseRealtimePush: bytes snapshot entries=1 connection=new request=420+120 response=380+250 uid rx=+5200 tx=+1900 total rx=100000 tx=50000
  1700000001.600  4321  4400 D OtherTag: shade: 9 posted, 0 removed
  1700000021.801  4321  4400 D SupabaseRealtimePush: shade: 1 posted, 0 removed
  1700000401.301  4321  4400 D SupabaseRealtimePush: bytes changed=312
  1700000401.521  4321  4400 D SupabaseRealtimePush: shade: 0 posted, 0 removed
  1700000402.322  4321  4400 D SupabaseRealtimePush: bytes snapshot entries=2 connection=reused request=420+120 response=380+300 uid rx=+3000 tx=+1000 total rx=110000 tx=52000
`;

Deno.test('the clock offset is the mean of the measures, its error the worst round trip plus half the drift', () => {
  same(clockOffset(offsets), { offset: 1001, error: 3 }, 'offset');
  let threw = false;
  try {
    clockOffset('');
  } catch {
    threw = true;
  }
  check(threw, 'no offsets must fail, not give 0');
});

Deno.test('each send is matched to the first read answered after it that posted something', () => {
  const lines = logLines(log);
  check(lines.length === 8, `the other tag and the header are not the service's: ${lines.length}`);
  same(
    deliveries(commitTimes(commits), reads(lines), 1001),
    [
      { key: 'timing', total: 520, realtime: 299, response: 200, posted: 21 },
      { key: 'timing', total: 800 },
      { key: 'timing', total: null },
    ],
    'deliveries',
  );
});

Deno.test('a read answered before the commit did not carry it', () => {
  // The same reads, but the first commit 1 s later: its read was answered before it.
  const late = deliveries(commitTimes('1700000001000 timing\n'), reads(logLines(log)), 1001);
  same(late, [{ key: 'timing', total: 19800 }], 'late');
});

Deno.test('percentiles are nearest rank', () => {
  const values = Array.from({ length: 20 }, (_, i) => i + 1);
  same([percentile(values, 50), percentile(values, 95), percentile([5], 95)], [10, 19, 5], 'percentiles');
});

Deno.test('snapshot bytes are grouped by entries and connection', () => {
  same(
    snapshotBytes(logLines(log)).map((b) => [b.entries, b.connection, b.reads, b.responseBody, b.rx]),
    [
      [1, 'new', 1, 250, 5200],
      [2, 'reused', 1, 300, 3000],
    ],
    'bytes',
  );
});

Deno.test('traffic between reads 5 min or more apart leaves out the later read and the changed frames', () => {
  // 400 s: rx 110000 - 3000 - 100000 - 312, tx 52000 - 1000 - 50000, times 9 for an hour.
  same(idle(logLines(log)), { minutes: 7, rxPerHour: 60192, txPerHour: 9000 }, 'idle');
});

Deno.test('the report counts what was posted and by which read', () => {
  const text = report({ meta: 'label test', commits, offsets, log });
  check(text.includes('2 of 3 sends posted, 1 of them by a signal'), text);
  check(text.includes('changed frame: 312 B'), text);
});
